defmodule Envex.Telemetry do
  @moduledoc """
  What Envoy pushes, ready for the console. Nothing here polls Envoy.

  * Traffic (`TrafficTick`s from xds_server, one per second with traffic):
    kept per second for #{120} s; once a second a summary (`Summary.compute/3`)
    goes to ETS and out on `"envex:traffic"` as `{:traffic, summary}`. When
    traffic stops, one more summary goes out so rates fall to zero.
  * Requests: the last #{500} sampled requests, new ones broadcast on
    `"envex:requests"` as `{:requests, [sample]}`. Memory only, never
    written to disk; paths carry no query string.
  * Envoy stats (`EnvoyStats`, every ~5 s per node): liveness and uptime.
    A node is unreachable when its stats stop for #{15} s. When a node's
    cluster gauges change, `Envex.EnvoyAdmin.refresh/1` reads the endpoint
    detail once. Changes to liveness broadcast `{:envoy_nodes, nodes}`.
  """

  use GenServer

  alias Envex.Telemetry.Summary

  @table :envex_telemetry
  @traffic_topic "envex:traffic"
  @requests_topic "envex:requests"
  @keep_s 120
  @max_requests 500
  @stale_ms 15_000
  @tick_ms 1_000
  @default_bounds [1, 2, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @traffic_topic)
  def subscribe_requests, do: Phoenix.PubSub.subscribe(Envex.PubSub, @requests_topic)

  @doc "From the bridge: one traffic window."
  def traffic(tick), do: GenServer.cast(__MODULE__, {:traffic, tick})

  @doc "From the bridge: one stats flush from one Envoy."
  def stats(stats), do: GenServer.cast(__MODULE__, {:stats, stats})

  @doc "Latest summary (see `Summary.compute/3`)."
  def summary, do: lookup(:summary, Summary.compute(%{}, @default_bounds, 0))

  @doc "Recent requests, newest first."
  def requests, do: lookup(:requests, [])

  @doc "Per node id: `%{live?, reachable?, uptime_s, memory_bytes, connections, at}`."
  def nodes, do: lookup(:nodes, %{})

  defp lookup(key, default) do
    case :ets.whereis(@table) != :undefined && :ets.lookup(@table, key) do
      [{^key, v}] -> v
      _ -> default
    end
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    :ets.insert(@table, [{:requests, []}, {:nodes, %{}}])
    :timer.send_interval(@tick_ms, :tick)

    {:ok,
     %{
       seconds: %{},
       bounds: @default_bounds,
       active?: false,
       requests: [],
       stats: %{},
       signatures: %{}
     }}
  end

  @impl true
  def handle_cast({:traffic, tick}, state) do
    second = div(tick.window_start_unix_ms + div(tick.window_ms, 2), 1000)
    bounds = if tick.latency_bounds_ms == [], do: state.bounds, else: tick.latency_bounds_ms

    bucket =
      Enum.reduce(tick.routes, Map.get(state.seconds, second, %{}), fn rt, acc ->
        Map.update(
          acc,
          {rt.route, rt.service},
          Summary.agg_of(rt),
          &Summary.merge(&1, Summary.agg_of(rt))
        )
      end)

    state = %{state | seconds: Map.put(state.seconds, second, bucket), bounds: bounds}

    samples = Enum.map(tick.samples, &sample/1)

    if samples != [] do
      requests = Enum.take(Enum.reverse(samples) ++ state.requests, @max_requests)
      :ets.insert(@table, {:requests, requests})
      Phoenix.PubSub.broadcast(Envex.PubSub, @requests_topic, {:requests, samples})
      {:noreply, %{state | requests: requests}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:stats, s}, state) do
    now = System.system_time(:millisecond)
    prev = Map.get(state.stats, s.node_id)
    state = put_in(state.stats[s.node_id], %{stats: s, at: now})

    signature = Enum.map(s.clusters, &{&1.name, &1.healthy, &1.degraded, &1.total, &1.changes})

    state =
      if Map.get(state.signatures, s.node_id) != signature do
        Envex.EnvoyAdmin.refresh(s.node_id)
        put_in(state.signatures[s.node_id], signature)
      else
        state
      end

    {:noreply, publish_nodes(state, prev == nil or prev.stats.live != s.live)}
  end

  @impl true
  def handle_info(:tick, state) do
    now_ms = System.system_time(:millisecond)
    now_s = div(now_ms, 1000)
    seconds = Map.filter(state.seconds, fn {s, _} -> s > now_s - @keep_s end)

    # Busy in the last minute (or just went quiet): publish.
    busy? = Enum.any?(seconds, fn {s, _} -> s >= now_s - 61 end)

    state =
      if busy? or state.active? do
        summary = Map.put(Summary.compute(seconds, state.bounds, now_s), :at, now_ms)
        :ets.insert(@table, {:summary, summary})
        Phoenix.PubSub.broadcast(Envex.PubSub, @traffic_topic, {:traffic, summary})
        %{state | active?: busy?}
      else
        state
      end

    {:noreply, %{state | seconds: seconds} |> expire_nodes(now_ms)}
  end

  # A node whose stats stopped is unreachable; a node gone for 10 minutes is forgotten.
  defp expire_nodes(state, now_ms) do
    stale? =
      Enum.any?(state.stats, fn {id, %{at: at}} ->
        now_ms - at > @stale_ms and reachable?(state, id)
      end)

    stats = Map.filter(state.stats, fn {_, %{at: at}} -> now_ms - at < 600_000 end)
    state = %{state | stats: stats, signatures: Map.take(state.signatures, Map.keys(stats))}
    publish_nodes(state, stale? or map_size(stats) != map_size(nodes()))
  end

  defp reachable?(_state, id), do: get_in(nodes(), [id, :reachable?]) == true

  defp publish_nodes(state, broadcast?) do
    now = System.system_time(:millisecond)

    nodes =
      Map.new(state.stats, fn {id, %{stats: s, at: at}} ->
        {id,
         %{
           live?: s.live,
           reachable?: now - at <= @stale_ms,
           uptime_s: s.uptime_s,
           memory_bytes: s.memory_allocated_bytes,
           connections: s.downstream_cx_active,
           clusters: Map.new(s.clusters, &{&1.name, Map.take(&1, [:healthy, :degraded, :total])}),
           at: at
         }}
      end)

    :ets.insert(@table, {:nodes, nodes})

    if broadcast?,
      do: Phoenix.PubSub.broadcast(Envex.PubSub, @traffic_topic, {:envoy_nodes, nodes})

    state
  end

  defp sample(s) do
    %{
      id: "#{s.at_unix_ms}-#{:erlang.unique_integer([:positive])}",
      at: s.at_unix_ms,
      node: s.node_id,
      route: s.route,
      service: s.service,
      method: s.method,
      host: s.authority,
      path: s.path,
      status: s.status,
      duration_ms: s.duration_ms,
      client: s.client,
      upstream: s.upstream,
      flags: s.flags,
      protocol: s.protocol
    }
  end
end
