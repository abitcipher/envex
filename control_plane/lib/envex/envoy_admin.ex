defmodule Envex.EnvoyAdmin do
  @moduledoc """
  Read-only view of each Envoy's admin API: what Envoy *actually* runs, next
  to what envex intended.

  Reads `/server_info` and `/clusters?format=json` only when something
  changed, never on a timer: at start, when `Envex.Telemetry` sees a node's
  pushed cluster gauges change (`refresh/1`), and when an Envoy ACKs new
  clusters or endpoints. Bursts are merged (#{300} ms). Broadcasts
  `{:envoy_admin, data}` on `"envex:envoy"`. Liveness and uptime come
  from the pushed stats (`Envex.Telemetry`), not from here.
  On-demand reads (`config_dump/2`, `stats/3`) use a fixed allowlist: no
  caller-supplied path ever reaches Envoy, and nothing mutating (such as
  `/quitquitquit` or `/logging`) is reachable.

  Targets: `ENVOY_ADMIN_URLS="envoy-edge-1=http://envoy:9901,..."`.
  """

  use GenServer

  @topic "envex:envoy"
  @debounce_ms 300

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc "Latest poll per Envoy: `%{id => %{reachable?, server_info, ready, clusters, error, at}}`."
  def all do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, :all), else: %{}
  end

  @doc "Reads one node's state again (soon; bursts are merged)."
  def refresh(id), do: GenServer.cast(__MODULE__, {:refresh, id})

  @doc "Dynamic resources as Envoy runs them, keyed by short type (CDS, EDS, LDS, RDS, SDS)."
  def config_dump(id), do: with_target(id, &fetch_config_dump/1)

  @doc "Counters and gauges whose name matches `filter` (a plain substring)."
  def stats(id, filter) when is_binary(filter) do
    with_target(id, fn base ->
      with {:ok, body} <- get(base, "/stats", format: "json", filter: Regex.escape(filter)) do
        {:ok, for(%{"name" => n, "value" => v} <- body["stats"] || [], do: {n, v})}
      end
    end)
  end

  @doc "Parses `ENVOY_ADMIN_URLS`."
  def parse_targets(nil), do: []

  def parse_targets(spec) do
    for pair <- String.split(spec, ",", trim: true),
        [id, url] <- [String.split(String.trim(pair), "=", parts: 2)],
        do: {id, url}
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)
    targets = config[:targets] || parse_targets(config[:urls])
    state = %{targets: targets, data: %{}, pending: MapSet.new(), timer: nil}
    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    # New clusters or endpoints acknowledged by an Envoy change what it runs.
    Envex.Bridge.subscribe()
    {:noreply, poll(state, Enum.map(state.targets, &elem(&1, 0)))}
  end

  @impl true
  def handle_cast({:refresh, id}, state), do: {:noreply, schedule(state, id)}

  @impl true
  def handle_info(:poll, state) do
    {:noreply, poll(%{state | timer: nil, pending: MapSet.new()}, MapSet.to_list(state.pending))}
  end

  def handle_info({:event, %{event: {:acked, %{type_url: url, node_id: id}}}}, state) do
    if String.ends_with?(url, ["ClusterLoadAssignment", ".Cluster"]),
      do: {:noreply, schedule(state, id)},
      else: {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:all, _from, state), do: {:reply, state.data, state}

  def handle_call({:target, id}, _from, state),
    do: {:reply, List.keyfind(state.targets, id, 0), state}

  defp schedule(state, id) do
    if List.keymember?(state.targets, id, 0) do
      timer = state.timer || Process.send_after(self(), :poll, @debounce_ms)
      %{state | pending: MapSet.put(state.pending, id), timer: timer}
    else
      state
    end
  end

  defp poll(state, ids) do
    updates =
      state.targets
      |> Enum.filter(fn {id, _} -> id in ids end)
      |> Task.async_stream(fn {id, base} -> {id, fetch_status(base)} end,
        timeout: 5_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, {id, status}}, acc -> Map.put(acc, id, status)
        {:exit, _}, acc -> acc
      end)

    data = Map.merge(state.data, updates)
    if updates != %{}, do: Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:envoy_admin, data})
    %{state | data: data}
  end

  defp fetch_status(base) do
    now = DateTime.utc_now()

    with {:ok, info} <- get(base, "/server_info"),
         {:ok, clusters} <- get(base, "/clusters", format: "json") do
      %{
        reachable?: true,
        server_info: summarize_info(info),
        ready: info["state"] == "LIVE",
        clusters: summarize_clusters(clusters),
        error: nil,
        at: now
      }
    else
      {:error, reason} ->
        %{
          reachable?: false,
          server_info: nil,
          ready: false,
          clusters: %{},
          error: inspect(reason),
          at: now
        }
    end
  end

  defp summarize_info(info) do
    %{
      version: info["version"] |> to_string() |> String.split("/") |> Enum.at(1, info["version"]),
      state: info["state"],
      uptime: info["uptime_current_epoch"],
      hot_restart_version: info["hot_restart_version"]
    }
  end

  # %{cluster => %{"ip:port" => %{health: "HEALTHY", flags: [...], rq_total: n, cx_active: n}}}
  defp summarize_clusters(%{"cluster_statuses" => statuses}) do
    for %{"name" => name} = c <- statuses, into: %{} do
      hosts =
        for h <- c["host_statuses"] || [], into: %{} do
          %{"socket_address" => %{"address" => ip, "port_value" => port}} = h["address"]

          stats =
            Map.new(
              h["stats"] || [],
              &{&1["name"], String.to_integer(to_string(&1["value"] || 0))}
            )

          hs = h["health_status"] || %{}
          flags = for {k, true} <- hs, do: k

          {"#{ip}:#{port}",
           %{
             health: hs["eds_health_status"] || "UNKNOWN",
             flags: flags,
             rq_total: stats["rq_total"] || 0,
             rq_error: stats["rq_error"] || 0,
             cx_active: stats["cx_active"] || 0
           }}
        end

      {name, hosts}
    end
  end

  defp summarize_clusters(_), do: %{}

  @dump_resources [
    {"CDS", "dynamic_active_clusters", ["cluster"]},
    {"LDS", "dynamic_listeners", ["active_state", "listener"]},
    {"RDS", "dynamic_route_configs", ["route_config"]},
    {"EDS", "dynamic_endpoint_configs", ["endpoint_config"]},
    # File references only: keys stay on disk (Envoy redacts inline keys anyway).
    {"SDS", "dynamic_active_secrets", ["secret"]}
  ]

  defp fetch_config_dump(base) do
    Enum.reduce_while(@dump_resources, {:ok, %{}}, fn {short, resource, path}, {:ok, acc} ->
      params = [resource: resource] ++ if(short == "EDS", do: [include_eds: ""], else: [])

      case get(base, "/config_dump", params) do
        {:ok, body} ->
          items =
            for config <- body["configs"] || [],
                item = get_in(config, path),
                item != nil,
                do: {item["name"] || item["cluster_name"], item}

          {:cont, {:ok, Map.put(acc, short, Map.new(items))}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp with_target(id, fun) do
    case GenServer.whereis(__MODULE__) && GenServer.call(__MODULE__, {:target, id}) do
      {^id, base} -> fun.(base)
      _ -> {:error, :unknown_envoy}
    end
  end

  defp get(base, path, params \\ []) do
    case Req.get(base <> path,
           params: params,
           retry: false,
           receive_timeout: 3_000,
           connect_options: [timeout: 2_000]
         ) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> Jason.decode(body)
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, e} -> {:error, e}
    end
  end
end
