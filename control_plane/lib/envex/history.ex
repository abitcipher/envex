defmodule Envex.History do
  @moduledoc """
  The console's memory: a bounded timeline of what happened (plans, pushes,
  ACKs, NACKs, Envoy connections) and the last plans, for generation diffs.

  New entries are broadcast on `"envex:timeline"` as `{:timeline, entry}`.
  """

  use GenServer

  alias Envex.Control.V1alpha1, as: IR
  alias Envex.SnapshotDiff

  @topic "envex:timeline"
  @max_entries 500
  @max_plans 30

  @type entry :: %{
          id: pos_integer(),
          at: DateTime.t(),
          kind: atom(),
          level: :info | :warning | :error,
          title: String.t(),
          detail: String.t() | nil,
          changes: [SnapshotDiff.change()]
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc "Newest first."
  @spec entries(pos_integer()) :: [entry()]
  def entries(limit \\ @max_entries), do: call({:entries, limit}, [])

  @doc "Records something done from the console (e.g. a Docker action)."
  def note(kind, level, title, detail \\ nil),
    do: GenServer.cast(__MODULE__, {:note, kind, level, title, detail})

  @doc "Recent plans, newest first: `%{generation, fingerprint, snapshot, at}`."
  def plans, do: call(:plans, [])

  defp call(msg, default) do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, msg), else: default
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    Envex.Planner.subscribe()
    Envex.Bridge.subscribe()
    {:ok, %{seq: 0, entries: [], plans: []}}
  end

  @impl true
  def handle_call({:entries, limit}, _from, state),
    do: {:reply, Enum.take(state.entries, limit), state}

  def handle_call(:plans, _from, state), do: {:reply, state.plans, state}

  @impl true
  def handle_cast({:note, kind, level, title, detail}, state),
    do: {:noreply, add(state, kind, level, title, detail: detail)}

  @impl true
  def handle_info({:plan, %{snapshot: %IR.Snapshot{} = snap} = plan}, state) do
    case state.plans do
      [%{generation: g} | _] when g >= plan.generation ->
        {:noreply, state}

      previous ->
        prev_snap = with [%{snapshot: s} | _] <- previous, do: s, else: (_ -> nil)
        changes = SnapshotDiff.diff(prev_snap, snap)

        record = %{
          generation: plan.generation,
          fingerprint: plan.fingerprint,
          snapshot: snap,
          at: plan.compiled_at || DateTime.utc_now()
        }

        state = %{state | plans: Enum.take([record | previous], @max_plans)}

        errors = Enum.count(plan.diagnostics, &(&1.level == :error))

        {:noreply,
         add(
           state,
           :plan,
           if(errors > 0, do: :warning, else: :info),
           "Generation #{plan.generation} planned",
           detail:
             SnapshotDiff.summary(changes) <>
               if(errors > 0, do: " · #{errors} diagnostic error(s)", else: ""),
           changes: changes
         )}
    end
  end

  def handle_info({:event, %IR.DataPlaneEvent{event: event}}, state) do
    {:noreply, record_event(state, event)}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp record_event(state, {:hello, h}),
    do:
      add(state, :xds, :info, "xds_server connected",
        detail:
          "instance #{String.slice(h.instance_id, 0, 8)} · applied generation #{h.applied_generation}"
      )

  defp record_event(state, {:node_connected, %{node: n}}),
    do:
      add(state, :node, :info, "#{n.id} connected",
        detail: "#{n.envoy_version} from #{n.peer_address}"
      )

  defp record_event(state, {:node_disconnected, %{node: n, reason: reason}}),
    do: add(state, :node, :warning, "#{n.id} disconnected", detail: reason)

  defp record_event(state, {:pushed, p}),
    do:
      add(state, :push, :info, "Pushed #{short(p.type_url)} to #{p.node_id}",
        detail:
          "version #{p.version} · #{p.resource_count} resource(s) · generation #{p.generation}"
      )

  defp record_event(state, {:acked, a}),
    do:
      add(state, :ack, :info, "#{a.node_id} accepted #{short(a.type_url)}",
        detail: "version #{a.version}"
      )

  defp record_event(state, {:nacked, n}),
    do:
      add(state, :nack, :error, "#{n.node_id} REJECTED #{short(n.type_url)}",
        detail: "version #{n.rejected_version}: #{n.error_message}"
      )

  defp record_event(state, _), do: state

  defp add(state, kind, level, title, opts) do
    entry = %{
      id: state.seq + 1,
      at: DateTime.utc_now(),
      kind: kind,
      level: level,
      title: title,
      detail: opts[:detail],
      changes: opts[:changes] || []
    }

    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:timeline, entry})
    %{state | seq: entry.id, entries: Enum.take([entry | state.entries], @max_entries)}
  end

  @doc false
  def short(type_url) do
    case type_url |> String.split(".") |> List.last() do
      "Cluster" -> "CDS"
      "ClusterLoadAssignment" -> "EDS"
      "Listener" -> "LDS"
      "RouteConfiguration" -> "RDS"
      other -> other
    end
  end
end
