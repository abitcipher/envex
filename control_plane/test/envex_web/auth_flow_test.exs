defmodule EnvexWeb.AuthFlowTest do
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @password "a long admin password"

  setup do
    prev = Application.get_env(:envex, Envex.Auth)
    on_exit(fn -> Application.put_env(:envex, Envex.Auth, prev || []) end)
    :ok
  end

  defp auth_on,
    do: Application.put_env(:envex, Envex.Auth, username: "admin", password_hash: hash())

  defp auth_off, do: Application.put_env(:envex, Envex.Auth, password_hash: nil)

  # Hashing is deliberately slow; reuse one hash for the whole module.
  defp hash do
    case :persistent_term.get({__MODULE__, :hash}, nil) do
      nil ->
        h = Envex.Auth.hash_password(@password, 100_000)
        :persistent_term.put({__MODULE__, :hash}, h)
        h

      h ->
        h
    end
  end

  # A distinct client per test keeps the login throttle isolated.
  defp client(conn),
    do:
      put_req_header(
        conn,
        "x-forwarded-for",
        "203.0.113.#{System.unique_integer([:positive]) |> rem(250)}"
      )

  defp sign_in(conn, password \\ @password, return_to \\ nil) do
    post(conn, ~p"/login", %{
      "login" => %{"username" => "admin", "password" => password, "return_to" => return_to}
    })
  end

  describe "auth off (no password)" do
    setup do: auth_off()

    test "direct access works; anything through a proxy is refused", %{conn: conn} do
      assert html_response(get(conn, ~p"/"), 200)

      proxied = put_req_header(conn, "x-forwarded-for", "198.51.100.7")
      assert text_response(get(proxied, ~p"/"), 403) =~ "ENVEX_ADMIN_PASSWORD_HASH"
      assert %{"error" => _} = json_response(get(proxied, ~p"/api/v1/status"), 403)
      assert redirected_to(get(conn, ~p"/login")) == "/"
    end
  end

  describe "auth on" do
    setup do: auth_on()

    test "pages redirect to sign-in and come back after it", %{conn: conn} do
      conn = client(conn)
      assert redirected_to(get(conn, ~p"/routes?q=api")) == "/login?return_to=%2Froutes%3Fq%3Dapi"

      page = get(conn, ~p"/login?return_to=/routes")
      html = html_response(page, 200)
      assert html =~ ~s(autocomplete="current-password")
      assert html =~ ~s(autocomplete="username")

      conn = sign_in(conn, @password, "/routes?q=api")
      assert redirected_to(conn) == "/routes?q=api"

      conn = recycle(conn)
      assert html_response(get(conn, ~p"/"), 200)
      assert {:ok, _view, _} = live(conn, ~p"/certificates")
      assert json_response(get(conn, ~p"/api/v1/status"), 200)
    end

    test "wrong password: 401 and no session", %{conn: conn} do
      conn = conn |> client() |> sign_in("nope")
      assert html_response(conn, 401) =~ "Wrong user name or password"
      assert redirected_to(get(recycle(conn), ~p"/")) =~ "/login"
    end

    test "five failures lock the client out for a while", %{conn: conn} do
      conn = client(conn)
      for _ <- 1..5, do: assert(html_response(sign_in(conn, "nope"), 401))
      assert html_response(sign_in(conn, @password), 429) =~ "Too many failed attempts"
    end

    test "no open redirect after sign-in", %{conn: conn} do
      conn = conn |> client() |> sign_in(@password, "//evil.example/x")
      assert redirected_to(conn) == "/"
    end

    test "API without a session: 401 JSON", %{conn: conn} do
      assert %{"error" => "sign in or send an API token"} =
               json_response(get(conn, ~p"/api/v1/status"), 401)
    end

    test "LiveViews re-check the session", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login" <> _}}} = live(conn, ~p"/")
    end

    test "sign out ends the session", %{conn: conn} do
      conn = conn |> client() |> sign_in()
      conn = delete(recycle(conn), ~p"/logout")
      assert redirected_to(conn) == "/login"
      assert redirected_to(get(recycle(conn), ~p"/")) =~ "/login"
    end

    test "the settings page shows the password is set, never the hash", %{conn: conn} do
      System.put_env("ENVEX_ADMIN_PASSWORD_HASH", hash())
      on_exit(fn -> System.delete_env("ENVEX_ADMIN_PASSWORD_HASH") end)
      conn = conn |> client() |> sign_in()
      {:ok, _view, html} = live(recycle(conn), ~p"/settings")
      assert html =~ "set (hidden)"
      refute html =~ hash()
    end
  end
end
