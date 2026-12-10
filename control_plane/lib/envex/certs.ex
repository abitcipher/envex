defmodule Envex.Certs do
  @moduledoc """
  Certificates for routes labelled `edge.tls=true`: loads them from disk,
  issues and renews them with ACME (HTTP-01), and hands them to the Planner.

  * The Planner reads `compile_inputs/0` from a protected ETS table, so a
    compile never waits on this process (which may be mid-issuance).
  * Hosts that want TLS come from the Planner's plans (`tls_hosts`).
  * One issuance runs at a time, in a supervised task. Failures back off
    (5 min → 6 h), keeping well inside Let's Encrypt's rate limits.
  * Every change is broadcast on `"envex:certs"` as `{:certs, status}`.

  ACME is enabled by `ENVEX_ACME_DIRECTORY`. Without it, certificates
  already on disk are still served.
  """

  use GenServer
  require Logger

  alias Envex.Certs.{Cert, Issuer, Store}

  @table :envex_certs
  @topic "envex:certs"
  @tick_ms 60_000
  @backoff_ms [5, 15, 45, 135, 360] |> Enum.map(&(&1 * 60_000))

  # ── public API ─────────────────────────────────────────────────────────────

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc """
  What the compiler needs: usable certificates by host, the challenge
  answers currently being validated, and whether ACME is enabled.
  Never blocks; empty if the table isn't there (e.g. during a restart).
  """
  def compile_inputs do
    case :ets.whereis(@table) do
      :undefined ->
        %{certificates: %{}, challenges: [], acme: false}

      _ ->
        [{:inputs, inputs}] = :ets.lookup(@table, :inputs)
        inputs
    end
  end

  @doc """
  Serves `answer` at `http://<host>/.well-known/acme-challenge/<token>`
  (on every HTTP listener) until `delete_probe/2`: lets `Envex.Domains`
  check that a domain reaches this Envoy. `answer` must look like a key
  authorization (`<b64>.<b64>`).
  """
  def put_probe(host, token, answer),
    do: GenServer.call(__MODULE__, {:probe, host, token, answer})

  def delete_probe(host, token), do: GenServer.call(__MODULE__, {:unprobe, host, token})

  @doc "One row per known or wanted host, for the console."
  def status do
    case :ets.whereis(@table) do
      :undefined -> []
      _ -> :ets.lookup_element(@table, :status, 2)
    end
  end

  # ── pure decisions (tested directly) ───────────────────────────────────────

  @doc """
  Next host to issue for, or nil. A certificate is replaced when it is
  unusable, due for renewal, or was issued by another ACME directory (e.g.
  after switching from Let's Encrypt staging to production); the old one is
  served until the new one is ready.
  """
  def next_host(wanted, certs, failures, now_ms, directory \\ nil) do
    wanted
    |> Enum.sort()
    |> Enum.find(fn host ->
      needs?(Map.get(certs, host), host, directory) and not backing_off?(failures[host], now_ms)
    end)
  end

  defp needs?(nil, _host, _directory), do: true

  defp needs?(cert, host, directory) do
    not Cert.usable?(cert, host) or Cert.renew_due?(cert) or other_ca?(cert, directory)
  end

  defp other_ca?(_cert, nil), do: false
  defp other_ca?(cert, directory), do: cert.directory != directory

  defp backing_off?(nil, _now), do: false
  defp backing_off?(%{next_at: next}, now), do: now < next

  @doc "Delay after the n-th consecutive failure."
  def backoff_ms(attempts), do: Enum.at(@backoff_ms, attempts - 1, List.last(@backoff_ms))

  @doc "Console rows: every wanted host, plus hosts with a certificate on disk."
  def status_rows(state, now_ms \\ System.system_time(:millisecond)) do
    hosts = MapSet.union(state.wanted, MapSet.new(Map.keys(state.certs)))

    for host <- Enum.sort(hosts) do
      cert = state.certs[host]
      failure = state.failures[host]
      running = match?({_, ^host}, state.running)
      wanted = MapSet.member?(state.wanted, host)

      phase =
        cond do
          running and cert ->
            :renewing

          running ->
            :issuing

          not wanted ->
            :unused

          cert && Cert.usable?(cert, host) ->
            usable_phase(cert, state.config.directory)

          failure ->
            :failed

          state.config.directory in [nil, ""] ->
            :acme_disabled

          true ->
            :queued
        end

      %{
        host: host,
        phase: phase,
        wanted: wanted,
        cert: cert,
        failure: failure && Map.put(failure, :retry_in_ms, max(failure.next_at - now_ms, 0))
      }
    end
  end

  defp usable_phase(cert, directory) do
    cond do
      directory not in [nil, ""] and cert.directory != directory -> :other_ca
      Cert.renew_due?(cert) -> :renew_due
      true -> :valid
    end
  end

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Map.new(Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts))

    config =
      Map.merge(
        %{dir: nil, directory: nil, email: nil, cacertfile: nil, probe_url: nil},
        config
      )

    :ets.new(@table, [:named_table, :protected, read_concurrency: true])

    state = %{
      config: config,
      wanted: MapSet.new(),
      certs: %{},
      challenges: %{},
      probes: %{},
      failures: %{},
      running: nil
    }

    publish_inputs(state)
    Envex.Planner.subscribe()
    {:ok, state, {:continue, :load}}
  end

  @impl true
  def handle_call({:probe, host, token, answer}, _from, state),
    do:
      {:reply, :ok,
       state |> Map.update!(:probes, &Map.put(&1, {host, token}, answer)) |> changed()}

  def handle_call({:unprobe, host, token}, _from, state),
    do: {:reply, :ok, state |> Map.update!(:probes, &Map.delete(&1, {host, token})) |> changed()}

  @impl true
  def handle_continue(:load, state) do
    certs = if state.config.dir, do: Store.load_all(state.config.dir), else: %{}
    if certs != %{}, do: Logger.info("certs: loaded #{map_size(certs)} from disk")
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, state |> Map.put(:certs, certs) |> changed() |> schedule()}
  end

  @impl true
  def handle_info({:plan, %{tls_hosts: hosts}}, state) do
    # Hosts with a certificate from a Kubernetes Secret need no ACME.
    external = Envex.Providers.Kubernetes.certificates()
    wanted = hosts |> Enum.reject(&Map.has_key?(external, &1)) |> MapSet.new()

    if wanted == state.wanted,
      do: {:noreply, state},
      else: {:noreply, state |> Map.put(:wanted, wanted) |> changed(false) |> schedule()}
  end

  def handle_info({:plan, _}, state), do: {:noreply, state}

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, schedule(state)}
  end

  # From the issuing task: publish or withdraw a challenge answer.
  def handle_info({:challenge, {:put, host, token, key_auth}}, state) do
    challenges = Map.put(state.challenges, host, %{token: token, key_authorization: key_auth})
    {:noreply, state |> Map.put(:challenges, challenges) |> changed()}
  end

  def handle_info({:challenge, {:delete, host}}, state) do
    {:noreply, state |> Map.update!(:challenges, &Map.delete(&1, host)) |> changed()}
  end

  def handle_info({ref, result}, %{running: {ref, host}} = state) do
    Process.demonitor(ref, [:flush])

    {:noreply,
     state |> Map.put(:running, nil) |> finished(host, result) |> changed() |> schedule()}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{running: {ref, host}} = state) do
    result = {:error, "issuer crashed: #{Exception.format_exit(reason)}"}

    {:noreply,
     state
     |> Map.put(:running, nil)
     |> Map.update!(:challenges, &Map.delete(&1, host))
     |> finished(host, result)
     |> changed()
     |> schedule()}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp finished(state, host, {:ok, %Cert{} = cert}) do
    %{state | certs: Map.put(state.certs, host, cert), failures: Map.delete(state.failures, host)}
  end

  defp finished(state, host, {:error, reason}) do
    attempts = (get_in(state.failures, [host, :attempts]) || 0) + 1
    next_at = System.system_time(:millisecond) + backoff_ms(attempts)

    Logger.warning(
      "certs: #{host} failed (attempt #{attempts}), retry in #{div(backoff_ms(attempts), 60_000)} min: #{reason}"
    )

    failure = %{attempts: attempts, reason: reason, next_at: next_at, at: DateTime.utc_now()}
    %{state | failures: Map.put(state.failures, host, failure)}
  end

  defp schedule(%{running: nil, config: %{directory: dir}} = state) when dir not in [nil, ""] do
    now = System.system_time(:millisecond)

    case next_host(state.wanted, state.certs, state.failures, now, state.config.directory) do
      nil ->
        state

      host ->
        me = self()
        config = state.config

        task =
          Task.Supervisor.async_nolink(Envex.TaskSupervisor, fn ->
            Issuer.issue(host, config, &send(me, {:challenge, &1}))
          end)

        changed(%{state | running: {task.ref, host}}, false)
    end
  end

  defp schedule(state), do: state

  # Publishes inputs + status; recompiles when routing inputs changed.
  defp changed(state, recompile? \\ true) do
    publish_inputs(state)
    if recompile?, do: Envex.Planner.recompile()

    Phoenix.PubSub.broadcast(
      Envex.PubSub,
      @topic,
      {:certs, :ets.lookup_element(@table, :status, 2)}
    )

    state
  end

  defp publish_inputs(state) do
    inputs = %{
      certificates: state.certs,
      challenges:
        for({host, c} <- Enum.sort(state.challenges), do: Map.put(c, :host, host)) ++
          for(
            {{host, token}, answer} <- Enum.sort(Map.get(state, :probes, %{})),
            do: %{host: host, token: token, key_authorization: answer}
          ),
      acme: state.config.directory not in [nil, ""]
    }

    :ets.insert(@table, [{:inputs, inputs}, {:status, status_rows(state)}])
  end
end
