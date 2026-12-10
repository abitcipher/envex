defmodule EnvexWeb.ServersLiveTest do
  # Uses the environment (ENVEX_DATA_DIR): not async.
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-servers-#{System.unique_integer([:positive])}")
    old = System.get_env("ENVEX_DATA_DIR")
    System.put_env("ENVEX_DATA_DIR", dir)

    on_exit(fn ->
      File.rm_rf!(dir)
      if old, do: System.put_env("ENVEX_DATA_DIR", old), else: System.delete_env("ENVEX_DATA_DIR")
    end)

    :ok
  end

  test "this server, adding one (kit downloaded once), revoking it", %{conn: conn} do
    {:ok, view, _} = live(conn, "/servers")
    assert has_element?(view, "#server-main")
    assert has_element?(view, ~s(nav a[aria-current=page][href="/servers"]))

    html = view |> form("#add-server-form", server: %{name: "Main"}) |> render_submit()
    assert html =~ "Can&#39;t add"

    view |> form("#add-server-form", server: %{name: "eu-2"}) |> render_submit()
    assert has_element?(view, "#server-eu-2")

    href =
      view
      |> element("#kit a")
      |> render()
      |> then(&Regex.run(~r/href="([^"]+)"/, &1))
      |> List.last()

    href = String.replace(href, "&amp;", "&")

    conn2 = get(conn, href)
    assert conn2.status == 200
    assert get_resp_header(conn2, "content-disposition") |> hd() =~ "envex-remote-eu-2.tar.gz"
    {:ok, files} = :erl_tar.extract({:binary, conn2.resp_body}, [:compressed, :memory])
    names = Enum.map(files, fn {n, _} -> to_string(n) end)
    assert "envex-remote/tls/tls.key" in names
    assert "envex-remote/install.sh" in names

    # One download only.
    assert get(conn, href) |> redirected_to() == "/servers"

    view |> element(~s(#server-eu-2 button[phx-click=revoke])) |> render_click()
    refute has_element?(view, ~s(#server-eu-2 button[phx-click=revoke]))
    assert Envex.Remote.servers() == []
  end
end
