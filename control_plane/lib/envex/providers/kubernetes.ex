defmodule Envex.Providers.Kubernetes do
  @moduledoc """
  Kubernetes provider: routes from Ingresses of the class `envex`, and from
  Gateway API HTTPRoutes, GRPCRoutes and TCPRoutes (`Envex.Providers.Kubernetes.Gateway`), to the
  pods behind their Services (`Envex.Providers.Kubernetes.Mapper`).
  The Gateway API kinds are watched when their CRDs are installed (and
  readable); without them only Ingresses are. Missing kinds are looked for
  again every 30 seconds (`discover_ms`), so CRDs installed later are
  picked up without a restart; a kind whose CRD is removed is dropped.

  Lists Ingresses, Services and EndpointSlices, then watches each from the
  listed resource version, keeping a copy of every object. Any change
  recomputes all workloads (debounced). A watch the server ends is opened
  again; an error (such as 410 Gone), or a failed connection, starts over
  with a fresh listing, after a backoff.

  It writes only status: that of the Gateway API objects it serves
  (`Envex.Providers.Kubernetes.GatewayStatus`; `ENVEX_GATEWAY_STATUS=false`
  turns it off) and, when `ENVEX_INGRESS_ADDRESS` is set, that address into
  the status of its Ingresses (and its Gateways). With
  `ENVEX_INGRESS_SECRETS=true` it also watches TLS Secrets and serves the
  certificates Ingresses and HTTPS listeners name
  (`Envex.Providers.Kubernetes.Certs`).
  """

  use GenServer
  require Logger

  alias Envex.{Diagnostic, Store}
  alias Envex.Providers.Docker.Events
  alias Envex.Providers.Kubernetes.{Certs, Client, Gateway, GatewayStatus, Mapper}

  @provider :kubernetes
  @backoff_min 1_000
  @backoff_max 30_000

  @table :envex_k8s_certs

  @kinds [
    ingresses: {"/apis/networking.k8s.io/v1/ingresses", []},
    services: {"/api/v1/services", []},
    slices: {"/apis/discovery.k8s.io/v1/endpointslices", []}
  ]
  @gateway_kinds [
    gatewayclasses: {"/apis/gateway.networking.k8s.io/v1/gatewayclasses", []},
    gateways: {"/apis/gateway.networking.k8s.io/v1/gateways", []},
    httproutes: {"/apis/gateway.networking.k8s.io/v1/httproutes", []},
    grpcroutes: {"/apis/gateway.networking.k8s.io/v1/grpcroutes", []},
    # Experimental channel only.
    tcproutes: {"/apis/gateway.networking.k8s.io/v1alpha2/tcproutes", []},
    # Standard channel from Gateway API v1.5.
    tlsroutes: {"/apis/gateway.networking.k8s.io/v1/tlsroutes", []},
    # Experimental channel only.
    udproutes: {"/apis/gateway.networking.k8s.io/v1alpha2/udproutes", []},
    referencegrants: {"/apis/gateway.networking.k8s.io/v1beta1/referencegrants", []},
    # For allowedRoutes namespace selectors.
    namespaces: {"/api/v1/namespaces", []}
  ]
  @gateway_map Map.new(@gateway_kinds)
  # Only with ENVEX_INGRESS_SECRETS=true: reading Secrets is a big permission.
  @secrets {:secrets, {"/api/v1/secrets", [fieldSelector: "type=kubernetes.io/tls"]}}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the provider is on (`ENVEX_KUBERNETES=true`)."
  def enabled?, do: Application.get_env(:envex, __MODULE__, [])[:enabled] == true

  @doc """
  Certificates from Ingress TLS Secrets, by host (`ENVEX_INGRESS_SECRETS`).
  Never blocks; empty when the provider isn't running.
  """
  def certificates, do: lookup(:certs, %{})

  @doc "The Ingress (`namespace/name`) of a route, from its origin's source and route."
  def ingress_of(source, route), do: Map.get(lookup(:ingresses, %{}), {source, route})

  @doc """
  For the console: `%{enabled, state (:connecting | :synced | :error), message,
  server, class, counts, secrets, status_addresses, gateway_api (wanted),
  gateway (installed and readable), controller, gateways, httproutes,
  grpcroutes, tcproutes, tlsroutes, udproutes}`.
  """
  def status do
    config = Application.get_env(:envex, __MODULE__, [])

    base = %{
      enabled: enabled?(),
      state: :off,
      message: nil,
      server: nil,
      counts: %{},
      class: config[:class] || "envex",
      default_class: config[:default_class] == true,
      secrets: config[:secrets] == true,
      status_addresses: config[:status_addresses] || [],
      gateway_api: config[:gateway] != false,
      controller: config[:controller] || Gateway.controller(),
      # Filled in once synced: whether the Gateway API is installed and readable.
      gateway: false
    }

    Map.merge(base, lookup(:status, %{}))
  end

  defp lookup(key, default) do
    case :ets.whereis(@table) do
      :undefined -> default
      _ -> with [{^key, v}] <- :ets.lookup(@table, key), do: v, else: (_ -> default)
    end
  end

  defp put_status(fields),
    do: :ets.insert(@table, {:status, Map.merge(lookup(:status, %{}), fields)})

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)

    state = %{
      config: config,
      class: config[:class] || "envex",
      default_class: config[:default_class] == true,
      prefix: Application.get_env(:envex, :core, [])[:label_prefix] || "edge.",
      debounce_ms: config[:debounce_ms] || 100,
      watch_timeout_s: config[:watch_timeout_s] || 300,
      kind_list:
        @kinds ++
          if(config[:gateway] == false, do: [], else: @gateway_kinds) ++
          if(config[:secrets], do: [@secrets], else: []),
      controller: config[:controller] || Gateway.controller(),
      gateway_status: config[:gateway_status] != false,
      certs_dir: config[:certs_dir] || Application.get_env(:envex, Envex.Certs, [])[:dir],
      # Published as each Ingress's status.loadBalancer (ENVEX_INGRESS_ADDRESS).
      status: config[:status_addresses] || [],
      status_refused: MapSet.new(),
      client: nil,
      kinds: %{},
      # Optional kinds not served (yet): looked for again every discover_ms.
      missing: [],
      discover_ms: config[:discover_ms] || 30_000,
      discover: nil,
      timer: nil,
      backoff: @backoff_min
    }

    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    :ets.insert(@table, {:certs, %{}})
    put_status(%{state: :connecting})

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    with {:ok, client} <- client(state),
         {:ok, kinds, missing} <- list_all(client, state.kind_list) do
      state = %{state | client: client, kinds: kinds, missing: missing, backoff: @backoff_min}

      case watch_all(state) do
        {:ok, state} ->
          state = recompute(state)
          Store.mark_synced(@provider)
          put_status(%{state: :synced, message: nil, server: client.server})

          Logger.info(
            "kubernetes provider synced (#{Enum.map_join(kinds, ", ", fn {k, v} -> "#{map_size(v.items)} #{k}" end)})"
          )

          {:noreply, schedule_discover(state)}

        {:error, reason, state} ->
          {:noreply, reconnect_later(state, reason)}
      end
    else
      {:error, reason} -> {:noreply, reconnect_later(state, reason)}
    end
  end

  @impl true
  def handle_info(:reconnect, state), do: {:noreply, state, {:continue, :connect}}

  def handle_info(:recompute, state), do: {:noreply, recompute(%{state | timer: nil})}

  def handle_info(:discover, state), do: {:noreply, discover(%{state | discover: nil})}

  def handle_info(message, state) do
    case owner(state, message) do
      {kind, {:ok, parts}} -> handle_parts(kind, parts, state)
      {_kind, {:error, reason}} -> {:noreply, reconnect_later(state, {:watch, reason})}
      nil -> {:noreply, state}
    end
  end

  # Which watch a message belongs to.
  defp owner(state, message) do
    Enum.find_value(state.kinds, fn
      {kind, %{resp: %Req.Response{} = resp}} ->
        case Req.parse_message(resp, message) do
          :unknown -> nil
          result -> {kind, result}
        end

      _ ->
        nil
    end)
  end

  # ── watching ───────────────────────────────────────────────────────────────

  defp handle_parts(kind, parts, state) do
    Enum.reduce_while(parts, {:noreply, state}, fn
      {:data, chunk}, {:noreply, s} ->
        k = s.kinds[kind]
        {events, rest} = Events.split(k.buffer <> chunk)
        s = put_kind(s, kind, %{k | buffer: rest})

        case apply_events(kind, events, s) do
          {:ok, s} -> {:cont, {:noreply, s}}
          {:error, reason} -> {:halt, {:noreply, reconnect_later(s, reason)}}
        end

      :done, {:noreply, s} ->
        # The server ended the watch (timeoutSeconds): watch again.
        s = put_kind(s, kind, %{s.kinds[kind] | resp: nil, buffer: ""})

        case watch(s, kind) do
          {:ok, s} ->
            {:halt, {:noreply, s}}

          {:error, {:watch, _, {:http, gone}}, s}
          when gone in [403, 404] and is_map_key(@gateway_map, kind) ->
            {:halt, {:noreply, drop_kind(s, kind)}}

          {:error, reason, s} ->
            {:halt, {:noreply, reconnect_later(s, reason)}}
        end

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp apply_events(kind, events, state) do
    Enum.reduce_while(events, {:ok, state}, fn ev, {:ok, s} ->
      k = s.kinds[kind]
      obj = ev["object"] || %{}
      rv = get_in(obj, ["metadata", "resourceVersion"]) || k.rv

      case ev["type"] do
        t when t in ["ADDED", "MODIFIED"] ->
          items = Map.put(k.items, uid(obj), slim(obj))
          {:cont, {:ok, s |> put_kind(kind, %{k | items: items, rv: rv}) |> changed()}}

        "DELETED" ->
          items = Map.delete(k.items, uid(obj))
          {:cont, {:ok, s |> put_kind(kind, %{k | items: items, rv: rv}) |> changed()}}

        "BOOKMARK" ->
          {:cont, {:ok, put_kind(s, kind, %{k | rv: rv})}}

        "ERROR" ->
          {:halt, {:error, {:watch_error, kind, obj["code"], obj["message"]}}}

        _ ->
          {:cont, {:ok, s}}
      end
    end)
  end

  defp changed(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :recompute, state.debounce_ms)}

  defp changed(state), do: state

  defp put_kind(state, kind, k), do: %{state | kinds: Map.put(state.kinds, kind, k)}

  # ── listing ────────────────────────────────────────────────────────────────

  defp client(%{client: %{} = c}), do: {:ok, c}

  defp client(state) do
    case Client.new(state.config) do
      {:ok, c} -> {:ok, c}
      {:error, msg} -> {:error, {:config, msg}}
    end
  end

  # Gateway API kinds are optional: without their CRDs (404) or the right
  # to read them (403), envex routes Ingresses only, and looks again later.
  defp list_all(client, kind_list) do
    Enum.reduce_while(kind_list, {:ok, %{}, []}, fn {kind, {path, params}}, {:ok, acc, missing} ->
      case list_kind(client, kind, path, params) do
        {:ok, k} -> {:cont, {:ok, Map.put(acc, kind, k), missing}}
        :missing -> {:cont, {:ok, acc, missing ++ [kind]}}
        {:error, reason} -> {:halt, {:error, {:list, kind, reason}}}
      end
    end)
  end

  defp list_kind(client, kind, path, params) do
    case Client.list(client, path, params) do
      {:error, {:http, status, _}}
      when status in [403, 404] and is_map_key(@gateway_map, kind) ->
        :missing

      {:ok, items, rv} ->
        {:ok,
         %{
           path: path,
           params: params,
           items: Map.new(items, &{uid(&1), slim(&1)}),
           rv: rv,
           resp: nil,
           buffer: ""
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp schedule_discover(%{missing: []} = state), do: state

  defp schedule_discover(state) do
    if state.discover, do: Process.cancel_timer(state.discover)
    %{state | discover: Process.send_after(self(), :discover, state.discover_ms)}
  end

  # Lists the missing kinds again; those found (CRDs installed since, or
  # RBAC granted) are watched from now on.
  defp discover(%{client: nil} = state), do: state

  defp discover(state) do
    kinds = Keyword.take(state.kind_list, state.missing)

    result =
      Enum.reduce_while(kinds, {:ok, state, []}, fn {kind, {path, params}}, {:ok, s, found} ->
        with {:ok, k} <- list_kind(s.client, kind, path, params),
             {:ok, s} <- watch(put_kind(s, kind, k), kind) do
          {:cont, {:ok, %{s | missing: List.delete(s.missing, kind)}, found ++ [kind]}}
        else
          :missing -> {:cont, {:ok, s, found}}
          {:error, reason, s} -> {:halt, {:error, reason, s}}
          {:error, reason} -> {:halt, {:error, {:list, kind, reason}, s}}
        end
      end)

    case result do
      {:ok, s, []} ->
        schedule_discover(s)

      {:ok, s, found} ->
        Logger.info("kubernetes provider: now watching #{Enum.join(found, ", ")}")
        s |> changed() |> schedule_discover()

      {:error, reason, s} ->
        reconnect_later(s, reason)
    end
  end

  # An optional kind whose CRD was removed: forget its objects, look for it again.
  defp drop_kind(state, kind) do
    Logger.info("kubernetes provider: #{kind} are gone (CRD removed?); looking again later")

    %{state | kinds: Map.delete(state.kinds, kind), missing: state.missing ++ [kind]}
    |> changed()
    |> schedule_discover()
  end

  defp watch_all(state) do
    Enum.reduce_while(Map.keys(state.kinds), {:ok, state}, fn kind, {:ok, s} ->
      case watch(s, kind) do
        {:ok, s} -> {:cont, {:ok, s}}
        {:error, reason, s} -> {:halt, {:error, reason, s}}
      end
    end)
  end

  defp watch(state, kind) do
    k = state.kinds[kind]

    case Client.watch(state.client, k.path, k.rv, state.watch_timeout_s, k.params) do
      {:ok, resp} -> {:ok, put_kind(state, kind, %{k | resp: resp, buffer: ""})}
      {:error, reason} -> {:error, {:watch, kind, reason}, state}
    end
  end

  # ── output ─────────────────────────────────────────────────────────────────

  defp recompute(state) do
    objects =
      %{
        ingresses: items(state, :ingresses),
        services: items(state, :services),
        slices: items(state, :slices)
      }
      |> Map.merge(
        if(gateway?(state),
          do: Map.new(Keyword.keys(@gateway_kinds), &{&1, items(state, &1)}),
          else: %{}
        )
      )

    opts = [
      class: state.class,
      default_class: state.default_class,
      prefix: state.prefix,
      controller: state.controller,
      secrets: secrets?(state)
    ]

    analysis =
      if gateway?(state),
        do: Gateway.analyze(Map.put(objects, :secrets, items(state, :secrets)), opts),
        else: nil

    opts = Keyword.put(opts, :gateway_analysis, analysis)

    # Certificates first, so the compile the new workloads start has them.
    cert_diags = sync_certs(state, objects.ingresses, analysis)

    {workloads, diags} = Mapper.workloads(objects, opts)

    Store.replace_all(@provider, workloads)
    Store.put_diagnostics(@provider, cert_diags ++ diags)

    :ets.insert(@table, {:ingresses, Mapper.ingresses(objects, opts)})

    put_status(%{
      counts: Map.new(state.kinds, fn {k, v} -> {k, map_size(v.items)} end),
      routed:
        length(
          objects.ingresses
          |> Enum.filter(&Mapper.ours?(&1, state.class, state.default_class))
        ),
      pods:
        workloads
        |> Enum.map(& &1.networks["k8s"])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> length(),
      gateway: gateway?(state),
      gateways: if(analysis, do: map_size(analysis.gateways), else: 0),
      httproutes:
        if(analysis,
          do: Enum.count(analysis.routes, fn {_, v} -> v.parents != [] end),
          else: 0
        ),
      grpcroutes:
        if(analysis,
          do: Enum.count(analysis.grpcroutes, fn {_, v} -> v.parents != [] end),
          else: 0
        ),
      tcproutes:
        if(analysis,
          do: Enum.count(analysis.tcproutes, fn {_, v} -> v.parents != [] end),
          else: 0
        ),
      tlsroutes:
        if(analysis,
          do: Enum.count(analysis.tlsroutes, fn {_, v} -> v.parents != [] end),
          else: 0
        ),
      udproutes:
        if(analysis,
          do: Enum.count(Map.get(analysis, :udproutes, %{}), fn {_, v} -> v.parents != [] end),
          else: 0
        )
    })

    state
    |> publish_status(objects.ingresses)
    |> publish_gateway_status(objects, analysis)
  end

  defp secrets?(state), do: Keyword.has_key?(state.kind_list, :secrets) and state.certs_dir != nil

  defp sync_certs(state, ingresses, analysis) do
    if secrets?(state) do
      secrets =
        Map.new(items(state, :secrets), fn s ->
          {{get_in(s, ["metadata", "namespace"]), get_in(s, ["metadata", "name"])}, s}
        end)

      refs =
        Mapper.tls_secrets(ingresses, state.class, state.default_class)
        |> merge_refs(if(analysis, do: analysis.certificates, else: []))

      {certs, diags} = Certs.sync(refs, secrets, Path.join(state.certs_dir, ".k8s"))

      if certs != certificates() do
        :ets.insert(@table, {:certs, certs})
        Envex.Planner.recompile()
      end

      diags
    else
      []
    end
  end

  # Ingress and Gateway refs to the same Secret: one ref, all the hosts.
  defp merge_refs(a, b) do
    (a ++ b)
    |> Enum.group_by(&{&1.namespace, &1.secret})
    |> Enum.map(fn {{ns, secret}, refs} ->
      %{
        namespace: ns,
        secret: secret,
        hosts: refs |> Enum.flat_map(& &1.hosts) |> Enum.uniq() |> Enum.sort()
      }
    end)
    |> Enum.sort_by(&{&1.namespace, &1.secret})
  end

  # Status of our GatewayClasses, Gateways and HTTPRoutes (needs patch on
  # their status). A refused write (403, 404) isn't retried until the next
  # reconnect; a conflict (409) is followed by the newer object's event.
  defp publish_gateway_status(state, _objects, nil), do: state
  defp publish_gateway_status(%{gateway_status: false} = state, _objects, _analysis), do: state

  defp publish_gateway_status(state, objects, analysis) do
    objects
    |> GatewayStatus.patches(analysis, controller: state.controller, addresses: state.status)
    |> Enum.reduce(state, fn {path, body}, s ->
      if MapSet.member?(s.status_refused, path) do
        s
      else
        case Client.merge_patch(s.client, path, body) do
          :ok ->
            s

          {:error, {:http, 409, _}} ->
            s

          {:error, {:http, code, _} = reason} when code in [403, 404] ->
            Logger.warning("kubernetes: cannot write status #{path}: #{inspect(reason)}")
            %{s | status_refused: MapSet.put(s.status_refused, path)}

          {:error, reason} ->
            Logger.warning("kubernetes: cannot write status #{path}: #{inspect(reason)}")
            s
        end
      end
    end)
  end

  # Writes our address into the status of every Ingress of our class (opt-in:
  # needs `patch` on `ingresses/status`). A refused write isn't retried until
  # the next reconnect.
  defp publish_status(%{status: []} = state, _ingresses), do: state

  defp publish_status(state, ingresses) do
    want =
      for a <- state.status do
        if match?({:ok, _}, :inet.parse_address(String.to_charlist(a))),
          do: %{"ip" => a},
          else: %{"hostname" => a}
      end

    Enum.reduce(ingresses, state, fn ing, s ->
      key = {get_in(ing, ["metadata", "namespace"]), get_in(ing, ["metadata", "name"])}
      have = get_in(ing, ["status", "loadBalancer", "ingress"]) || []

      if Mapper.ours?(ing, s.class, s.default_class) and have != want and
           not MapSet.member?(s.status_refused, key) do
        {ns, name} = key
        path = "/apis/networking.k8s.io/v1/namespaces/#{ns}/ingresses/#{name}/status"
        body = %{"status" => %{"loadBalancer" => %{"ingress" => want}}}

        case Client.merge_patch(s.client, path, body) do
          :ok ->
            s

          {:error, reason} ->
            Logger.warning(
              "kubernetes: cannot set the status of ingress #{ns}/#{name}: #{inspect(reason)}"
            )

            %{s | status_refused: MapSet.put(s.status_refused, key)}
        end
      else
        s
      end
    end)
  end

  # The Gateway API CRDs are installed and readable (gateways and httproutes
  # are listed).
  defp gateway?(state),
    do: Map.has_key?(state.kinds, :gateways) and Map.has_key?(state.kinds, :httproutes)

  defp items(state, kind),
    do: state.kinds |> Map.get(kind, %{items: %{}}) |> Map.fetch!(:items) |> Map.values()

  defp reconnect_later(state, reason) do
    Logger.warning("kubernetes provider: #{describe(reason)}; reconnecting in #{state.backoff}ms")

    for {_, %{resp: %Req.Response{} = r}} <- state.kinds, do: Req.cancel_async_response(r)
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.discover, do: Process.cancel_timer(state.discover)

    # Keep the last known routes, but say the cluster can't be reached;
    # never hold the other providers back.
    Store.put_diagnostics(@provider, [
      Diagnostic.error(:k8s_unreachable, "Kubernetes: #{describe(reason)}",
        workload: "kubernetes"
      )
    ])

    Store.mark_synced(@provider)
    put_status(%{state: :error, message: describe(reason)})
    Process.send_after(self(), :reconnect, state.backoff)

    %{
      state
      | kinds: Map.new(state.kinds, fn {k, v} -> {k, %{v | resp: nil, buffer: ""}} end),
        timer: nil,
        discover: nil,
        status_refused: MapSet.new(),
        # A config problem needs a new client; network problems keep it.
        client: if(match?({:config, _}, reason), do: nil, else: state.client),
        backoff: min(state.backoff * 2, @backoff_max)
    }
  end

  @doc false
  def describe({:config, msg}), do: msg
  def describe({:list, kind, {:http, 403, _}}), do: "not allowed to list #{kind} (RBAC)"
  def describe({:list, kind, {:http, s, m}}), do: "listing #{kind}: HTTP #{s} #{m}"
  def describe({:list, kind, e}), do: "listing #{kind}: #{error_text(e)}"
  def describe({:watch, kind, e}), do: "watching #{kind}: #{error_text(e)}"
  def describe({:watch, e}), do: "watch stream: #{error_text(e)}"
  def describe({:watch_error, kind, code, msg}), do: "watching #{kind}: #{code} #{msg}"
  def describe(other), do: inspect(other)

  defp error_text(%{__exception__: true} = e), do: Exception.message(e)
  defp error_text({:http, s}), do: "HTTP #{s}"
  defp error_text(e), do: inspect(e)

  defp uid(obj),
    do:
      get_in(obj, ["metadata", "uid"]) ||
        "#{get_in(obj, ["metadata", "namespace"])}/#{get_in(obj, ["metadata", "name"])}"

  # Only what the mapper reads: less memory for big clusters.
  defp slim(obj) do
    obj
    |> Map.take(["metadata", "spec", "ports", "endpoints", "addressType", "status", "data"])
    |> Map.update("metadata", %{}, &Map.drop(&1, ["managedFields"]))
  end
end
