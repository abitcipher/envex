defmodule EnvexWeb.SignInController do
  @moduledoc """
  The forward-auth check behind `edge.signin=envex` (`Envex.SignIn`).

  Envoy calls `GET /signin/check` over the private network with the
  visitor's headers and X-Forwarded-{Method,Proto,Host,Uri}. The answer:

  * 200 with `remote-user` (and `remote-groups`, comma-separated, for
    single sign-on users): a current sign-in cookie;
  * 403: signed in, but the route is limited (`groups` / `users` in the
    check URL's query, from `edge.signin.groups` / `edge.signin.users`)
    and this user is in none of them;
  * 302 to the console login (GET/HEAD) or 401 (other methods, whose body
    a redirect would lose): not signed in;
  * 403: the app's host is not under the cookie domain, so the cookie can
    never reach it;
  * 503: sign-in is off (no admin password, no users), so nobody can sign in.
  """

  use EnvexWeb, :controller

  alias Envex.{Auth, SignIn}

  def check(conn, params) do
    conn = fetch_cookies(conn)
    host = header(conn, "x-forwarded-host")
    signed_in = SignIn.verify(conn.req_cookies[SignIn.cookie_name()])

    cond do
      not Auth.enabled?() ->
        text_reply(
          conn,
          503,
          "envex sign-in needs an admin password (ENVEX_ADMIN_PASSWORD_HASH) or users\n"
        )

      not SignIn.covered?(host) ->
        text_reply(
          conn,
          403,
          "envex sign-in only works for hosts under #{SignIn.cookie_domain()}\n"
        )

      match?({:ok, _}, signed_in) ->
        {:ok, user} = signed_in
        groups = SignIn.limit(params["groups"])
        users = SignIn.limit(params["users"])

        if SignIn.allowed?(user, groups, users) do
          conn
          |> put_resp_header("remote-user", user.name)
          |> put_groups(user.groups)
          |> send_resp(200, "")
        else
          conn
          |> put_resp_header("cache-control", "no-store")
          |> text_reply(
            403,
            "envex: #{user.name} may not open this app; it is for some users or groups only. " <>
              "Sign out at #{SignIn.console_url()} to use another account.\n"
          )
        end

      header(conn, "x-forwarded-method") in ["GET", "HEAD", nil] ->
        url =
          (header(conn, "x-forwarded-proto") || "https") <>
            "://" <> host <> (header(conn, "x-forwarded-uri") || "/")

        conn
        |> put_resp_header("location", SignIn.login_url(url))
        |> put_resp_header("cache-control", "no-store")
        |> text_reply(302, "sign in: #{SignIn.console_url()}/login\n")

      true ->
        text_reply(conn, 401, "envex: sign in first (#{SignIn.console_url()}/login)\n")
    end
  end

  defp put_groups(conn, []), do: conn

  defp put_groups(conn, groups),
    do: put_resp_header(conn, "remote-groups", Enum.join(groups, ","))

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp text_reply(conn, status, body),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(status, body)
end
