defmodule EnvexWeb.SignInTest do
  use EnvexWeb.ConnCase, async: false

  alias Envex.SignIn

  @password "a long admin password"

  setup do
    prev = {Application.get_env(:envex, Envex.Auth), Application.get_env(:envex, SignIn)}

    on_exit(fn ->
      Application.put_env(:envex, Envex.Auth, elem(prev, 0) || [])
      Application.put_env(:envex, SignIn, elem(prev, 1) || [])
    end)

    Application.put_env(:envex, Envex.Auth, username: "admin", password_hash: hash())

    Application.put_env(:envex, SignIn,
      cookie_domain: "example.test",
      console_url: "https://console.example.test",
      check_url: "http://control_plane:4000/signin/check"
    )

    :ok
  end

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

  defp client(conn),
    do:
      put_req_header(
        conn,
        "x-forwarded-for",
        "203.0.113.#{System.unique_integer([:positive]) |> rem(250)}"
      )

  # What Envoy's forward-auth filter sends.
  defp check(conn, opts) do
    conn
    |> put_req_header("x-forwarded-host", Keyword.get(opts, :host, "app.example.test"))
    |> put_req_header("x-forwarded-proto", "https")
    |> put_req_header("x-forwarded-uri", "/page?x=1")
    |> put_req_header("x-forwarded-method", Keyword.get(opts, :method, "GET"))
    |> then(fn c ->
      if cookie = opts[:cookie],
        do: put_req_header(c, "cookie", "envex_signin=" <> cookie),
        else: c
    end)
    |> get("/signin/check" <> Keyword.get(opts, :query, ""))
  end

  # The .env admin, as signed in.
  defp admin do
    {:ok, user} = Envex.Auth.authenticate("admin", @password)
    user
  end

  describe "Envex.SignIn" do
    test "tokens verify until the password changes" do
      t = SignIn.token(admin())
      assert {:ok, %Envex.Auth.User{name: "admin"}} = SignIn.verify(t)
      assert SignIn.verify(t <> "x") == :error
      assert SignIn.verify(nil) == :error

      Application.put_env(:envex, Envex.Auth,
        username: "admin",
        password_hash: Envex.Auth.hash_password("another password", 1_000)
      )

      assert SignIn.verify(t) == :error
    end

    test "expired tokens are refused" do
      old = SignIn.token(admin(), System.system_time(:second) - SignIn.max_age_s() - 10)
      assert SignIn.verify(old) == :error
    end

    test "only hosts under the cookie domain; only redirects there" do
      assert SignIn.covered?("example.test")
      assert SignIn.covered?("App.Example.test:8443")
      refute SignIn.covered?("badexample.test")
      refute SignIn.covered?("example.test.evil.com")
      refute SignIn.covered?(nil)

      assert SignIn.safe_redirect("https://app.example.test/x?y=1") ==
               "https://app.example.test/x?y=1"

      assert SignIn.safe_redirect("https://evil.com/?app.example.test") == nil
      assert SignIn.safe_redirect("https://user@app.example.test/") == nil
      assert SignIn.safe_redirect("javascript:alert(1)//app.example.test") == nil
      assert SignIn.safe_redirect("//app.example.test/") == nil
    end
  end

  describe "GET /signin/check (asked by Envoy)" do
    test "a current cookie: 200 with the user", %{conn: conn} do
      conn = check(conn, cookie: SignIn.token(admin()))
      assert conn.status == 200
      assert get_resp_header(conn, "remote-user") == ["admin"]
    end

    test "no or bad cookie: GET goes to the console login and back", %{conn: conn} do
      for c <- [nil, "forged"] do
        conn = check(conn, cookie: c)
        assert conn.status == 302

        assert get_resp_header(conn, "location") == [
                 "https://console.example.test/login?rd=" <>
                   URI.encode_www_form("https://app.example.test/page?x=1")
               ]
      end
    end

    test "other methods get 401 (a redirect would lose the body)", %{conn: conn} do
      assert check(conn, method: "POST").status == 401
    end

    test "hosts outside the cookie domain: 403", %{conn: conn} do
      assert check(conn, host: "app.other.test", cookie: SignIn.token(admin())).status == 403
    end

    test "a limited route: only its groups or users; remote-groups for SSO users",
         %{conn: conn} do
      sso = %Envex.Auth.User{
        id: "oidc:1",
        name: "Bob",
        role: :viewer,
        source: :oidc,
        version: "v",
        groups: ["ops", "staff"]
      }

      assert SignIn.allowed?(sso, ["ops"], nil)
      assert SignIn.allowed?(sso, ["x"], ["bob"]), "user names: case-insensitive"
      refute SignIn.allowed?(sso, ["x"], ["alice"])
      refute SignIn.allowed?(admin(), ["ops"], nil), "the built-in admin has no groups"
      assert SignIn.allowed?(admin(), ["ops"], ["admin"])
      assert SignIn.allowed?(admin(), nil, nil)

      token = SignIn.token(admin())
      denied = check(conn, cookie: token, query: "?groups=ops")
      assert denied.status == 403 and denied.resp_body =~ "admin may not open this app"
      assert get_resp_header(denied, "remote-user") == []

      ok = check(conn, cookie: token, query: "?groups=ops&users=Admin")
      assert ok.status == 200
      assert get_resp_header(ok, "remote-groups") == [], "no groups: no header"
    end

    test "no admin password: 503", %{conn: conn} do
      Application.put_env(:envex, Envex.Auth, password_hash: nil)
      assert check(conn, cookie: "x").status == 503
    end
  end

  describe "console login with rd" do
    test "signing in sets the domain cookie and returns to the app", %{conn: conn} do
      rd = "https://app.example.test/page?x=1"
      page = conn |> get("/login?rd=" <> URI.encode_www_form(rd)) |> html_response(200)
      assert page =~ "Sign in to continue"
      assert page =~ "app.example.test"

      conn =
        conn
        |> client()
        |> put_req_header("x-forwarded-proto", "https")
        |> post("/login", %{
          "login" => %{"username" => "admin", "password" => @password, "rd" => rd}
        })

      assert redirected_to(conn) == rd
      cookie = conn.resp_cookies["envex_signin"]
      assert cookie.domain == "example.test" and cookie.http_only and cookie.secure
      assert {:ok, %Envex.Auth.User{name: "admin"}} = SignIn.verify(cookie.value)
    end

    test "rd elsewhere is ignored", %{conn: conn} do
      conn =
        conn
        |> client()
        |> post("/login", %{
          "login" => %{
            "username" => "admin",
            "password" => @password,
            "rd" => "https://evil.com/"
          }
        })

      assert redirected_to(conn) == "/"
    end

    test "already signed in: renews the cookie and goes straight back", %{conn: conn} do
      rd = "https://app.example.test/"

      conn =
        conn
        |> client()
        |> post("/login", %{"login" => %{"username" => "admin", "password" => @password}})

      conn = conn |> recycle() |> get("/login?rd=" <> URI.encode_www_form(rd))
      assert redirected_to(conn) == rd
      assert conn.resp_cookies["envex_signin"].value
    end

    test "sign-out removes the cookie", %{conn: conn} do
      conn =
        conn
        |> client()
        |> post("/login", %{"login" => %{"username" => "admin", "password" => @password}})
        |> recycle()
        |> delete("/logout")

      assert conn.resp_cookies["envex_signin"].max_age == 0
    end
  end
end
