defmodule Envex.Planner do
  @moduledoc """
  Turns workload changes into snapshots.

  Changes are debounced (one compile per burst, e.g. `docker compose up`),
  except urgent ones (a container draining or gone), which compile at once:
  every millisecond of delay sends requests to a stopping container.
  Nothing is pushed until every provider has finished its first full
  listing: pushing a partial view would remove routes. A new generation is
  pushed only when the snapshot's content fingerprint changes.

  The latest plan is broadcast on `"envex:planner"` as `{:plan, plan}`.
  """

  use GenServer
  require Logger

  alias Envex.{Compiler, Store}

  @topic "envex:planner"

  @type plan :: %{
          generation: non_neg_integer(),
          fingerprint: String.t() | nil,
          snapshot: Envex.Control.V1alpha1.Snapshot.t() | nil,
          diagnostics: [Envex.Diagnostic.t()],
          compiled_at: DateTime.t() | nil,
          waiting_for: [atom()],
          tls_hosts: [String.t()],
          policies: %{String.t() => map()},
          held: [map()]
        }

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @spec current(GenServer.server()) :: plan()
  def current(server \\ __MODULE__), do: GenServer.call(server, :current)

  @doc "Compile now (skips the debounce), e.g. after a config change."
  def recompile(server \\ __MODULE__), do: GenServer.cast(server, :recompile)

  @doc """
  What would change in Envoy if `provider`'s workloads were `workloads`:
  compiles with the live settings, applies nothing. `{changes, diagnostics,
  lost}`: `lost` are the addresses that serve now and would stop
  (`Envex.SnapshotDiff.lost/2`).
  """
  def preview(provider, workloads, overrides \\ [], server \\ __MODULE__),
    do: GenServer.call(server, {:preview, provider, workloads, overrides}, 15_000)

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Application.get_env(:envex, :core, [])

    state = %{
      debounce_ms: Keyword.get(opts, :debounce_ms, config[:debounce_ms] || 150),
      providers: Keyword.get(opts, :providers, config[:providers] || []),
      compile_opts: Keyword.take(config, [:label_prefix, :edge_network, :entrypoints]),
      apply_fun: Keyword.get(opts, :apply_fun, &Envex.Bridge.apply/1),
      timer: nil,
      plan: %{
        generation: 0,
        fingerprint: nil,
        snapshot: nil,
        diagnostics: [],
        compiled_at: nil,
        waiting_for: [],
        tls_hosts: [],
        policies: %{},
        held: []
      }
    }

    Store.subscribe()
    {:ok, state, {:continue, :compile}}
  end

  @impl true
  def handle_continue(:compile, state), do: {:noreply, compile(state)}

  @impl true
  def handle_call(:current, _from, state), do: {:reply, state.plan, state}

  def handle_call({:preview, provider, ws, overrides}, _from, state) do
    others = Enum.reject(Store.list(), &(&1.provider == provider))
    {workloads, target_diags} = Envex.Targets.expand(others ++ ws)
    opts = Keyword.merge(compile_opts(state), overrides)
    %{snapshot: snapshot, diagnostics: ds} = Compiler.compile(workloads, opts)
    current = state.plan.snapshot
    changes = Envex.SnapshotDiff.diff(current, %{snapshot | generation: 0})
    lost = Envex.SnapshotDiff.lost(current, snapshot)
    {:reply, {changes, target_diags ++ ds, lost}, state}
  end

  @impl true
  def handle_cast(:recompile, state), do: {:noreply, compile(cancel_timer(state))}

  @impl true
  def handle_info({:workloads_changed, _provider, :urgent}, state),
    do: {:noreply, compile(cancel_timer(state))}

  def handle_info({:workloads_changed, _provider, _}, %{timer: nil} = state) do
    {:noreply, %{state | timer: Process.send_after(self(), :compile, state.debounce_ms)}}
  end

  def handle_info({:workloads_changed, _provider, _}, state), do: {:noreply, state}

  def handle_info(:compile, state), do: {:noreply, compile(%{state | timer: nil})}

  defp compile(state) do
    case Enum.reject(state.providers, &Store.synced?([&1])) do
      [] ->
        opts = compile_opts(state)

        {workloads, target_diags} = Envex.Targets.expand(Store.list())

        %{
          snapshot: snapshot,
          diagnostics: diagnostics,
          tls_hosts: tls_hosts,
          policies: policies,
          held: held
        } = Compiler.compile(workloads, opts)

        snapshot =
          %{
            Envex.Remote.with_certificate_contents(snapshot)
            | local_server: Envex.Servers.local(),
              tunnel: Envex.Tunnel.ir()
          }

        diagnostics = Store.diagnostics() ++ target_diags ++ diagnostics

        fingerprint = Compiler.fingerprint(snapshot)
        plan = state.plan

        plan =
          if fingerprint == plan.fingerprint do
            %{
              plan
              | diagnostics: diagnostics,
                waiting_for: [],
                tls_hosts: tls_hosts,
                policies: policies,
                held: held
            }
          else
            generation = plan.generation + 1
            snapshot = %{snapshot | generation: generation}

            Logger.info(
              "plan generation=#{generation} fingerprint=#{fingerprint} services=#{length(snapshot.services)} " <>
                "routes=#{length(snapshot.routes)} diagnostics=#{length(diagnostics)}"
            )

            state.apply_fun.(snapshot)

            %{
              plan
              | generation: generation,
                fingerprint: fingerprint,
                snapshot: snapshot,
                diagnostics: diagnostics,
                compiled_at: DateTime.utc_now(),
                waiting_for: [],
                tls_hosts: tls_hosts,
                policies: policies,
                held: held
            }
          end

        publish(%{state | plan: plan})

      waiting ->
        publish(%{state | plan: %{state.plan | waiting_for: waiting}})
    end
  end

  defp compile_opts(state) do
    certs = Envex.Certs.compile_inputs()

    state.compile_opts ++
      [
        # Certificates from Ingress TLS Secrets win over ACME ones.
        certificates: Map.merge(certs.certificates, Envex.Providers.Kubernetes.certificates()),
        challenges: certs.challenges,
        acme: certs.acme,
        tcp_public: Envex.TcpPorts.configured(),
        udp_public: Envex.UdpPorts.configured(),
        wasm_modules: Envex.WasmModules.list(),
        wasm_remote: Envex.Providers.Remote.wasm_modules(),
        local_server: Envex.Servers.local(),
        wasm_failed: Envex.WasmQuarantine.failed(),
        remote: Envex.Remote.access(),
        disabled: Envex.Connector.disabled(),
        adopted: Envex.Connector.adopted()
      ]
  end

  defp publish(state) do
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:plan, state.plan})
    state
  end

  defp cancel_timer(%{timer: nil} = s), do: s

  defp cancel_timer(%{timer: t} = s) do
    Process.cancel_timer(t)
    %{s | timer: nil}
  end
end
