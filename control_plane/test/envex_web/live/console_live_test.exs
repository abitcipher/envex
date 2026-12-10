defmodule EnvexWeb.ConsoleLiveTest do
  # The pages read live processes (Planner, Store, History). In tests, the
  # Bridge and EnvoyAdmin targets are absent, so this also checks that every
  # page degrades gracefully.
  use EnvexWeb.ConnCase

  import Phoenix.LiveViewTest

  for {path, heading} <- [
        {"/", "Overview"},
        {"/routes", "Routes"},
        {"/policies", "Policies"},
        {"/services", "Services"},
        {"/proxies", "Envoy proxies"},
        {"/certificates", "Certificates"},
        {"/requests", "Requests"},
        {"/timeline", "Timeline"},
        {"/inspector", "Inspector"},
        {"/tester", "Route tester"}
      ] do
    test "#{path} renders", %{conn: conn} do
      {:ok, view, html} = live(conn, unquote(path))
      assert html =~ unquote(heading)
      assert has_element?(view, "#health[role=status]")
      assert has_element?(view, ~s(nav a[aria-current=page]))
    end
  end

  test "the main menu: a toggle, and every page's name even as an icon", %{conn: conn} do
    {:ok, view, _} = live(conn, "/routes")
    assert has_element?(view, "#main-menu-toggle[aria-controls=main-menu][phx-hook]")
    # Collapsed it shows icons only: each link keeps its name (title, hidden label).
    assert has_element?(view, ~s(#main-menu a[href="/services"][title="Services"]))

    assert has_element?(view, ~s(#main-menu a[href="/services"] .ex-menu-label), "Services")
  end

  test "status bar says xds_server is unreachable without a bridge", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    assert view |> element("#health") |> render() =~ "xds_server unreachable"
  end

  test "route tester validates input", %{conn: conn} do
    {:ok, view, _} = live(conn, "/tester")
    html = view |> form("#probe-form", probe: %{host: "bad host!", path: "/"}) |> render_change()
    assert html =~ "Host must be a hostname"

    html =
      view |> form("#probe-form", probe: %{host: "app.test", path: "nope"}) |> render_change()

    assert html =~ "Path must start with /"
    assert has_element?(view, "#probe-send[disabled]")
  end

  test "route tester: method and headers", %{conn: conn} do
    {:ok, view, _} = live(conn, "/tester")

    probe =
      &(view
        |> form("#probe-form", probe: Map.merge(%{host: "app.test", path: "/"}, &1))
        |> render_change())

    assert probe.(%{headers: "no colon here"}) =~ "one “Name: value” per line"
    assert has_element?(view, "#probe-send[disabled]")

    probe.(%{method: "HEAD", headers: "x-canary: 1\nHost: ignored"})
    refute has_element?(view, "#probe-error")
    assert view |> element("#probe-send") |> render() =~ "Send HEAD through Envoy"
    refute has_element?(view, "#probe-send[disabled]")

    # Predicted only: never sent.
    probe.(%{method: "DELETE"})
    assert has_element?(view, "#probe-unsafe")
    assert has_element?(view, "#probe-send[disabled]")
  end

  test "timeline filters via patch", %{conn: conn} do
    {:ok, view, _} = live(conn, "/timeline")
    view |> element(~s(a[href="/timeline?only=problems"])) |> render_click()
    assert_patch(view, "/timeline?only=problems")
  end

  test "inspector tabs", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/inspector?tab=envoy")
    assert html =~ "Can&#39;t reach xds_server" or html =~ "Loading"
    {:ok, _view, html} = live(conn, "/inspector?tab=actual")
    assert html =~ "ENVOY_ADMIN_URLS"
  end

  test "JSON API", %{conn: conn} do
    body = conn |> get("/api/v1/status") |> json_response(200)
    assert %{"health" => %{"level" => "error"}, "counts" => %{"routes" => _}} = body

    for p <- ~w(routes services nodes timeline certificates),
        do: assert(conn |> get("/api/v1/#{p}") |> json_response(200))
  end

  test "overview defaults to the server's topology view", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    assert has_element?(view, ~s(#topology[phx-hook=Topology][data-mode=interactive]))
  end

  test "classic can be made the server default", %{conn: conn} do
    Application.put_env(:envex, :topology_mode, "classic")
    on_exit(fn -> Application.delete_env(:envex, :topology_mode) end)
    {:ok, view, _} = live(conn, "/")
    assert has_element?(view, ~s(#topology[data-mode=classic]))
  end

  test "routes?q= pre-fills the filter (topology deep links)", %{conn: conn} do
    {:ok, view, _} = live(conn, "/routes?q=api")
    assert has_element?(view, ~s(#route-filter-q[value=api]))
  end
end
