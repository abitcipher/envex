defmodule Envex.WasmQuarantine do
  @moduledoc """
  Wasm middleware Envoy couldn't load.

  A plugin that fails to start (its module, or a configuration it rejects)
  makes Envoy refuse the whole route configuration update, which would
  freeze routing for every site. When a refusal names a plugin ("Unable to
  create Wasm plugin <name>"), that middleware's exact definition (module
  and config) is quarantined: routes using it are held back, the next
  update goes through, and every other route keeps working. Changing the
  middleware (another config or module) lifts it.
  """

  use GenServer
  require Logger

  alias Envex.Control.V1alpha1, as: IR

  @table :envex_wasm_quarantine
  @pattern ~r/Unable to create Wasm plugin ([a-z0-9][a-z0-9-]*)/

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Quarantined definitions: name => fingerprint of module and config."
  def failed do
    if :ets.whereis(@table) == :undefined, do: %{}, else: Map.new(:ets.tab2list(@table))
  end

  @doc "The fingerprint the compiler compares (module and config)."
  def fingerprint(%{module: m, config: c}), do: :erlang.phash2({m, c})

  @doc false
  def plugin_in(message) do
    case Regex.run(@pattern, message || "") do
      [_, name] -> name
      _ -> nil
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    Envex.Bridge.subscribe()
    {:ok, %{}}
  end

  @impl true
  def handle_info({:event, %IR.DataPlaneEvent{event: {:nacked, n}}}, state) do
    with name when is_binary(name) <- plugin_in(n.error_message),
         call when call != nil <- current_call(name) do
      print = fingerprint(call)

      if :ets.lookup(@table, name) != [{name, print}] do
        :ets.insert(@table, {name, print})
        Logger.warning("wasm: Envoy couldn't load plugin #{name}; routes using it are held back")

        Envex.History.note(
          :nack,
          :error,
          "Wasm middleware #{name} quarantined",
          n.error_message
        )

        Envex.Planner.recompile()
      end
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # The definition Envoy just refused: from the plan it was sent.
  defp current_call(name) do
    case Envex.Planner.current() do
      %{snapshot: %IR.Snapshot{routes: routes}} ->
        Enum.find_value(routes, fn r -> Enum.find(r.wasm, &(&1.name == name)) end)

      _ ->
        nil
    end
  end
end
