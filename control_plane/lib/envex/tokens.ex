defmodule Envex.Tokens do
  @moduledoc """
  Read-only API tokens for scripts and monitoring (`Authorization: Bearer …`).

  * Format: `envex_<id>_<secret>`. The secret is 256 random bits and is shown
    once, at creation. Only its SHA-256 is stored (a slow hash adds nothing
    for a random 256-bit secret).
  * Stored in `<data dir>/tokens.json` (0600), on a volume Envoy can't read.
  * Verification reads a protected ETS table: no call into this process.
  * "Last used" is kept in memory and saved at most once a minute, and on
    shutdown.
  * Changes are broadcast on `"envex:tokens"` as `{:tokens, list}`.
  """

  use GenServer
  require Logger

  @table :envex_tokens
  @topic "envex:tokens"
  @flush_ms 60_000
  @max_tokens 50

  @type meta :: %{
          id: String.t(),
          name: String.t(),
          created_at: DateTime.t(),
          last_used_at: DateTime.t() | nil
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)

  @doc "Tokens, newest first (metadata only)."
  @spec list() :: [meta()]
  def list do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, {_hash, meta}} -> meta end)
      |> Enum.sort_by(&DateTime.to_unix(&1.created_at, :microsecond), :desc)
    end
  end

  @doc "Creates a token. Returns `{:ok, token_string, meta}` (the string is shown once)."
  def create(name), do: GenServer.call(__MODULE__, {:create, name})

  def revoke(id), do: GenServer.call(__MODULE__, {:revoke, id})

  @doc "Checks a presented token in constant time. `{:ok, meta}` or `:error`."
  def verify("envex_" <> rest) do
    with [id, secret] <- String.split(rest, "_", parts: 2),
         true <- :ets.whereis(@table) != :undefined,
         [{^id, {hash, meta}}] <- :ets.lookup(@table, id),
         true <- Plug.Crypto.secure_compare(hash_secret(secret), hash) do
      GenServer.cast(__MODULE__, {:used, id})
      {:ok, meta}
    else
      _ -> :error
    end
  end

  def verify(_), do: :error

  @doc "Valid token name: 1–60 printable characters."
  def valid_name?(name) when is_binary(name) do
    trimmed = String.trim(name)
    trimmed != "" and String.length(trimmed) <= 60 and String.printable?(trimmed)
  end

  def valid_name?(_), do: false

  defp hash_secret(secret), do: :crypto.hash(:sha256, secret)

  defp random(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  # ── server ─────────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)
    # So "last used" pending the next flush is saved on shutdown too.
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, %{file: config[:file], dirty: false}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    for {id, entry} <- load(state.file), do: :ets.insert(@table, {id, entry})
    {:noreply, state}
  end

  @impl true
  def handle_call({:create, name}, _from, state) do
    cond do
      not valid_name?(name) ->
        {:reply, {:error, "Give the token a name (up to 60 characters)."}, state}

      :ets.info(@table, :size) >= @max_tokens ->
        {:reply, {:error, "Too many tokens (#{@max_tokens}). Revoke unused ones first."}, state}

      true ->
        # ids are [A-Za-z0-9-]: "_" separates id and secret in the token.
        id = random(6) |> String.replace("_", "-")
        secret = random(32)

        meta = %{
          id: id,
          name: String.trim(name),
          created_at: DateTime.utc_now() |> DateTime.truncate(:second),
          last_used_at: nil
        }

        :ets.insert(@table, {id, {hash_secret(secret), meta}})
        Logger.info("api token created: #{id} (#{meta.name})")
        {:reply, {:ok, "envex_#{id}_#{secret}", meta}, save(state)}
    end
  end

  def handle_call({:revoke, id}, _from, state) do
    case :ets.lookup(@table, id) do
      [{^id, {_, meta}}] ->
        :ets.delete(@table, id)
        Logger.info("api token revoked: #{id} (#{meta.name})")
        {:reply, :ok, save(state)}

      [] ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_cast({:used, id}, state) do
    case :ets.lookup(@table, id) do
      [{^id, {hash, meta}}] ->
        :ets.insert(
          @table,
          {id, {hash, %{meta | last_used_at: DateTime.utc_now() |> DateTime.truncate(:second)}}}
        )

        if not state.dirty, do: Process.send_after(self(), :flush, @flush_ms)
        {:noreply, %{state | dirty: true}}

      [] ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:flush, state), do: {:noreply, save(state)}

  @impl true
  def terminate(_reason, %{dirty: true, file: file}), do: write(file)
  def terminate(_reason, _state), do: :ok

  # ── persistence ────────────────────────────────────────────────────────────

  defp save(state) do
    write(state.file)
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:tokens, list()})
    %{state | dirty: false}
  end

  defp write(nil), do: :ok

  defp write(file) do
    entries =
      for {id, {hash, meta}} <- :ets.tab2list(@table) do
        %{
          id: id,
          name: meta.name,
          sha256: Base.encode16(hash, case: :lower),
          created_at: meta.created_at,
          last_used_at: meta.last_used_at
        }
      end

    File.mkdir_p!(Path.dirname(file))
    tmp = file <> ".tmp"
    File.write!(tmp, "")
    File.chmod!(tmp, 0o600)
    File.write!(tmp, Jason.encode_to_iodata!(%{version: 1, tokens: entries}, pretty: true))
    File.rename!(tmp, file)
  rescue
    e -> Logger.error("could not save API tokens to #{file}: #{Exception.message(e)}")
  end

  defp load(nil), do: []

  defp load(file) do
    with {:ok, json} <- File.read(file),
         {:ok, %{"tokens" => tokens}} <- Jason.decode(json) do
      for t <- tokens, {:ok, hash} <- [Base.decode16(t["sha256"] || "", case: :lower)] do
        meta = %{
          id: t["id"],
          name: t["name"],
          created_at: parse_time(t["created_at"]),
          last_used_at: parse_time(t["last_used_at"])
        }

        {t["id"], {hash, meta}}
      end
    else
      {:error, :enoent} -> []
      other -> Logger.error("could not read API tokens from #{file}: #{inspect(other)}") && []
    end
  end

  defp parse_time(nil), do: nil

  defp parse_time(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end
