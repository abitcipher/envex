defmodule Envex.Store do
  @moduledoc """
  Owns the canonical set of workloads reported by providers.

  Writes are serialized through this process. Reads go straight to the
  `:protected` ETS table. Every effective change is broadcast on
  `"envex:workloads"` as `{:workloads_changed, provider, urgency}`.
  `:urgent` (drain, remove) means traffic may be going to a container
  that is stopping, so subscribers should act without batching.
  """

  use GenServer

  alias Envex.Workload

  @table :envex_workloads
  @synced :envex_providers_synced
  @diags :envex_provider_diagnostics
  @topic "envex:workloads"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @spec put(Workload.t()) :: :ok
  def put(%Workload{} = w), do: GenServer.call(__MODULE__, {:put, w})

  @doc "Removes a workload. Urgent: it may still be receiving traffic."
  @spec delete(atom(), String.t()) :: :ok
  def delete(provider, id), do: GenServer.call(__MODULE__, {:delete, provider, id})

  @doc "Applies `fun` to a stored workload; no-op if it isn't stored."
  def update(provider, id, fun, urgency \\ :normal),
    do: GenServer.call(__MODULE__, {:update, provider, id, fun, urgency})

  @doc "Replaces everything a provider reported (full resync)."
  @spec replace_all(atom(), [Workload.t()]) :: :ok
  def replace_all(provider, workloads),
    do: GenServer.call(__MODULE__, {:replace_all, provider, workloads})

  @doc "Marks a provider as having completed its first full listing."
  def mark_synced(provider), do: GenServer.call(__MODULE__, {:mark_synced, provider})

  @doc "Drops everything a provider reported, including its synced flag."
  def forget(provider), do: GenServer.call(__MODULE__, {:forget, provider})

  @doc """
  Replaces a provider's own diagnostics: problems that belong to no workload,
  such as a route file that doesn't parse. They are shown with the compiler's.
  """
  @spec put_diagnostics(atom(), [Envex.Diagnostic.t()]) :: :ok
  def put_diagnostics(provider, diagnostics),
    do: GenServer.call(__MODULE__, {:put_diagnostics, provider, diagnostics})

  @spec diagnostics() :: [Envex.Diagnostic.t()]
  def diagnostics,
    do: :ets.tab2list(@diags) |> Enum.sort() |> Enum.flat_map(&elem(&1, 1))

  def synced?(providers), do: Enum.all?(providers, &(:ets.lookup(@synced, &1) != []))

  @spec list() :: [Workload.t()]
  def list, do: :ets.select(@table, [{{:_, :"$1"}, [], [:"$1"]}])

  @spec get(atom(), String.t()) :: Workload.t() | nil
  def get(provider, id) do
    case :ets.lookup(@table, {provider, id}) do
      [{_, w}] -> w
      [] -> nil
    end
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    :ets.new(@synced, [:named_table, :set, :protected, read_concurrency: true])
    :ets.new(@diags, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{}}
  end

  @impl true
  def handle_call({:put, w}, _from, state) do
    key = {w.provider, w.id}
    changed? = :ets.lookup(@table, key) != [{key, w}]
    if changed?, do: :ets.insert(@table, {key, w})
    {:reply, notify(changed?, w.provider), state}
  end

  def handle_call({:delete, provider, id}, _from, state) do
    changed? = :ets.member(@table, {provider, id})
    :ets.delete(@table, {provider, id})
    {:reply, notify(changed?, provider, :urgent), state}
  end

  def handle_call({:update, provider, id, fun, urgency}, _from, state) do
    changed? =
      case :ets.lookup(@table, {provider, id}) do
        [{key, w}] ->
          new = fun.(w)
          new != w and :ets.insert(@table, {key, new})

        [] ->
          false
      end

    {:reply, notify(changed?, provider, urgency), state}
  end

  def handle_call({:replace_all, provider, workloads}, _from, state) do
    new = Map.new(workloads, &{{provider, &1.id}, &1})
    old = Map.new(:ets.match_object(@table, {{provider, :_}, :_}))

    changed? = new != old

    if changed? do
      for {key, _} <- old, not Map.has_key?(new, key), do: :ets.delete(@table, key)
      :ets.insert(@table, Map.to_list(new))
    end

    {:reply, notify(changed?, provider), state}
  end

  def handle_call({:put_diagnostics, provider, ds}, _from, state) do
    changed? = :ets.lookup(@diags, provider) != [{provider, ds}]

    if changed? do
      if ds == [], do: :ets.delete(@diags, provider), else: :ets.insert(@diags, {provider, ds})
    end

    {:reply, notify(changed?, provider), state}
  end

  def handle_call({:forget, provider}, _from, state) do
    :ets.delete(@diags, provider)
    changed? = :ets.match_object(@table, {{provider, :_}, :_}) != []
    :ets.match_delete(@table, {{provider, :_}, :_})
    :ets.delete(@synced, provider)
    {:reply, notify(changed?, provider, :urgent), state}
  end

  def handle_call({:mark_synced, provider}, _from, state) do
    first? = :ets.insert_new(@synced, {provider, true})
    {:reply, notify(first?, provider), state}
  end

  defp notify(changed?, provider, urgency \\ :normal)
  defp notify(false, _provider, _urgency), do: :ok

  defp notify(true, provider, urgency) do
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:workloads_changed, provider, urgency})
  end
end
