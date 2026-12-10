defmodule Envex.Bridge do
  @moduledoc """
  Connection to xds_server's control API (`envex.control.v1alpha1`).

  * Keeps the desired snapshot and applies it to xds_server.
  * Follows `WatchDataPlane`. Its first message (`ServerHello`) names the
    xds_server instance, and if that instance hasn't applied our desired
    snapshot (e.g. it restarted), we apply it again.
  * Tracks Envoy nodes and a short event log for the UI, broadcast on
    `"envex:dataplane"`.
  * Hands traffic and stats that Envoy pushes to `Envex.Telemetry`.

  Every failure leads to a reconnect with backoff. Envoy keeps its last
  config meanwhile.
  """

  use GenServer
  require Logger

  alias Envex.Control.V1alpha1, as: IR
  alias IR.ControlPlane.Stub

  @topic "envex:dataplane"
  @max_events 200
  @backoff_min 500
  @backoff_max 15_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc "Sets the desired snapshot; it's applied now or on the next connection."
  @spec apply(IR.Snapshot.t()) :: :ok
  def apply(%IR.Snapshot{} = snapshot), do: GenServer.cast(__MODULE__, {:apply, snapshot})

  @doc "Connection, apply and node state for the UI."
  def status, do: GenServer.call(__MODULE__, :status)

  @doc "Envoy resources (JSON) rendered by xds_server for the current snapshot."
  def render_resources, do: GenServer.call(__MODULE__, :render, 15_000)

  @doc "The last container report of each remote server's agent."
  def agent_reports, do: GenServer.call(__MODULE__, :agent_reports, 15_000)

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Application.get_env(:envex, __MODULE__, [])

    state = %{
      target: Keyword.get(opts, :target, config[:target] || "127.0.0.1:18001"),
      channel: nil,
      watch: nil,
      backoff: @backoff_min,
      server: nil,
      desired: nil,
      applied: nil,
      last_error: nil,
      nodes: %{},
      events: []
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GRPC.Stub.connect(state.target, adapter: GRPC.Client.Adapters.Mint) do
      {:ok, channel} ->
        parent = self()

        task =
          Task.Supervisor.async_nolink(Envex.TaskSupervisor, fn -> watch(channel, parent) end)

        {:noreply, %{state | channel: channel, watch: task.ref}}

      {:error, reason} ->
        {:noreply, retry(state, "connect #{state.target}: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_cast({:apply, snapshot}, state), do: {:noreply, push(%{state | desired: snapshot})}

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       target: state.target,
       connected: state.server != nil,
       server: state.server,
       desired_generation: state.desired && state.desired.generation,
       applied: state.applied,
       last_error: state.last_error,
       nodes: state.nodes |> Map.values() |> Enum.sort_by(&{&1.node.id, &1.node.stream_id}),
       events: state.events
     }, state}
  end

  def handle_call(:agent_reports, _from, %{channel: nil} = state),
    do: {:reply, {:error, :disconnected}, state}

  def handle_call(:agent_reports, _from, state) do
    reply =
      case Stub.list_agent_reports(state.channel, %IR.ListAgentReportsRequest{}) do
        {:ok, %IR.ListAgentReportsResponse{reports: r}} -> {:ok, r}
        other -> other
      end

    {:reply, reply, state}
  end

  def handle_call(:render, _from, %{channel: nil} = state),
    do: {:reply, {:error, :disconnected}, state}

  def handle_call(:render, _from, state) do
    {:reply, Stub.render_resources(state.channel, %IR.RenderResourcesRequest{}), state}
  end

  @impl true
  def handle_info({:dataplane, %IR.DataPlaneEvent{event: {:hello, hello}}}, state) do
    Logger.info(
      "xds_server #{hello.instance_id} connected (applied generation #{hello.applied_generation})"
    )

    state = %{
      state
      | server: %{instance_id: hello.instance_id, version: hello.server_version},
        backoff: @backoff_min,
        last_error: nil
    }

    {:noreply, state |> refresh_nodes() |> push() |> broadcast(:status) |> broadcast(:xds_hello)}
  end

  # A remote server's containers changed (Envex.Providers.Remote).
  def handle_info({:dataplane, %IR.DataPlaneEvent{event: {:agent_report, r}}}, state) do
    {:noreply, broadcast(state, {:agent_report, r})}
  end

  # Telemetry Envoy pushes (every second / every flush): not part of the
  # event log, and not a reason to rebuild the console state.
  def handle_info({:dataplane, %IR.DataPlaneEvent{event: {:traffic, tick}}}, state) do
    Envex.Telemetry.traffic(tick)
    {:noreply, state}
  end

  def handle_info({:dataplane, %IR.DataPlaneEvent{event: {:envoy_stats, stats}}}, state) do
    Envex.Telemetry.stats(stats)
    {:noreply, state}
  end

  def handle_info({:dataplane, %IR.DataPlaneEvent{} = event}, state) do
    state = state |> track(event) |> record(event)
    broadcast(state, {:event, event})
    {:noreply, state}
  end

  def handle_info(:reconnect, state), do: {:noreply, state, {:continue, :connect}}

  # The watch task returned or crashed: the stream is gone.
  def handle_info({ref, result}, %{watch: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, disconnected(state, "watch stream ended: #{inspect(result)}")}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{watch: ref} = state) do
    {:noreply, disconnected(state, "watch stream failed: #{inspect(reason)}")}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── internals ──────────────────────────────────────────────────────────────

  # Runs in a task: forwards every event to the Bridge until the stream ends.
  defp watch(channel, parent) do
    case Stub.watch_data_plane(channel, %IR.WatchDataPlaneRequest{}) do
      {:ok, stream} ->
        Enum.reduce_while(stream, :ended, fn
          {:ok, event}, acc ->
            send(parent, {:dataplane, event})
            {:cont, acc}

          {:error, error}, _acc ->
            {:halt, {:error, error}}

          _other, acc ->
            {:cont, acc}
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp push(%{desired: nil} = state), do: state
  defp push(%{server: nil} = state), do: state

  defp push(
         %{
           desired: snap,
           applied: %{instance_id: id, generation: gen},
           server: %{instance_id: id}
         } = state
       )
       when snap.generation == gen,
       do: state

  defp push(%{desired: snap, server: server} = state) do
    case Stub.apply_snapshot(state.channel, snap, timeout: 10_000) do
      {:ok, %IR.ApplySnapshotResponse{accepted: true, changed_types: changed}} ->
        Logger.info(
          "applied generation #{snap.generation} to #{server.instance_id} (changed: #{Enum.map_join(changed, ",", &short_type/1)})"
        )

        applied = %{
          instance_id: server.instance_id,
          generation: snap.generation,
          changed: Enum.map(changed, &short_type/1),
          at: DateTime.utc_now()
        }

        broadcast(%{state | applied: applied, last_error: nil}, :status)

      {:ok, %IR.ApplySnapshotResponse{accepted: false, errors: errors}} ->
        # The compiler produced IR that xds_server rejects: a bug, not a
        # transient failure. Keep serving the previous snapshot; don't retry.
        message = Enum.map_join(errors, "; ", &"#{&1.path}: #{&1.message}")
        Logger.error("xds_server rejected generation #{snap.generation}: #{message}")

        broadcast(
          %{state | last_error: "rejected generation #{snap.generation}: #{message}"},
          :status
        )

      {:error, error} ->
        disconnected(state, "apply failed: #{inspect(error)}")
    end
  end

  defp refresh_nodes(state) do
    case Stub.list_nodes(state.channel, %IR.ListNodesRequest{}) do
      {:ok, %IR.ListNodesResponse{nodes: nodes}} ->
        %{state | nodes: Map.new(nodes, &{&1.node.stream_id, normalize(&1)})}

      {:error, _} ->
        state
    end
  end

  defp normalize(%IR.NodeStatus{} = s) do
    %{
      node: s.node,
      connected_at: s.connected_at_unix_ms,
      types: Map.new(s.types, &{short_type(&1.type_url), &1})
    }
  end

  defp track(state, %IR.DataPlaneEvent{event: event, at_unix_ms: at}) do
    case event do
      {:node_connected, %{node: node}} ->
        put_in(state.nodes[node.stream_id], %{node: node, connected_at: at, types: %{}})

      {:node_disconnected, %{node: node}} ->
        %{state | nodes: Map.delete(state.nodes, node.stream_id)}

      {kind, %{type_url: type_url, node_id: node_id} = e}
      when kind in [:pushed, :acked, :nacked] ->
        update_type(state, node_id, short_type(type_url), type_url, fn t ->
          apply_event(kind, e, t)
        end)

      _ ->
        state
    end
  end

  defp apply_event(:pushed, e, t), do: %{t | pending_version: e.version}

  defp apply_event(:acked, e, t),
    do: %{t | acked_version: e.version, pending_version: "", nacked_version: ""}

  defp apply_event(:nacked, e, t),
    do: %{
      t
      | pending_version: "",
        nacked_version: e.rejected_version,
        last_error: e.error_message
    }

  defp update_type(state, node_id, short, type_url, fun) do
    nodes =
      Map.new(state.nodes, fn
        {sid, %{node: %{id: ^node_id}} = n} ->
          t = Map.get(n.types, short, %IR.NodeTypeState{type_url: type_url})
          {sid, %{n | types: Map.put(n.types, short, fun.(t))}}

        other ->
          other
      end)

    %{state | nodes: nodes}
  end

  defp record(state, event), do: %{state | events: Enum.take([event | state.events], @max_events)}

  defp disconnected(state, reason) do
    if state.channel, do: GRPC.Stub.disconnect(state.channel)
    if state.watch, do: Process.demonitor(state.watch, [:flush])

    retry(
      %{state | channel: nil, watch: nil, server: nil, nodes: %{}} |> broadcast(:status),
      reason
    )
  end

  defp retry(state, reason) do
    if state.last_error != reason,
      do: Logger.warning("bridge: #{reason}; retrying in #{state.backoff}ms")

    Process.send_after(self(), :reconnect, state.backoff)
    %{state | backoff: min(state.backoff * 2, @backoff_max), last_error: reason}
  end

  defp broadcast(state, message) do
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, message)
    state
  end

  defp short_type(type_url) do
    case type_url |> String.split(".") |> List.last() do
      "Cluster" -> "CDS"
      "ClusterLoadAssignment" -> "EDS"
      "Listener" -> "LDS"
      "RouteConfiguration" -> "RDS"
      other -> other
    end
  end
end
