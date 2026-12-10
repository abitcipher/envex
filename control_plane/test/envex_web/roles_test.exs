defmodule EnvexWeb.RolesTest do
  # Global users and application env: not async.
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Envex.{Auth, Users}

  @pw "a long user password"
  @viewer_msg "Your role can only view. Operators and admins can change this."
  @admin_msg "Only admins can do that."

  setup do
    prev = Application.get_env(:envex, Auth)
    admin_hash = hash("a long admin password")
    Application.put_env(:envex, Auth, username: "admin", password_hash: admin_hash)

    dir = Path.join(System.tmp_dir!(), "envex-roles-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Envex.Store.forget(:connector)
      File.rm_rf!(dir)
    end)

    start_supervised!({Envex.Connector, dir: dir, internal_subnets: [{{127, 0, 0, 0}, 8}]})

    for role <- ~w(viewer operator admin),
        do: {:ok, _} = Users.create("r-" <> role, role, @pw)

    on_exit(fn ->
      Application.put_env(:envex, Auth, username: "admin", password_hash: admin_hash)
      for u <- Users.list(), do: Users.delete(u.id)
      Application.put_env(:envex, Auth, prev || [])
    end)

    :ok
  end

  defp hash(pw) do
    key = {__MODULE__, pw}

    :persistent_term.get(key, nil) ||
      tap(Auth.hash_password(pw, 100_000), &:persistent_term.put(key, &1))
  end

  defp as(conn, role) do
    conn
    |> put_req_header(
      "x-forwarded-for",
      "192.0.2.#{System.unique_integer([:positive]) |> rem(250)}"
    )
    |> post(~p"/login", %{"login" => %{"username" => "r-" <> role, "password" => @pw}})
    |> recycle()
  end

  test "a viewer sees everything but can't change routing", %{conn: conn} do
    conn = as(conn, "viewer")

    for path <- ~w(/ /routes /connector /policies /requests /services /servers /proxies
                   /certificates /timeline /inspector /tester /settings),
        do: assert({:ok, _, _} = live(conn, path))

    {:ok, view, _} = live(conn, ~p"/routes")
    assert render_hook(view, "disable", %{"route" => "x", "off" => "true"}) =~ @viewer_msg

    {:ok, view, html} = live(conn, ~p"/connector")
    assert html =~ ~s(&quot;read_only&quot;:true)
    assert html =~ ~s(&quot;docker_actions&quot;:false)
    rev = Envex.Connector.draft().rev

    for {event, params} <- [
          {"draft", %{"doc" => %{}, "rev" => rev}},
          {"apply", %{"doc" => %{}}},
          {"import", %{"routes" => []}},
          {"restore", %{"version" => 1}},
          {"container_action", %{"id" => "x", "action" => "stop"}},
          {"logs", %{"id" => "x"}},
          {"connect", %{"ids" => []}}
        ] do
      assert render_hook(view, event, params) =~ @viewer_msg, event
    end

    assert Envex.Connector.draft().rev == rev, "nothing saved"

    {:ok, view, _} = live(conn, ~p"/servers")
    refute has_element?(view, "#add-server")
    assert render_hook(view, "add", %{"server" => %{"name" => "x"}}) =~ @admin_msg
  end

  test "an operator changes routing but not access or servers", %{conn: conn} do
    conn = as(conn, "operator")

    {:ok, view, html} = live(conn, ~p"/connector")
    assert html =~ ~s(&quot;read_only&quot;:false)
    refute render_hook(view, "versions", %{}) =~ @viewer_msg

    {:ok, view, _} = live(conn, ~p"/servers")
    refute has_element?(view, "#add-server")
    assert render_hook(view, "revoke", %{"name" => "x"}) =~ @admin_msg

    {:ok, view, _} = live(conn, ~p"/settings")
    refute has_element?(view, "#group-users")
    assert render_hook(view, "create_token", %{"token" => %{"name" => "t"}}) =~ @admin_msg
    assert Envex.Tokens.list() |> Enum.all?(&(&1.name != "t"))

    assert response(get(conn, ~p"/servers/kit/abc?name=x"), 403) =~ @admin_msg
  end

  test "an admin has every control", %{conn: conn} do
    conn = as(conn, "admin")

    {:ok, view, _} = live(conn, ~p"/servers")
    assert has_element?(view, "#add-server")

    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#group-users")
    assert has_element?(view, "#group-tokens")
    assert has_element?(view, "#sso")
  end
end
