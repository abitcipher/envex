defmodule Envex.Providers.Kubernetes.Mapper do
  @moduledoc """
  Kubernetes objects → workloads, for `Envex.Providers.Kubernetes`. Pure.

  Every path of an Ingress of our class (`spec.ingressClassName`, or the
  older `kubernetes.io/ingress.class` annotation) becomes one label route;
  every ready address of the backend Service's EndpointSlices becomes one
  workload carrying the routes to it, on the pseudo-network `"k8s"`
  (pod IPs, which Envoy in the cluster reaches directly). So the compiler
  treats an Ingress exactly like labelled containers.

  Route options are `edge.*` annotations, on the Service (all its routes)
  or the Ingress (its routes; it wins over the Service). Hosts, paths,
  ports and service names come from the Ingress only. Hosts in `spec.tls`
  get `tls=true` (a certificate from ACME).

  Addresses: `ready` serves; `terminating` but still `serving` drains;
  anything else is withheld (shown as starting).
  """

  alias Envex.{Diagnostic, Labels, Workload}
  alias Envex.Providers.Kubernetes.Gateway

  @network "k8s"
  # Set from the Ingress, never from annotations.
  @owned ~w(host port path path.exact path.regex service network)

  def network, do: @network

  @type objects :: %{
          required(:ingresses) => [map()],
          required(:services) => [map()],
          required(:slices) => [map()],
          optional(atom()) => [map()]
        }

  @doc """
  `{workloads, diagnostics}`, from Ingresses and, when `objects` has them,
  Gateway API objects (`Envex.Providers.Kubernetes.Gateway`). Options:
  `:class` (default `"envex"`), `:default_class`, `:controller`, `:prefix`
  (default `"edge."`).
  """
  @spec workloads(objects(), keyword()) :: {[Workload.t()], [Diagnostic.t()]}
  def workloads(objects, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, "edge.")
    services = Map.new(objects.services, &{key(&1), &1})
    slices = Enum.group_by(objects.slices, &slice_service/1)
    {routes, diags} = all_routes(objects, opts)
    {redirects, routes} = Enum.split_with(routes, &is_nil(&1.service))

    {tcp, routes} =
      routes |> weigh(services, slices) |> Enum.split_with(&(&1[:kind] in [:tcp, :udp]))

    {ws, ds} =
      routes
      |> Enum.group_by(&{&1.namespace, &1.service, &1.port_ref})
      |> Enum.sort()
      |> Enum.reduce({Enum.map(redirects, &redirect_workload(&1, prefix)), diags}, fn
        {{ns, svc, port_ref}, rs}, {ws, ds} ->
          {new_ws, new_ds} = backend(ns, svc, port_ref, rs, services, slices, prefix)
          {ws ++ new_ws, ds ++ new_ds}
      end)

    Enum.reduce(tcp, {ws, ds}, fn r, {ws, ds} ->
      {new_ws, new_ds} = tcp_backend(r, services, slices, prefix)
      {ws ++ new_ws, ds ++ new_ds}
    end)
  end

  defp all_routes(objects, opts) do
    {routes, diags} = routes(objects.ingresses, opts)

    # The provider passes the analysis it also writes status from.
    {gw_routes, gw_diags} =
      cond do
        a = opts[:gateway_analysis] -> {a.entries, a.diagnostics}
        Map.has_key?(objects, :httproutes) -> Gateway.routes(objects, opts)
        true -> {[], []}
      end

    {routes ++ gw_routes, diags ++ gw_diags}
  end

  @doc """
  Where each label route comes from, for the console:
  `%{{source, route name} => "<namespace>/<ingress>" | "HTTPRoute <ns>/<name>"}`
  (the workloads' `source` and the route's name).
  """
  def ingresses(objects, opts \\ [])

  def ingresses(ingresses, opts) when is_list(ingresses),
    do: ingresses(%{ingresses: ingresses}, opts)

  def ingresses(objects, opts) do
    {routes, _} = all_routes(objects, opts)

    # TCP and UDP routes by their IR name (Compiler.Tcp: "tcp-<route>").
    Map.new(routes, fn
      %{kind: :tcp} = r -> {{:tcp, "tcp-" <> r.name}, r.origin}
      %{kind: :udp} = r -> {{:udp, "udp-" <> r.name}, r.origin}
      r -> {{r.source, r.name}, r.origin}
    end)
  end

  defp routes(ingresses, opts) do
    class = Keyword.get(opts, :class, "envex")
    default? = Keyword.get(opts, :default_class, false)
    prefix = Keyword.get(opts, :prefix, "edge.")

    ingresses
    |> Enum.filter(&ours?(&1, class, default?))
    |> Enum.sort_by(&{created(&1), key(&1)})
    |> Enum.map(&ingress_routes(&1, prefix))
    |> Enum.reduce({[], []}, fn {rs, ds}, {acc, dacc} -> {acc ++ rs, dacc ++ ds} end)
  end

  @doc """
  Whether an Ingress belongs to `class`; with `default?` (envex is the
  cluster's default class) also one that names no class at all.
  """
  def ours?(ing, class, default? \\ false) do
    named = get_in(ing, ["spec", "ingressClassName"])
    old = get_in(ing, ["metadata", "annotations", "kubernetes.io/ingress.class"])
    named == class or old == class or (default? and named == nil and old == nil)
  end

  # ── Ingress → routes ───────────────────────────────────────────────────────

  defp ingress_routes(ing, prefix) do
    ns = get_in(ing, ["metadata", "namespace"]) || "default"
    name = get_in(ing, ["metadata", "name"]) || "ingress"
    where = "ingress #{ns}/#{name}"
    {options, ann_diags} = annotations(ing, prefix, where)

    tls_hosts =
      for t <- get_in(ing, ["spec", "tls"]) || [],
          h <- t["hosts"] || [],
          into: MapSet.new(),
          do: String.downcase(h)

    base = route_base(name)
    created = created(ing)

    route = fn route_name, host, path_kv, svc, port_ref ->
      tls =
        if MapSet.member?(tls_hosts, host) and not Map.has_key?(options, "tls"),
          do: %{"tls" => "true"},
          else: %{}

      %{
        namespace: ns,
        ingress: name,
        origin: "#{ns}/#{name}",
        source: "#{ns}/#{svc}",
        weights: nil,
        name: route_name,
        service: svc,
        port_ref: port_ref,
        created_at: created,
        options: options |> Map.merge(tls) |> Map.merge(path_kv) |> Map.put("host", host)
      }
    end

    rules =
      for {rule, ri} <- Enum.with_index(get_in(ing, ["spec", "rules"]) || []),
          {path, pi} <- Enum.with_index(get_in(rule, ["http", "paths"]) || []) do
        route_name = "#{base}-#{ri}-#{pi}"
        ctx = [workload: where, route: route_name]

        with {:ok, host} <- host(rule["host"], ctx),
             {:ok, matches} <- path(path, ctx),
             {:ok, svc, port_ref} <- service_backend(path["backend"], ctx) do
          rs =
            for {suffix, kv} <- matches, do: route.(route_name <> suffix, host, kv, svc, port_ref)

          {:ok, rs}
        end
      end

    # The default backend answers what no rule matches: any other host.
    default =
      case get_in(ing, ["spec", "defaultBackend"]) do
        nil ->
          []

        backend ->
          route_name = "#{base}-default"

          case service_backend(backend, workload: where, route: route_name) do
            {:ok, svc, port_ref} ->
              [{:ok, [route.(route_name, "*", %{"path" => "/"}, svc, port_ref)]}]

            error ->
              [error]
          end
      end

    results = rules ++ default

    {for({:ok, rs} <- results, r <- rs, do: r), ann_diags ++ for({:error, d} <- results, do: d)}
  end

  @doc """
  The TLS Secrets the Ingresses of `class` name, with the hosts each one
  should serve: `[%{namespace, secret, hosts}]`.
  """
  def tls_secrets(ingresses, class \\ "envex", default? \\ false) do
    for ing <- ingresses,
        ours?(ing, class, default?),
        t <- get_in(ing, ["spec", "tls"]) || [],
        is_binary(t["secretName"]) and t["secretName"] != "" do
      %{
        namespace: get_in(ing, ["metadata", "namespace"]) || "default",
        secret: t["secretName"],
        hosts: Enum.map(t["hosts"] || [], &String.downcase/1)
      }
    end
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

  # A label route name: lowercase letters, digits and '-', no dots.
  defp route_base(name) do
    clean = name |> String.downcase() |> String.replace(~r/[^a-z0-9-]+/, "-") |> String.trim("-")

    if byte_size(clean) <= 30,
      do: clean,
      else: String.slice(clean, 0, 23) <> "-" <> hash(name)
  end

  defp hash(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower) |> binary_part(0, 6)

  # A rule without a host matches every host.
  defp host(nil, _ctx), do: {:ok, "*"}

  defp host(h, ctx) do
    h = String.downcase(h)

    if String.starts_with?(h, "*.") or Regex.match?(~r/^[a-z0-9.-]+$/, h),
      do: {:ok, h},
      else: {:error, Diagnostic.error(:k8s_invalid, "invalid host #{inspect(h)}", ctx)}
  end

  # Route matches for one Ingress path: `[{route name suffix, options}]`.
  # Kubernetes' Prefix matches whole path elements (/foo matches /foo and
  # /foo/bar, not /foobar): an exact route plus a prefix route on "/foo/".
  defp path(%{"pathType" => "Exact"} = p, _ctx),
    do: {:ok, [{"", %{"path.exact" => p["path"] || "/"}}]}

  defp path(%{"pathType" => "Prefix"} = p, _ctx) do
    case String.trim_trailing(p["path"] || "/", "/") do
      "" -> {:ok, [{"", %{"path" => "/"}}]}
      base -> {:ok, [{"", %{"path" => base <> "/"}}, {"e", %{"path.exact" => base}}]}
    end
  end

  # Implementation-specific: a plain string prefix, like edge.path.
  defp path(%{"pathType" => "ImplementationSpecific"} = p, _ctx),
    do: {:ok, [{"", %{"path" => p["path"] || "/"}}]}

  defp path(p, ctx),
    do:
      {:error, Diagnostic.error(:k8s_invalid, "unknown pathType #{inspect(p["pathType"])}", ctx)}

  defp service_backend(%{"service" => %{"name" => svc, "port" => port}}, ctx) do
    case port do
      %{"number" => n} when is_integer(n) -> {:ok, svc, n}
      %{"name" => n} when is_binary(n) -> {:ok, svc, n}
      _ -> {:error, Diagnostic.error(:k8s_invalid, "backend service #{svc} has no port", ctx)}
    end
  end

  defp service_backend(_, ctx),
    do:
      {:error,
       Diagnostic.warning(
         :k8s_unsupported,
         "only Service backends are supported (not resource backends); skipped",
         ctx
       )}

  # `edge.*` annotations → route options (keys without the prefix).
  defp annotations(obj, prefix, where) do
    (get_in(obj, ["metadata", "annotations"]) || %{})
    |> Enum.filter(fn {k, _} -> String.starts_with?(k, prefix) end)
    |> Enum.sort()
    |> Enum.reduce({%{}, []}, fn {k, v}, {opts, ds} ->
      key = String.replace_prefix(k, prefix, "")

      cond do
        key in @owned ->
          {opts,
           ds ++
             [
               Diagnostic.warning(
                 :k8s_annotation,
                 "annotation #{k} ignored: the Ingress sets #{key}",
                 workload: where
               )
             ]}

        Labels.route_key?(key) ->
          {Map.put(opts, key, to_string(v)), ds}

        true ->
          {opts,
           ds ++
             [
               Diagnostic.warning(
                 :k8s_annotation,
                 "annotation #{k} is not a route option; ignored",
                 workload: where
               )
             ]}
      end
    end)
  end

  # ── routes → workloads (one per address) ───────────────────────────────────

  # Backends sharing a route (Gateway API backendRefs) get a share of its
  # requests in proportion to their weight: each pod a `weight` (1-128),
  # their weight divided among their ready pods.
  defp weigh(routes, services, slices) do
    ready =
      routes
      |> Enum.flat_map(fn r ->
        protocol = if r[:kind] == :udp, do: "UDP", else: "TCP"
        for k <- Map.keys(r.weights || %{}), do: {k, protocol}
      end)
      |> Enum.uniq()
      |> Map.new(fn {{ns, svc, port_ref} = k, protocol} ->
        {k, ready_count(ns, svc, port_ref, services, slices, protocol)}
      end)

    Enum.map(routes, fn
      %{weights: ws} = r when is_map(ws) ->
        per = for {k, w} <- ws, ready[k] > 0, into: %{}, do: {k, w / ready[k]}
        top = per |> Map.values() |> Enum.max(fn -> 0 end)

        case per[{r.namespace, r.service, r.port_ref}] do
          nil ->
            r

          share ->
            w = share |> Kernel.*(128 / top) |> round() |> max(1)
            %{r | options: Map.put(r.options, "weight", Integer.to_string(w))}
        end

      r ->
        r
    end)
  end

  defp ready_count(ns, svc, port_ref, services, slices, protocol) do
    with %{} = service <- services[{ns, svc}],
         {:ok, port} <- service_port(service, port_ref, [], protocol) do
      slices
      |> Map.get({ns, svc}, [])
      |> addresses(port["name"] || "", protocol)
      |> Enum.count(& &1.ready)
    else
      _ -> 0
    end
  end

  # A redirect answers by itself: a workload that only carries its route.
  defp redirect_workload(r, prefix) do
    labels =
      for {k, v} <- r.options, into: %{(prefix <> "enable") => "true"} do
        {"#{prefix}routes.#{r.name}.#{k}", v}
      end

    %Workload{
      provider: :kubernetes,
      id: "#{r.source}##{r.name}",
      name: "#{r.origin}@redirect",
      labels: labels,
      networks: %{},
      exposed_ports: [],
      created_at: r.created_at,
      state: :running,
      health: :none,
      group_hint: r.name,
      source: r.source,
      target: nil,
      image: nil
    }
  end

  defp backend(ns, svc, port_ref, routes, services, slices, prefix) do
    where = "service #{ns}/#{svc}"
    ctx = [workload: where, route: Enum.map_join(routes, ", ", & &1.name)]

    with {:ok, service} <- fetch_service(services, ns, svc, ctx),
         {:ok, port} <- service_port(service, port_ref, ctx) do
      {svc_options, svc_diags} = annotations(service, prefix, where)
      addresses = addresses(Map.get(slices, {ns, svc}, []), port["name"] || "")

      labels =
        routes
        |> Enum.flat_map(fn r ->
          for {k, v} <- Map.merge(svc_options, r.options),
              do: {"#{prefix}routes.#{r.name}.#{k}", v}
        end)
        |> Map.new()
        |> Map.put(prefix <> "enable", "true")

      empty =
        if addresses == [],
          do: [
            Diagnostic.warning(
              :k8s_no_endpoints,
              "no ready pod behind port #{port_text(port_ref)}",
              ctx
            )
          ],
          else: []

      workloads =
        for a <- addresses do
          route_labels =
            for r <- routes,
                kv <- [
                  {"#{prefix}routes.#{r.name}.port", Integer.to_string(a.port)},
                  {"#{prefix}routes.#{r.name}.network", @network}
                ],
                into: %{},
                do: kv

          %Workload{
            provider: :kubernetes,
            id: "#{ns}/#{svc}:#{port_text(port_ref)}@#{a.ip}:#{a.port}",
            name: a.pod || "#{svc}@#{a.ip}",
            labels: Map.merge(labels, route_labels),
            networks: %{@network => a.ip},
            exposed_ports: [a.port],
            # The oldest Ingress among its routes decides conflicts.
            created_at: routes |> Enum.map(& &1.created_at) |> Enum.min(DateTime),
            state: if(a.terminating, do: :draining, else: :running),
            health: if(a.ready or a.terminating, do: :none, else: :starting),
            group_hint: "#{ns}-#{svc}",
            source: "#{ns}/#{svc}",
            target: nil,
            image: nil
          }
        end

      {workloads, svc_diags ++ empty}
    else
      {:error, d} -> {[], [d]}
    end
  end

  # A TCP route (TCPRoute): a workload per ready address of its backend,
  # grouped by the route, so all its backends share one service.
  defp tcp_backend(r, services, slices, prefix) do
    ns = r.namespace
    svc = r.service
    kind = Atom.to_string(r.kind)
    ctx = [workload: "service #{ns}/#{svc}", route: "#{kind}.#{r.name}"]

    with {:ok, service} <- fetch_service(services, ns, svc, ctx),
         protocol = if(r.kind == :udp, do: "UDP", else: "TCP"),
         {:ok, port} <- service_port(service, r.port_ref, ctx, protocol) do
      addresses = addresses(Map.get(slices, {ns, svc}, []), port["name"] || "", protocol)

      labels =
        for {k, v} <- r.options,
            into: %{(prefix <> "enable") => "true"},
            do: {"#{prefix}#{kind}.#{r.name}.#{k}", v}

      empty =
        if addresses == [],
          do: [
            Diagnostic.warning(
              :k8s_no_endpoints,
              "no ready pod behind port #{port_text(r.port_ref)}",
              ctx
            )
          ],
          else: []

      workloads =
        for a <- addresses do
          %Workload{
            provider: :kubernetes,
            id: "#{kind}:#{r.name}:#{ns}/#{svc}@#{a.ip}:#{a.port}",
            name: a.pod || "#{svc}@#{a.ip}",
            labels:
              Map.merge(labels, %{
                "#{prefix}#{kind}.#{r.name}.target_port" => Integer.to_string(a.port),
                "#{prefix}#{kind}.#{r.name}.network" => @network
              }),
            networks: %{@network => a.ip},
            exposed_ports: [a.port],
            created_at: r.created_at,
            state: if(a.terminating, do: :draining, else: :running),
            health: if(a.ready or a.terminating, do: :none, else: :starting),
            # Compiler.Tcp: one service ("tcp-<route>") for all its backends.
            group_hint: r.name,
            source: "#{ns}/#{svc}",
            target: nil,
            image: nil
          }
        end

      {workloads, empty}
    else
      {:error, d} -> {[], [d]}
    end
  end

  defp fetch_service(services, ns, svc, ctx) do
    case services[{ns, svc}] do
      nil ->
        {:error, Diagnostic.warning(:k8s_no_service, "service #{ns}/#{svc} not found", ctx)}

      %{"spec" => %{"type" => "ExternalName"}} ->
        {:error,
         Diagnostic.warning(
           :k8s_unsupported,
           "ExternalName services are not supported; use a route file instead",
           ctx
         )}

      s ->
        {:ok, s}
    end
  end

  # A Service may have the same port number twice, TCP and UDP (DNS).
  defp service_port(service, port_ref, ctx, protocol \\ "TCP") do
    ports = get_in(service, ["spec", "ports"]) || []
    proto = &((&1["protocol"] || "TCP") == protocol)

    found =
      if is_integer(port_ref),
        do:
          Enum.find(ports, &(&1["port"] == port_ref and proto.(&1))) ||
            Enum.find(ports, &(&1["port"] == port_ref)),
        else: Enum.find(ports, &(&1["name"] == port_ref))

    case found do
      nil ->
        {:error,
         Diagnostic.error(:k8s_invalid, "the service has no port #{port_text(port_ref)}", ctx)}

      p ->
        if (p["protocol"] || "TCP") == protocol,
          do: {:ok, p},
          else:
            {:error,
             Diagnostic.error(
               :k8s_invalid,
               "port #{port_text(port_ref)} is not #{protocol}",
               ctx
             )}
    end
  end

  defp port_text(p), do: to_string(p)

  # Addresses of the slices' endpoints for the service port named `name`
  # (EndpointSlice ports carry the Service port's name; "" if unnamed).
  defp addresses(slices, name, protocol \\ "TCP") do
    for s <- slices,
        port =
          Enum.find(
            s["ports"] || [],
            &((&1["name"] || "") == name and (&1["protocol"] || "TCP") == protocol)
          ),
        is_integer(port["port"]),
        s["addressType"] in ["IPv4", nil],
        e <- s["endpoints"] || [],
        c = e["conditions"] || %{},
        # Terminating and no longer serving: gone.
        not (c["terminating"] == true and c["serving"] == false),
        ip <- e["addresses"] || [],
        uniq: true do
      terminating = c["terminating"] == true

      %{
        ip: ip,
        port: port["port"],
        ready: c["ready"] != false and not terminating,
        terminating: terminating,
        pod: get_in(e, ["targetRef", "name"])
      }
    end
    |> Enum.sort_by(&{&1.ip, &1.port})
  end

  defp slice_service(s) do
    {get_in(s, ["metadata", "namespace"]),
     get_in(s, ["metadata", "labels", "kubernetes.io/service-name"])}
  end

  defp key(obj), do: {get_in(obj, ["metadata", "namespace"]), get_in(obj, ["metadata", "name"])}

  defp created(obj) do
    with ts when is_binary(ts) <- get_in(obj, ["metadata", "creationTimestamp"]),
         {:ok, dt, _} <- DateTime.from_iso8601(ts) do
      dt
    else
      _ -> ~U[1970-01-01 00:00:00Z]
    end
  end
end
