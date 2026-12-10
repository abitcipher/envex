defmodule EnvexWeb.TokensApiTest do
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup do
    prev = Application.get_env(:envex, Envex.Auth)
    on_exit(fn -> Application.put_env(:envex, Envex.Auth, prev || []) end)
    {:ok, token, meta} = Envex.Tokens.create("test #{System.unique_integer([:positive])}")
    on_exit(fn -> Envex.Tokens.revoke(meta.id) end)
    %{token: token, meta: meta}
  end

  defp auth_on do
    hash = Envex.Auth.hash_password("a long admin password", 100_000)
    Application.put_env(:envex, Envex.Auth, username: "admin", password_hash: hash)
  end

  defp bearer(conn, t), do: put_req_header(conn, "authorization", "Bearer " <> t)

  test "with auth on, a token opens the API (not the pages)", %{conn: conn, token: token} do
    auth_on()
    assert json_response(get(bearer(conn, token), ~p"/api/v1/status"), 200)

    assert %{"window_s" => 60, "totals" => %{"rps" => _}} =
             json_response(get(bearer(conn, token), ~p"/api/v1/traffic"), 200)

    assert redirected_to(get(bearer(conn, token), ~p"/")) =~ "/login"

    assert %{"error" => "invalid or revoked token"} =
             json_response(get(bearer(conn, "envex_x_y"), ~p"/api/v1/routes"), 401)
  end

  test "with auth off, a token also works through a proxy", %{conn: conn, token: token} do
    conn = put_req_header(conn, "x-forwarded-for", "198.51.100.9")
    assert json_response(get(bearer(conn, token), ~p"/api/v1/status"), 200)
    assert json_response(get(conn, ~p"/api/v1/status"), 403)
  end

  test "revoked tokens stop working at once", %{conn: conn, token: token, meta: meta} do
    auth_on()
    :ok = Envex.Tokens.revoke(meta.id)
    assert json_response(get(bearer(conn, token), ~p"/api/v1/status"), 401)
  end

  test "/healthz answers one word without sign-in", %{conn: conn} do
    auth_on()
    conn = get(put_req_header(conn, "x-forwarded-for", "198.51.100.9"), ~p"/healthz")
    assert conn.status in [200, 503]
    assert conn.resp_body in ["ok\n", "degraded\n", "error\n"]
  end

  test "Settings: create shows the token once, revoke removes it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    html = view |> form("#token-form", token: %{name: "uptime"}) |> render_submit()
    assert has_element?(view, "#new-token-value")
    [value] = Regex.run(~r/envex_[A-Za-z0-9-]{8}_[A-Za-z0-9_-]{43}/, html)
    assert {:ok, %{id: id}} = Envex.Tokens.verify(value)

    view |> element("#new-token button", "Done") |> render_click()
    refute has_element?(view, "#new-token-value")
    refute render(view) =~ value

    view |> element("#token-#{id} button", "Revoke") |> render_click()
    refute has_element?(view, "#token-#{id}")
    assert Envex.Tokens.verify(value) == :error

    assert view |> form("#token-form", token: %{name: " "}) |> render_submit() =~
             "Give the token a name"
  end
end
