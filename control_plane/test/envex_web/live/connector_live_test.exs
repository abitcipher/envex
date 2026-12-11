defmodule EnvexWeb.ConnectorLiveTest do
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Envex.{Connector, Store, Workload}

  defp n(id, type, data),
    do: %{"id" => id, "type" => type, "data" => data, "position" => %{"x" => 0, "y" => 0}}

  defp doc_ok do
    %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "shop.test"}),
        n("c", "container", %{"container" => "web", "port" => 80})
      ],
      "edges" => [%{"id" => "e", "source" => "d", "target" => "c"}]
    }
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-cxlive-#{System.unique_integer([:positive])}")
    Store.forget(:connector)
    Store.forget(:docker)

    Store.put(%Workload{
      provider: :docker,
      id: "web-0123456789ab",
      name: "web",
      image: "nginx:1",
      labels: %{"com.docker.compose.project" => "shop"},
      networks: %{"shop_default" => "10.1.0.2"},
      exposed_ports: [80]
    })

    on_exit(fn ->
      Store.forget(:connector)
      Store.forget(:docker)
      File.rm_rf!(dir)
    end)

    start_supervised!({Connector, dir: dir, internal_subnets: [{{127, 0, 0, 0}, 8}]})
    :ok
  end

  test "the page carries the document, the palette and the wiring rules", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/connector")
    assert html =~ ~s(id="connector")
    assert html =~ ~s(phx-hook="Connector")
    [state] = Regex.run(~r/data-state="([^"]+)"/, html, capture: :all_but_first)
    state = state |> unescape() |> Jason.decode!()

    assert [%{"name" => "web", "project" => "shop", "on_edge" => false, "image" => "nginx:1"}] =
             state["palette"]

    assert html =~ "Connector"
  end

  test "draft, preview, apply, versions, restore", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/connector")

    render_hook(view, "draft", %{"doc" => doc_ok()})
    assert %{dirty: true} = Connector.draft()

    assert_push_event(view, "connector:state", %{
      nodes: %{"c" => %{container: %{matches: 1, on_edge: false}}}
    })

    # Off the edge network: held back, and the preview says why.
    render_hook(view, "preview", %{"doc" => doc_ok()})
    assert_reply(view, %{summary: "no routing change", problems: problems})
    assert Enum.any?(problems, &(&1 =~ "not attached to network"))

    Store.update(
      :docker,
      "web-0123456789ab",
      &%{&1 | networks: Map.put(&1.networks, "envex_edge", "10.9.0.2")}
    )

    render_hook(view, "preview", %{"doc" => doc_ok()})
    assert_reply(view, %{changes: changes, problems: []})
    assert "+ route cx-d" in changes

    render_hook(view, "apply", %{"doc" => doc_ok()})
    assert_reply(view, %{version: 1})
    assert %{version: 1, dirty: false} = Connector.draft()

    render_hook(view, "versions", %{})
    assert_reply(view, %{versions: [%{version: 1, routes: 1}]})

    render_hook(view, "restore", %{"version" => 1})
    assert_reply(view, %{doc: %{"nodes" => [_, _]}})
  end

  test "applying what takes working addresses offline needs those confirmed", %{conn: conn} do
    Store.update(
      :docker,
      "web-0123456789ab",
      &%{&1 | networks: Map.put(&1.networks, "envex_edge", "10.9.0.2")}
    )

    {:ok, view, _} = live(conn, ~p"/connector")
    render_hook(view, "apply", %{"doc" => doc_ok()})
    assert_reply(view, %{version: 1})

    # Removing the route: the preview lists the address, Apply refuses it
    # unconfirmed, and applies once exactly that was confirmed.
    empty = %{"nodes" => [], "edges" => []}
    render_hook(view, "preview", %{"doc" => empty})
    assert_reply(view, %{lost: ["shop.test/"]})

    render_hook(view, "apply", %{"doc" => empty})
    assert_reply(view, %{error: "These addresses would stop working" <> _, lost: ["shop.test/"]})
    assert %{version: 1} = Connector.applied()

    render_hook(view, "apply", %{"doc" => empty, "accept_lost" => ["other.test/"]})
    assert_reply(view, %{lost: ["shop.test/"]})

    render_hook(view, "apply", %{"doc" => empty, "accept_lost" => ["shop.test/"]})
    assert_reply(view, %{version: 2})
  end

  test "a stale editor gets the current draft instead of overwriting it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/connector")
    %{rev: r0} = Connector.draft()
    {:ok, _} = Connector.save_draft(doc_ok())

    render_hook(view, "draft", %{"doc" => %{"nodes" => [], "edges" => []}, "rev" => r0})
    assert_reply(view, %{conflict: true, doc: %{"nodes" => [_, _]}})
    assert %{doc: %{"nodes" => [_, _]}} = Connector.draft()
  end

  test "changes from another window are pushed to the editor", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/connector")
    {:ok, rev} = Connector.save_draft(doc_ok())
    assert_push_event(view, "connector:doc", %{rev: ^rev, doc: %{"nodes" => [_, _]}})
  end

  test "export gives the canvas as a route file", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/connector")
    render_hook(view, "export", %{"doc" => doc_ok()})
    assert_reply(view, %{yaml: yaml, filename: "connector-" <> _})
    assert yaml =~ ~s("container": ["web"])
  end

  test "container actions say when Docker changes are off; unknown actions are refused", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/connector")

    render_hook(view, "container_action", %{
      "id" => "web-0123456789ab",
      "action" => "restart",
      "name" => "web"
    })

    assert_reply(view, %{error: "Docker changes are not enabled" <> _})

    assert_raise FunctionClauseError, fn ->
      EnvexWeb.ConnectorLive.handle_event(
        "container_action",
        %{"id" => "x", "action" => "rm"},
        %Phoenix.LiveView.Socket{}
      )
    end
  end

  test "connect says when Docker changes are off", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/connector")
    html = render_hook(view, "connect", %{"ids" => ["web-0123456789ab"]})
    assert html =~ "Docker changes are not enabled"
  end

  defp unescape(s),
    do:
      s
      |> String.replace("&quot;", "\"")
      |> String.replace("&amp;", "&")
      |> String.replace("&#39;", "'")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
end
