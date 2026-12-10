defmodule Envex.Auth.Throttle do
  @moduledoc """
  Slows password guessing: at most #{5} failed sign-ins per client per
  window, and #{50} overall (against guessing spread over many addresses).
  A successful sign-in clears the client's count.
  """

  use GenServer

  @table :envex_auth_throttle
  @window_ms 10 * 60_000
  @per_client 5
  @global 50

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "`:ok`, or `{:error, seconds_to_wait}`."
  def check(client, now \\ now()) do
    with :ok <- check_key({:client, client}, @per_client, now) do
      check_key(:global, @global, now)
    end
  end

  def failure(client), do: GenServer.call(__MODULE__, {:failure, client, now()})
  def success(client), do: GenServer.call(__MODULE__, {:success, client})

  defp check_key(key, limit, now) do
    case :ets.lookup(@table, key) do
      [{^key, count, started}] when count >= limit and now - started < @window_ms ->
        {:error, div(started + @window_ms - now, 1000) + 1}

      _ ->
        :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:failure, client, now}, _from, state) do
    bump({:client, client}, now)
    bump(:global, now)
    {:reply, :ok, state}
  end

  def handle_call({:success, client}, _from, state) do
    :ets.delete(@table, {:client, client})
    {:reply, :ok, state}
  end

  defp bump(key, now) do
    case :ets.lookup(@table, key) do
      [{^key, count, started}] when now - started < @window_ms ->
        :ets.insert(@table, {key, count + 1, started})

      _ ->
        :ets.insert(@table, {key, 1, now})
    end
  end
end
