defmodule Envex.Auth do
  @moduledoc """
  Who may use the console (no database).

  * The `.env` admin: `ENVEX_ADMIN_USER` with a PBKDF2-SHA256 hash in
    `ENVEX_ADMIN_PASSWORD_HASH` (format `pbkdf2-sha256:<iterations>:<salt>:<hash>`,
    base64url; `:` rather than the usual `$`, which Compose would interpolate
    in `.env`). Create one with `just admin-password`. It is the break-glass
    account: always an admin, managed outside the console.
  * Local users with roles (`Envex.Users`, `Envex.Auth.Role`), managed by
    admins on /settings.
  * Single sign-on users (`Envex.OIDC`): not stored; the session carries
    their name and groups, and the role is worked out from the groups on
    every check.
  * Sessions name the user and carry a version: changing a password (the
    admin's in `.env`, or a user's), a role or a user's status signs that
    user's sessions out.
  * When there is neither an admin hash nor a user, auth is *off*: the
    console then only answers requests that did not come through a proxy
    (see `EnvexWeb.Auth`), so it can never be exposed publicly without a
    password.
  """

  alias Envex.Auth.{Role, User}
  alias Envex.{OIDC, Users}

  @iterations 600_000
  @session_max_age_s 7 * 24 * 3600
  @env_id "env:admin"

  def session_max_age_s, do: @session_max_age_s

  defp config, do: Application.get_env(:envex, __MODULE__, [])

  @doc "Is sign-in required (an admin hash, a user or single sign-on)?"
  def enabled?, do: passwords?() or OIDC.enabled?()

  @doc "Can anyone sign in with a password (the `.env` admin or a user)?"
  def passwords?, do: env_admin?() or Users.any?()

  @doc "Is the `.env` admin configured?"
  def env_admin?, do: password_hash() not in [nil, ""]

  def env_username, do: config()[:username] || "admin"
  defp password_hash, do: config()[:password_hash]

  @doc "Hashes a password (for `ENVEX_ADMIN_PASSWORD_HASH` and local users)."
  def hash_password(password, iterations \\ @iterations) when is_binary(password) do
    salt = :crypto.strong_rand_bytes(16)
    hash = pbkdf2(password, salt, iterations)
    Enum.join(["pbkdf2-sha256", iterations, b64(salt), b64(hash)], ":")
  end

  @doc "Does `password` match a stored hash? Constant time; false for a bad hash."
  def check_hash(password, stored) when is_binary(password) and is_binary(stored) do
    case parse(stored) do
      {:ok, iterations, salt, expected} ->
        Plug.Crypto.secure_compare(pbkdf2(password, salt, iterations), expected)

      :error ->
        false
    end
  end

  def check_hash(_, _), do: false

  @doc """
  Checks credentials: the `.env` admin first, then local users. Either way
  one full hash is computed, so timing doesn't reveal whether a name exists.
  """
  @spec authenticate(term(), term()) :: {:ok, User.t()} | :error
  def authenticate(username, password) when is_binary(username) and is_binary(password) do
    if env_admin?() and Plug.Crypto.secure_compare(username, env_username()) do
      if check_hash(password, password_hash()), do: {:ok, env_user()}, else: :error
    else
      with {:ok, u} <- Users.verify(username, password) do
        Users.signed_in(u.id)
        {:ok, local_user(u)}
      end
    end
  end

  def authenticate(_, _), do: :error

  @doc """
  Session values for a signed-in user (also the app sign-in cookie,
  `Envex.SignIn`). Single sign-on users also carry name and groups.
  """
  def session(user, now \\ System.system_time(:second))

  def session(%User{source: :oidc} = user, now) do
    %{
      "uid" => user.id,
      "v" => user.version,
      "signed_in_at" => now,
      "oidc" => %{"n" => user.name, "g" => user.groups}
    }
  end

  def session(%User{} = user, now),
    do: %{"uid" => user.id, "v" => user.version, "signed_in_at" => now}

  @doc "The user of a current, unexpired session."
  @spec current_user(map(), integer()) :: {:ok, User.t()} | :error
  def current_user(session, now \\ System.system_time(:second))

  def current_user(
        %{"uid" => "oidc:" <> _ = id, "v" => v, "signed_in_at" => at, "oidc" => o},
        now
      )
      when is_integer(at) and is_map(o) do
    oidc_user(
      %User{
        id: id,
        name: o["n"],
        role: nil,
        source: :oidc,
        version: v,
        signed_in_at: at,
        groups: o["g"]
      },
      now
    )
  end

  def current_user(%{"uid" => id, "v" => v, "signed_in_at" => at}, now) when is_integer(at) do
    if now - at < @session_max_age_s, do: user(id, v), else: :error
  end

  def current_user(_, _), do: :error

  @doc """
  Is a signed-in user still allowed, and with which role now? For open
  pages when users or settings change.
  """
  @spec recheck(User.t()) :: {:ok, User.t()} | :error
  def recheck(%User{source: :oidc} = user), do: oidc_user(user, System.system_time(:second))
  def recheck(%User{id: id, version: v}), do: user(id, v)

  @doc "A single sign-on user who just signed in (`Envex.OIDC.callback/2`)."
  def oidc_signed_in(
        %{sub: sub, name: name, groups: groups, role: role},
        now \\ System.system_time(:second)
      ) do
    %User{
      id: "oidc:" <> sub,
      name: name,
      role: role,
      source: :oidc,
      version: OIDC.version(),
      signed_in_at: now,
      groups: groups
    }
  end

  # Single sign-on still configured the same, session not too old, and the
  # groups still map to a role.
  defp oidc_user(%User{version: v, signed_in_at: at, name: name, groups: groups} = u, now)
       when is_binary(v) and is_integer(at) and is_binary(name) and is_list(groups) do
    with true <- OIDC.enabled?(),
         true <- now - at < OIDC.session_max_age_s(),
         true <- Plug.Crypto.secure_compare(v, OIDC.version()),
         role when not is_nil(role) <- OIDC.role_for(groups) do
      {:ok, %{u | role: role}}
    else
      _ -> :error
    end
  end

  defp oidc_user(_, _), do: :error

  @doc "Is this session a current, unexpired session?"
  def valid_session?(session, now \\ System.system_time(:second)),
    do: match?({:ok, _}, current_user(session, now))

  @doc "The user `id` if `version` is still current (sessions, app sign-in cookies)."
  @spec user(term(), term()) :: {:ok, User.t()} | :error
  def user(@env_id, v) when is_binary(v) do
    if env_admin?() and Plug.Crypto.secure_compare(v, env_version()),
      do: {:ok, env_user()},
      else: :error
  end

  def user("local:" <> id, v) when is_binary(v) do
    case Users.get(id) do
      %{disabled: false, epoch: epoch} = u ->
        if Plug.Crypto.secure_compare(v, epoch), do: {:ok, local_user(u)}, else: :error

      _ ->
        :error
    end
  end

  def user(_, _), do: :error

  @doc """
  May `user` do `action`? `:view` (every role), `:operate` (operator: routing
  changes, Docker actions) or `:administer` (admin: users, tokens, servers).
  With auth off (`nil` user, loopback only) everything is allowed.
  """
  def can?(nil, _action), do: not enabled?()
  def can?(%User{role: role}, :view), do: Role.at_least?(role, :viewer)
  def can?(%User{role: role}, :operate), do: Role.at_least?(role, :operator)
  def can?(%User{role: role}, :administer), do: Role.at_least?(role, :admin)

  @doc "The `.env` admin as a signed-in user (only meaningful while `env_admin?/0`)."
  def env_user,
    do: %User{
      id: @env_id,
      name: env_username(),
      role: :admin,
      source: :env,
      version: env_version()
    }

  defp local_user(u),
    do: %User{
      id: "local:" <> u.id,
      name: u.username,
      role: u.role,
      source: :local,
      version: u.epoch
    }

  # Changes whenever the .env password changes.
  defp env_version do
    :crypto.hash(:sha256, ["envex-session:", password_hash() || ""])
    |> binary_part(0, 12)
    |> b64()
  end

  defp parse(stored) do
    with ["pbkdf2-sha256", iter, salt, hash] <- String.split(stored, ":"),
         {iterations, ""} when iterations >= 100_000 <- Integer.parse(iter),
         {:ok, salt} <- Base.url_decode64(salt, padding: false),
         {:ok, hash} <- Base.url_decode64(hash, padding: false) do
      {:ok, iterations, salt, hash}
    else
      _ -> :error
    end
  end

  defp pbkdf2(password, salt, iterations),
    do: :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, 32)

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  @doc false
  # `bin/envex eval 'Envex.Auth.hash_stdin()'`: reads the password from
  # stdin, so it never appears in a command line or shell history.
  def hash_stdin do
    case IO.read(:eof) do
      pw when is_binary(pw) and byte_size(pw) >= 12 ->
        IO.puts(hash_password(String.trim_trailing(pw, "\n")))

      _ ->
        IO.puts(:stderr, "password must be at least 12 characters") && System.halt(1)
    end
  end
end
