defmodule EnvexWeb.SessionController do
  @moduledoc """
  Console sign-in and sign-out: the `.env` admin and local users
  (`Envex.Auth`), and single sign-on (`Envex.OIDC`).
  """

  use EnvexWeb, :controller

  require Logger

  alias Envex.{Auth, OIDC, SignIn}
  alias Envex.Auth.Throttle
  alias EnvexWeb.Auth, as: Guard

  def new(conn, params) do
    cond do
      not Auth.enabled?() ->
        redirect(conn, to: ~p"/")

      # Already signed in, sent here by an app (edge.signin=envex): renew
      # the app cookie and go back.
      match?({:ok, _}, Auth.current_user(get_session(conn))) ->
        {:ok, user} = Auth.current_user(get_session(conn))
        conn |> put_sign_in_cookie(user) |> go_on(params["return_to"], params["rd"])

      true ->
        render_form(conn, params["return_to"], params["rd"], nil, 200)
    end
  end

  def create(conn, %{"login" => %{"username" => user, "password" => password} = login}) do
    client = Guard.client_id(conn)
    return_to = login["return_to"]
    rd = login["rd"]

    with true <- Auth.enabled?() || :disabled,
         :ok <- Throttle.check(client),
         {:ok, user} <- Auth.authenticate(user, password) do
      Throttle.success(client)
      start_session(conn, user, return_to, rd)
    else
      :disabled ->
        redirect(conn, to: ~p"/")

      {:error, wait_s} ->
        render_form(
          conn,
          return_to,
          rd,
          gettext("Too many failed attempts. Try again in %{n} s.", n: wait_s),
          429
        )

      :error ->
        Throttle.failure(client)
        render_form(conn, return_to, rd, gettext("Wrong user name or password."), 401)
    end
  end

  def create(conn, _params),
    do: render_form(conn, nil, nil, gettext("Enter a user name and password."), 400)

  @flow_max_age_s 600

  @doc "Single sign-on, step 1: off to the provider."
  def oidc(conn, params) do
    with true <- OIDC.enabled?() || {:error, gettext("Single sign-on is not set up.")},
         {:ok, url, flow} <- OIDC.authorize() do
      flow =
        Map.merge(flow, %{
          "return_to" => params["return_to"],
          "rd" => params["rd"],
          "at" => System.system_time(:second)
        })

      conn |> put_session(:oidc_flow, flow) |> redirect(external: url)
    else
      {:error, msg} -> oidc_failed(conn, params["return_to"], params["rd"], msg, 502)
    end
  end

  @doc "Single sign-on, step 2: the provider sends the browser back here."
  def oidc_callback(conn, params) do
    flow = get_session(conn, :oidc_flow) || %{}
    conn = delete_session(conn, :oidc_flow)
    fresh? = is_integer(flow["at"]) and System.system_time(:second) - flow["at"] < @flow_max_age_s

    result =
      if OIDC.enabled?() and fresh?,
        do: OIDC.callback(params, flow),
        else: {:error, gettext("The sign-in expired or came from elsewhere. Try again.")}

    case result do
      {:ok, identity} ->
        start_session(conn, Auth.oidc_signed_in(identity), flow["return_to"], flow["rd"])

      {:error, :no_role, name} ->
        msg =
          gettext(
            "%{name} isn't in a group that may use envex. Ask an admin to add you to one.",
            name: name
          )

        oidc_failed(conn, flow["return_to"], flow["rd"], msg, 403)

      {:error, msg} ->
        oidc_failed(conn, flow["return_to"], flow["rd"], msg, 401)
    end
  end

  defp oidc_failed(conn, return_to, rd, msg, status) do
    Logger.warning("single sign-on failed: " <> msg)
    render_form(conn, return_to, rd, msg, status)
  end

  # Signed in: a new session, and the app sign-in cookie.
  defp start_session(conn, user, return_to, rd) do
    sid = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    conn
    # New session id: a session fixed before sign-in is never reused.
    |> configure_session(renew: true)
    |> clear_session()
    |> put_session_map(Map.put(Auth.session(user), "sid", sid))
    |> put_session(:live_socket_id, "user_session:" <> sid)
    |> put_sign_in_cookie(user)
    |> go_on(return_to, rd)
  end

  def delete(conn, _params) do
    if id = get_session(conn, :live_socket_id) do
      # Closes this session's open LiveViews at once.
      EnvexWeb.Endpoint.broadcast(id, "disconnect", %{})
    end

    conn
    |> configure_session(drop: true)
    |> delete_resp_cookie(SignIn.cookie_name(), cookie_opts(conn))
    |> redirect(to: ~p"/login")
  end

  # The app sign-in cookie, for the whole domain (Envex.SignIn).
  defp put_sign_in_cookie(conn, user),
    do:
      put_resp_cookie(
        conn,
        SignIn.cookie_name(),
        SignIn.token(user),
        cookie_opts(conn) ++ [max_age: SignIn.max_age_s()]
      )

  defp cookie_opts(conn) do
    https = conn.scheme == :https or get_req_header(conn, "x-forwarded-proto") == ["https"]
    [domain: SignIn.cookie_domain(), path: "/", http_only: true, secure: https, same_site: "Lax"]
  end

  # Back to the app (an absolute URL on the cookie domain) or a console page.
  defp go_on(conn, return_to, rd) do
    case SignIn.safe_redirect(rd) do
      nil -> redirect(conn, to: Guard.safe_return_to(return_to))
      url -> redirect(conn, external: url)
    end
  end

  defp put_session_map(conn, map),
    do: Enum.reduce(map, conn, fn {k, v}, c -> put_session(c, k, v) end)

  defp render_form(conn, return_to, rd, error, status) do
    rd = SignIn.safe_redirect(rd)

    form =
      Phoenix.Component.to_form(
        %{"username" => "", "password" => "", "return_to" => return_to, "rd" => rd},
        as: :login
      )

    sso_query =
      [return_to: return_to, rd: rd] |> Enum.reject(&is_nil(elem(&1, 1))) |> URI.encode_query()

    conn
    |> put_status(status)
    |> put_view(html: EnvexWeb.SessionHTML)
    |> render(:new,
      form: form,
      error: error,
      page_title: gettext("Sign in"),
      app_host: rd && URI.parse(rd).host,
      passwords: Auth.passwords?(),
      sso: OIDC.enabled?() && %{name: OIDC.name(), query: sso_query}
    )
  end
end
