defmodule Envex.Users do
  @moduledoc """
  Local console users, managed by admins on /settings.

  * Each user has a role (`Envex.Auth.Role`) and a password, stored only as a
    PBKDF2-SHA256 hash (`Envex.Auth.hash_password/1`), like the admin's.
  * Stored in `<data dir>/users.json` (0600), on a volume Envoy can't read.
  * Every user has an `epoch`: a random value that changes when the
    password, role or status changes. Sessions carry it, so such a change
    signs that user out everywhere (`Envex.Auth.current_user/1`).
  * The `.env` admin (`ENVEX_ADMIN_PASSWORD_HASH`) is not stored here: it is
    the break-glass account and always exists while its hash is set.
  * Reads go to a protected ETS table; hashing happens in the caller, so a
    slow hash never blocks this process.
  * Changes are broadcast on `"envex:users"` as `{:users, list}`.
  """

  use GenServer
  require Logger

  alias Envex.Auth
  alias Envex.Auth.Role

  @table :envex_users
  @topic "envex:users"
  @max_users 200
  @min_password 12

  @type meta :: %{
          id: String.t(),
          username: String.t(),
          role: Role.t(),
          disabled: boolean(),
          created_at: DateTime.t(),
          last_sign_in_at: DateTime.t() | nil
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(Envex.PubSub, @topic)
  def min_password, do: @min_password

  # ── reads (ETS, no call) ─────────────────────────────────────────────────

  @doc "Users by name (metadata only: never the hash or epoch)."
  @spec list() :: [meta()]
  def list do
    entries() |> Enum.map(&meta/1) |> Enum.sort_by(&String.downcase(&1.username))
  end

  @doc "Is there at least one local user?"
  def any?, do: :ets.whereis(@table) != :undefined and :ets.info(@table, :size) > 0

  @doc "A user with its session epoch, for `Envex.Auth`. `nil` if unknown."
  def get(id) do
    with true <- :ets.whereis(@table) != :undefined,
         [{^id, user}] <- :ets.lookup(@table, id) do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Checks a local user's password. An unknown or disabled user still costs a
  full hash, so timing doesn't tell which names exist.
  """
  def verify(username, password) when is_binary(username) and is_binary(password) do
    case find(username) do
      %{disabled: false, hash: hash} = user ->
        if Auth.check_hash(password, hash), do: {:ok, user}, else: :error

      _ ->
        Auth.check_hash(password, dummy_hash())
        :error
    end
  end

  def verify(_, _), do: :error

  defp find(username) do
    key = String.downcase(username)
    Enum.find(entries(), &(String.downcase(&1.username) == key))
  end

  defp entries do
    if :ets.whereis(@table) == :undefined,
      do: [],
      else: :ets.tab2list(@table) |> Enum.map(&elem(&1, 1))
  end

  defp meta(u), do: Map.take(u, [:id, :username, :role, :disabled, :created_at, :last_sign_in_at])

  # Same cost as a real check, for unknown users.
  defp dummy_hash do
    case :persistent_term.get({__MODULE__, :dummy}, nil) do
      nil ->
        h = Auth.hash_password(Base.encode64(:crypto.strong_rand_bytes(16)))
        :persistent_term.put({__MODULE__, :dummy}, h)
        h

      h ->
        h
    end
  end

  # ── validation (pure) ────────────────────────────────────────────────────

  @doc "User names: 1–64 of letters, digits and `. _ @ -`."
  def valid_username?(name) when is_binary(name),
    do: Regex.match?(~r/\A[A-Za-z0-9._@-]{1,64}\z/, name)

  def valid_username?(_), do: false

  @doc "`:ok` or `{:error, message}` for a new password."
  def check_password(pw) when is_binary(pw) do
    cond do
      String.length(pw) < @min_password ->
        {:error, "Use at least #{@min_password} characters."}

      byte_size(pw) > 1024 ->
        {:error, "That password is too long."}

      true ->
        :ok
    end
  end

  def check_password(_), do: {:error, "Enter a password."}

  # ── writes ───────────────────────────────────────────────────────────────

  @doc "Creates a user. `{:ok, meta}` or `{:error, message}`."
  def create(username, role, password) do
    username = if is_binary(username), do: String.trim(username), else: ""

    with :ok <- check_new_name(username),
         {:ok, role} <- Role.cast(role),
         :ok <- check_password(password) do
      GenServer.call(__MODULE__, {:create, username, role, Auth.hash_password(password)})
    end
  end

  def set_role(id, role) do
    with {:ok, role} <- Role.cast(role), do: GenServer.call(__MODULE__, {:set_role, id, role})
  end

  def set_password(id, password) do
    with :ok <- check_password(password),
         do: GenServer.call(__MODULE__, {:set_password, id, Auth.hash_password(password)})
  end

  def set_disabled(id, disabled) when is_boolean(disabled),
    do: GenServer.call(__MODULE__, {:set_disabled, id, disabled})

  def delete(id), do: GenServer.call(__MODULE__, {:delete, id})

  @doc "Records a sign-in (best effort; saved with the next change or flush)."
  def signed_in(id), do: GenServer.cast(__MODULE__, {:signed_in, id})

  defp check_new_name(username) do
    cond do
      not valid_username?(username) ->
        {:error, "User names are 1–64 letters, digits or . _ @ -"}

      String.downcase(username) == String.downcase(Auth.env_username()) and Auth.env_admin?() ->
        {:error, "That name belongs to the built-in admin."}

      find(username) ->
        {:error, "A user with that name exists."}

      true ->
        :ok
    end
  end

  # ── server ───────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    config = Keyword.merge(Application.get_env(:envex, __MODULE__, []), opts)
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, %{file: config[:file], dirty: false}, {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, state) do
    for u <- load(state.file), do: :ets.insert(@table, {u.id, u})
    {:noreply, state}
  end

  @impl true
  def handle_call({:create, username, role, hash}, _from, state) do
    cond do
      :ets.info(@table, :size) >= @max_users ->
        {:reply, {:error, "Too many users (#{@max_users})."}, state}

      # Checked again here: two creates may race past the caller's check.
      find(username) ->
        {:reply, {:error, "A user with that name exists."}, state}

      true ->
        user = %{
          id: random(9),
          username: username,
          role: role,
          hash: hash,
          epoch: random(9),
          disabled: false,
          created_at: now(),
          last_sign_in_at: nil
        }

        :ets.insert(@table, {user.id, user})
        Logger.info("user created: #{username} (#{role})")
        {:reply, {:ok, meta(user)}, save(state)}
    end
  end

  def handle_call({:set_role, id, role}, _from, state) do
    change(state, id, fn u ->
      if u.role == :admin and role != :admin and not other_admin?(id),
        do: {:error, "Keep at least one admin."},
        else: {:ok, %{u | role: role, epoch: random(9)}}
    end)
  end

  def handle_call({:set_password, id, hash}, _from, state),
    do: change(state, id, &{:ok, %{&1 | hash: hash, epoch: random(9)}})

  def handle_call({:set_disabled, id, disabled}, _from, state) do
    change(state, id, fn u ->
      if disabled and u.role == :admin and not other_admin?(id),
        do: {:error, "Keep at least one admin."},
        else: {:ok, %{u | disabled: disabled, epoch: random(9)}}
    end)
  end

  def handle_call({:delete, id}, _from, state) do
    case :ets.lookup(@table, id) do
      [{^id, u}] ->
        if u.role == :admin and not u.disabled and not other_admin?(id) do
          {:reply, {:error, "Keep at least one admin."}, state}
        else
          :ets.delete(@table, id)
          Logger.info("user deleted: #{u.username}")
          {:reply, :ok, save(state)}
        end

      [] ->
        {:reply, {:error, "No such user."}, state}
    end
  end

  @impl true
  def handle_cast({:signed_in, id}, state) do
    case :ets.lookup(@table, id) do
      [{^id, u}] ->
        :ets.insert(@table, {id, %{u | last_sign_in_at: now()}})
        if not state.dirty, do: Process.send_after(self(), :flush, 60_000)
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

  defp change(state, id, fun) do
    with [{^id, u}] <- :ets.lookup(@table, id),
         {:ok, new} <- fun.(u) do
      :ets.insert(@table, {id, new})

      Logger.info(
        "user changed: #{new.username} (#{new.role}#{if new.disabled, do: ", disabled"})"
      )

      {:reply, :ok, save(state)}
    else
      [] -> {:reply, {:error, "No such user."}, state}
      {:error, _} = e -> {:reply, e, state}
    end
  end

  # Another enabled admin remains: a local one, or the .env admin.
  defp other_admin?(id) do
    Auth.env_admin?() or
      Enum.any?(entries(), &(&1.id != id and &1.role == :admin and not &1.disabled))
  end

  defp random(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  # ── persistence ──────────────────────────────────────────────────────────

  defp save(state) do
    write(state.file)
    Phoenix.PubSub.broadcast(Envex.PubSub, @topic, {:users, list()})
    %{state | dirty: false}
  end

  defp write(nil), do: :ok

  defp write(file) do
    users =
      for u <- entries() do
        u |> Map.update!(:role, &Atom.to_string/1)
      end

    File.mkdir_p!(Path.dirname(file))
    tmp = file <> ".tmp"
    File.write!(tmp, "")
    File.chmod!(tmp, 0o600)
    File.write!(tmp, Jason.encode_to_iodata!(%{version: 1, users: users}, pretty: true))
    File.rename!(tmp, file)
  rescue
    e -> Logger.error("could not save users to #{file}: #{Exception.message(e)}")
  end

  defp load(nil), do: []

  defp load(file) do
    with {:ok, json} <- File.read(file),
         {:ok, %{"users" => users}} <- Jason.decode(json) do
      for u <- users, {:ok, role} <- [Role.cast(u["role"])], valid_username?(u["username"]) do
        %{
          id: u["id"],
          username: u["username"],
          role: role,
          hash: u["hash"],
          epoch: u["epoch"],
          disabled: u["disabled"] == true,
          created_at: parse_time(u["created_at"]),
          last_sign_in_at: parse_time(u["last_sign_in_at"])
        }
      end
    else
      {:error, :enoent} -> []
      other -> Logger.error("could not read users from #{file}: #{inspect(other)}") && []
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
