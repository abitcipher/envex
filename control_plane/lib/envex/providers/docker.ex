defmodule Envex.Providers.Docker do
  @moduledoc """
  Docker provider: keeps `Envex.Store` in line with the running containers.

  Every running container is listed, labelled or not: the Connector offers
  them all. Only those with `edge.enable` route by their labels (the
  compiler skips the rest).

  1. Open the event stream first, then list, so nothing between the two is
     missed. Events queue in the mailbox while the list runs.
  2. Apply events incrementally (start, die, health, network connect, ...).
  3. Re-list every `resync_ms`, and on every reconnect, to heal anything
     missed. Re-listing is cheap and idempotent.
  """

  use GenServer
  require Logger

  alias Envex.Providers.Docker.{Client, Events, Mapper}
  alias Envex.{Store, Workload}

  @backoff_min 1_000
  @backoff_max 30_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)

    state = %{
      req: Client.new(config[:host] || "unix:///var/run/docker.sock"),
      resync_ms: config[:resync_ms] || 30_000,
      events: nil,
      buffer: "",
      backoff: @backoff_min,
      resync_timer: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    with {:ok, resp} <- Client.stream_events(state.req),
         state = %{state | events: resp, buffer: ""},
         :ok <- full_sync(state) do
      Store.mark_synced(:docker)
      Logger.info("docker provider synced (#{length(Store.list())} workloads)")
      {:noreply, schedule_resync(%{state | backoff: @backoff_min})}
    else
      {:error, reason} -> {:noreply, reconnect_later(state, reason)}
    end
  end

  @impl true
  def handle_info(:resync, state) do
    case full_sync(state) do
      :ok -> {:noreply, schedule_resync(state)}
      {:error, reason} -> {:noreply, reconnect_later(state, reason)}
    end
  end

  def handle_info(:reconnect, state), do: {:noreply, state, {:continue, :connect}}

  def handle_info(message, %{events: %Req.Response{} = resp} = state) do
    case Req.parse_message(resp, message) do
      {:ok, parts} -> handle_parts(parts, state)
      {:error, reason} -> {:noreply, reconnect_later(state, {:event_stream, reason})}
      :unknown -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── internals ──────────────────────────────────────────────────────────────

  defp handle_parts(parts, state) do
    Enum.reduce_while(parts, {:noreply, state}, fn
      {:data, chunk}, {:noreply, s} ->
        {events, rest} = Events.split(s.buffer <> chunk)
        Enum.each(events, &handle_event(&1, s))
        {:cont, {:noreply, %{s | buffer: rest}}}

      :done, {:noreply, s} ->
        {:halt, {:noreply, reconnect_later(%{s | events: nil}, :event_stream_closed)}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp handle_event(event, state) do
    case Events.classify(event) do
      {:refresh, id} ->
        refresh(state, id)

      {:drain, id} ->
        Store.update(:docker, id, fn %Workload{} = w -> %{w | state: :draining} end, :urgent)

      {:remove, id} ->
        Store.delete(:docker, id)

      :ignore ->
        :ok
    end
  end

  defp refresh(state, id) do
    case Client.inspect_container(state.req, id) do
      {:ok, info} ->
        if Mapper.running?(info),
          do: Store.put(Mapper.from_inspect(info)),
          else: Store.delete(:docker, info["Id"])

      {:error, :not_found} ->
        Store.delete(:docker, id)

      {:error, reason} ->
        Logger.warning("docker inspect #{String.slice(id, 0, 12)} failed: #{inspect(reason)}")
    end
  end

  defp full_sync(state) do
    with {:ok, ids} <- Client.list_ids(state.req) do
      workloads =
        ids
        |> Task.async_stream(&Client.inspect_container(state.req, &1),
          max_concurrency: 8,
          timeout: 15_000,
          on_timeout: :kill_task
        )
        |> Enum.flat_map(fn
          {:ok, {:ok, info}} ->
            if Mapper.running?(info), do: [Mapper.from_inspect(info)], else: []

          {:ok, {:error, _}} ->
            []

          {:exit, reason} ->
            Logger.warning("docker inspect timed out: #{inspect(reason)}")
            []
        end)

      Store.replace_all(:docker, workloads)
    end
  end

  defp schedule_resync(state) do
    if state.resync_timer, do: Process.cancel_timer(state.resync_timer)
    %{state | resync_timer: Process.send_after(self(), :resync, state.resync_ms)}
  end

  defp reconnect_later(state, reason) do
    Logger.warning("docker provider: #{inspect(reason)}; reconnecting in #{state.backoff}ms")
    if match?(%Req.Response{}, state.events), do: Req.cancel_async_response(state.events)
    if state.resync_timer, do: Process.cancel_timer(state.resync_timer)
    Process.send_after(self(), :reconnect, state.backoff)

    %{
      state
      | events: nil,
        buffer: "",
        resync_timer: nil,
        backoff: min(state.backoff * 2, @backoff_max)
    }
  end
end
