defmodule Envex.OIDCTest do
  # Application env and the provider cache are global: not async.
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Envex.{Auth, OIDC, SignIn}

  @issuer "https://idp.test"
  @secret "client secret with spaces&symbols"

  setup do
    prev = {Application.get_env(:envex, Auth), Application.get_env(:envex, OIDC)}
    Application.put_env(:envex, Auth, password_hash: nil)
    configure()
    OIDC.forget_cache()

    on_exit(fn ->
      Application.put_env(:envex, Auth, elem(prev, 0) || [])
      Application.put_env(:envex, OIDC, elem(prev, 1) || [])
      OIDC.forget_cache()
    end)

    key = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.merge(%{"kid" => "k1", "use" => "sig"})
    %{key: key}
  end

  defp configure(extra \\ []) do
    Application.put_env(
      :envex,
      OIDC,
      Keyword.merge(
        [
          issuer: @issuer,
          client_id: "envex",
          client_secret: @secret,
          roles: "ops=operator, admins=admin ,staff=viewer, bad=root",
          name: "Test IdP",
          req_options: [plug: {Req.Test, __MODULE__}]
        ],
        extra
      )
    )
  end

  # A provider: discovery, keys, token (checks PKCE and the client secret)
  # and userinfo (the groups). It runs in the test process, and reads the
  # flow the console started (`start/2`) when the token is asked for.
  defp provider(key, opts \\ []) do
    groups = Keyword.get(opts, :groups, ["staff", "ops"])
    extra = Keyword.get(opts, :claims, %{})
    {_, public} = JOSE.JWK.to_public_map(key)

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/.well-known/openid-configuration" ->
          Req.Test.json(conn, %{
            "issuer" => @issuer,
            "authorization_endpoint" => @issuer <> "/authorize",
            "token_endpoint" => @issuer <> "/token",
            "userinfo_endpoint" => @issuer <> "/userinfo",
            "jwks_uri" => @issuer <> "/jwks"
          })

        "/jwks" ->
          conn
          |> Plug.Conn.put_resp_content_type("application/jwk-set+json")
          |> Plug.Conn.send_resp(200, Jason.encode!(%{"keys" => [public]}))

        "/token" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          form = URI.decode_query(body)
          ["Basic " <> basic] = Plug.Conn.get_req_header(conn, "authorization")
          [id, secret] = basic |> Base.decode64!() |> String.split(":")

          cond do
            URI.decode_www_form(id) != "envex" or URI.decode_www_form(secret) != @secret ->
              conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => "invalid_client"})

            OIDC.challenge(form["code_verifier"]) != Process.get(:flow)["code_challenge"] ->
              conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "invalid_grant"})

            true ->
              claims = claims(Process.get(:flow)["nonce"], extra)
              Req.Test.json(conn, %{"id_token" => sign(key, claims), "access_token" => "at-1"})
          end

        "/userinfo" ->
          ["Bearer at-1"] = Plug.Conn.get_req_header(conn, "authorization")

          Req.Test.json(conn, %{
            "sub" => "u-123",
            "preferred_username" => "alice",
            "groups" => groups
          })
      end
    end)
  end

  defp sign(key, claims) do
    {_, token} =
      JOSE.JWT.sign(key, %{"alg" => "RS256", "kid" => "k1"}, claims) |> JOSE.JWS.compact()

    token
  end

  defp claims(nonce, extra \\ %{}) do
    now = System.system_time(:second)

    Map.merge(
      %{
        "iss" => @issuer,
        "aud" => "envex",
        "sub" => "u-123",
        "exp" => now + 300,
        "iat" => now,
        "nonce" => nonce
      },
      extra
    )
  end

  # Step 1 through the console: where it sends the browser.
  defp start(conn, query \\ "") do
    conn = get(conn, "/auth/oidc" <> query)
    url = URI.parse(redirected_to(conn, 302))
    q = URI.decode_query(url.query)
    Process.put(:flow, q)
    {conn, url, q}
  end

  test "group → role mapping" do
    assert OIDC.roles() == %{"ops" => :operator, "admins" => :admin, "staff" => :viewer}
    assert OIDC.role_for(["staff", "ops"]) == :operator
    assert OIDC.role_for(["x", "admins", "staff"]) == :admin
    assert OIDC.role_for(["x"]) == nil
    assert OIDC.parse_roles(nil) == %{}
    assert OIDC.enabled?()

    configure(roles: "nobody=root")
    refute OIDC.enabled?(), "no valid mapping: off"
  end

  test "signs in with code + PKCE; the role comes from the groups", %{conn: conn, key: key} do
    provider(key)
    login = conn |> get(~p"/login") |> html_response(200)
    assert login =~ "Sign in with Test IdP"
    refute login =~ ~s(id="login-form"), "no password accounts: no password form"

    {conn, url, q} = start(conn, "?return_to=/routes")
    assert url.host == "idp.test" and url.path == "/authorize"
    assert q["code_challenge_method"] == "S256" and q["client_id"] == "envex"
    assert q["redirect_uri"] == SignIn.console_url() <> "/auth/oidc/callback"

    cb = get(recycle(conn), "/auth/oidc/callback", code: "c1", state: q["state"])
    assert redirected_to(cb) == "/routes"
    assert cb.resp_cookies[SignIn.cookie_name()]

    {:ok, _view, html} = live(recycle(cb), ~p"/routes")
    assert html =~ "alice"

    {:ok, user} = Auth.current_user(get_session(cb))
    assert %{id: "oidc:u-123", role: :operator, source: :oidc} = user
    assert user.groups == ["staff", "ops"]
    assert {:ok, %{role: :operator}} = SignIn.verify(SignIn.token(user))

    # The mapping changes: the role follows at once; no group left: out.
    configure(roles: "staff=admin")
    assert {:ok, %{role: :admin}} = Auth.recheck(user)
    configure(roles: "other=admin")
    assert Auth.recheck(user) == :error

    # Sessions are shorter than for passwords.
    configure()
    later = System.system_time(:second) + OIDC.session_max_age_s() + 1
    refute Auth.valid_session?(Auth.session(user), later)
    # Another client: old sessions don't count.
    configure(client_id: "other")
    assert Auth.recheck(user) == :error
  end

  test "a user in no mapped group is refused", %{conn: conn, key: key} do
    provider(key, groups: ["guests"])
    {conn, _url, q} = start(conn)
    conn = get(recycle(conn), "/auth/oidc/callback", code: "c1", state: q["state"])
    assert html_response(conn, 403) =~ "alice isn&#39;t in a group that may use envex"
    refute get_session(conn, "uid")
  end

  test "a forged or replayed callback is refused", %{conn: conn, key: key} do
    provider(key)
    {conn, _url, q} = start(conn)

    conn2 = get(recycle(conn), "/auth/oidc/callback", code: "c1", state: "other")
    assert html_response(conn2, 401) =~ "expired or came from elsewhere"

    # The flow is used up by the first callback.
    conn3 = get(recycle(conn2), "/auth/oidc/callback", code: "c1", state: q["state"])
    assert html_response(conn3, 401) =~ "expired or came from elsewhere"

    # The provider's own error.
    {conn, _url, q} = start(build_conn())

    conn =
      get(recycle(conn), "/auth/oidc/callback",
        error: "access_denied",
        error_description: "User said no",
        state: q["state"]
      )

    assert html_response(conn, 401) =~ "User said no"
  end

  test "ID token checks", %{key: key} do
    provider(key)
    {:ok, meta} = OIDC.metadata()
    ok = claims("n1")

    assert {:ok, _} = OIDC.verify_id_token(meta, sign(key, ok), "n1")

    for {bad, msg} <- [
          {%{"nonce" => "n2"}, "expired or came from elsewhere"},
          {%{"iss" => "https://evil.test"}, "another issuer"},
          {%{"aud" => "someone-else"}, "another client"},
          {%{"aud" => ["envex", "x"], "azp" => "x"}, "another client"},
          {%{"exp" => System.system_time(:second) - 120}, "expired"}
        ] do
      assert {:error, m} = OIDC.verify_id_token(meta, sign(key, Map.merge(ok, bad)), "n1")
      assert m =~ msg
    end

    # Signed by another key with the same kid.
    other = JOSE.JWK.generate_key({:rsa, 2048})
    assert {:error, m} = OIDC.verify_id_token(meta, sign(other, ok), "n1")
    assert m =~ "bad signature"

    # HS256 (a shared secret) is never accepted.
    hs = JOSE.JWK.from_oct("secret")
    {_, token} = JOSE.JWT.sign(hs, %{"alg" => "HS256"}, ok) |> JOSE.JWS.compact()
    assert {:error, m} = OIDC.verify_id_token(meta, token, "n1")
    assert m =~ "algorithm"

    assert {:error, _} = OIDC.verify_id_token(meta, "not.a.jwt", "n1")
  end

  test "a provider that can't be reached shows a message", %{conn: conn} do
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 503, "down"))
    conn = get(conn, "/auth/oidc")
    assert html_response(conn, 502) =~ "Could not reach the sign-in provider"
  end
end
