defmodule Envex.SignIn do
  @moduledoc """
  envex sign-in for apps (`edge.signin=envex`): a route asks the visitor to
  be signed in to the envex console.

  Signing in to the console also sets a signed cookie for the whole domain
  (`cookie_domain`, e.g. `.envex.artcomplect.com`). Envoy asks
  `EnvexWeb.SignInController.check/2` (forward auth over the private mesh
  network) on every request to such a route: with a valid cookie the
  request goes through, with `remote-user` set; without one the visitor is
  sent to the console login, and back afterwards.

  The cookie names the user and the version of their account, so it stops
  working when they are signed out by a password, role or status change,
  like console sessions. It only opens apps, not the console (that has its
  own session), and Envoy removes it before a request reaches an app.

  Pure apart from reading the configuration.
  """

  alias Envex.Auth

  @cookie "envex_signin"
  @salt "envex app sign-in"

  def cookie_name, do: @cookie
  def max_age_s, do: Auth.session_max_age_s()

  defp config, do: Application.get_env(:envex, __MODULE__, [])

  @doc "Domain the cookie is set for; apps must be on it or below it."
  def cookie_domain, do: config()[:cookie_domain] || "localhost"

  @doc "Public base URL of the console, where visitors sign in."
  def console_url, do: config()[:console_url] || "http://localhost:4000"

  @doc "Where Envoy asks (control plane, private network)."
  def check_url, do: config()[:check_url] || "http://control_plane:4000/signin/check"

  @doc """
  The check URL for one route: with `groups` / `users` limits (comma-separated
  in the query) when it has any.
  """
  def check_url(groups, users) do
    case Enum.reject([groups: groups, users: users], &is_nil(elem(&1, 1))) do
      [] ->
        check_url()

      limits ->
        check_url() <>
          "?" <> URI.encode_query(Enum.map(limits, fn {k, v} -> {k, Enum.join(v, ",")} end))
    end
  end

  @doc """
  `%{groups:, users:}` when `url` is a check URL made by `check_url/2`,
  `nil` for any other auth service.
  """
  def parse_check_url(url) when is_binary(url) do
    base = check_url()

    case String.split(url, "?", parts: 2) do
      [^base] ->
        %{groups: nil, users: nil}

      [^base, query] ->
        q = URI.decode_query(query)
        %{groups: limit(q["groups"]), users: limit(q["users"])}

      _ ->
        nil
    end
  end

  def parse_check_url(_), do: nil

  @doc """
  May `user` open an app limited to `groups` / `users` (`nil` = no limit)?
  Either is enough: one of the user's groups (single sign-on), or their
  name (case-insensitive). Local users and the built-in admin have no groups.
  """
  def allowed?(_user, nil, nil), do: true

  def allowed?(%Envex.Auth.User{} = user, groups, users) do
    name = String.downcase(user.name)

    Enum.any?(groups || [], &(&1 in user.groups)) or
      Enum.any?(users || [], &(String.downcase(&1) == name))
  end

  @doc "Parses a comma-separated limit from the check URL (`nil` when absent)."
  def limit(nil), do: nil
  def limit(""), do: nil

  def limit(s) when is_binary(s),
    do: s |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  def limit(_), do: nil

  @doc "A cookie value for a signed-in user (their session values, `Envex.Auth.session/2`)."
  def token(%Envex.Auth.User{} = user, now \\ System.system_time(:second)) do
    Phoenix.Token.sign(EnvexWeb.Endpoint, @salt, Auth.session(user, now), signed_at: now)
  end

  @doc "`{:ok, %Envex.Auth.User{}}` for a current cookie value."
  def verify(nil), do: :error

  def verify(token) when is_binary(token) do
    case Phoenix.Token.verify(EnvexWeb.Endpoint, @salt, token, max_age: max_age_s()) do
      {:ok, %{"uid" => _} = session} -> Auth.current_user(session)
      _ -> :error
    end
  end

  @doc "Is `host` the cookie domain or below it?"
  def covered?(host) when is_binary(host) do
    host = host |> String.downcase() |> String.split(":") |> hd()
    domain = cookie_domain()
    host == domain or String.ends_with?(host, "." <> domain)
  end

  def covered?(_), do: false

  @doc """
  Where to send a visitor after sign-in: only http(s) URLs on the cookie
  domain (no open redirect). `nil` otherwise.
  """
  def safe_redirect(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h, userinfo: nil}}
      when s in ["http", "https"] and is_binary(h) ->
        if covered?(h), do: url

      _ ->
        nil
    end
  end

  def safe_redirect(_), do: nil

  @doc "The console login URL that returns to `url` afterwards."
  def login_url(url), do: console_url() <> "/login?" <> URI.encode_query(rd: url)
end
