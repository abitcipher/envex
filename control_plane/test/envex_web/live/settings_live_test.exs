defmodule EnvexWeb.SettingsLiveTest do
  use EnvexWeb.ConnCase

  import Phoenix.LiveViewTest

  test "lists every setting, grouped", %{conn: conn} do
    {:ok, view, _} = live(conn, "/settings")

    for s <- Envex.Settings.all(), do: assert(has_element?(view, "#setting-#{s.key}"))
    # Auth off (loopback): nobody is signed in, so there is no account.
    for {g, _} <- Envex.Settings.groups(),
        g != "account",
        do: assert(has_element?(view, "#group-#{g}"))

    refute has_element?(view, "#group-account")
    assert has_element?(view, ~s(nav a[aria-current=page][href="/settings"]))
  end

  test "changing a preference saves it to the browser", %{conn: conn} do
    {:ok, view, _} = live(conn, "/settings")

    view
    |> element("#settings-form")
    |> render_change(%{
      "_target" => ["prefs", "topology_view"],
      "prefs" => %{"topology_view" => "classic"}
    })

    assert_push_event(view, "prefs:save", %{"topology_view" => "classic"})
    assert has_element?(view, "#pref-topology_view-classic[checked]")
    assert view |> element("#settings-status") |> render() =~ "Topology view"
  end

  test "invalid values are rejected", %{conn: conn} do
    {:ok, view, _} = live(conn, "/settings")

    html =
      view
      |> element("#settings-form")
      |> render_change(%{"_target" => ["prefs", "theme"], "prefs" => %{"theme" => "neon"}})

    assert html =~ "isn&#39;t allowed"
  end

  test "preferences from the browser decide the overview's topology view", %{conn: conn} do
    conn = put_connect_params(conn, %{"prefs" => %{"topology_view" => "classic"}})
    {:ok, view, _} = live(conn, "/")
    assert has_element?(view, ~s(#topology[data-mode=classic]))
    refute has_element?(view, "[data-topology-mode]")
    assert has_element?(view, ~s(#topology-panel a[href="/settings#group-topology"]))
  end

  test "reset restores defaults", %{conn: conn} do
    conn = put_connect_params(conn, %{"prefs" => %{"theme" => "dark"}})
    {:ok, view, _} = live(conn, "/settings")
    assert has_element?(view, "#pref-theme-dark[checked]")
    view |> element("#reset-prefs") |> render_click()
    assert_push_event(view, "prefs:reset", %{})
    assert has_element?(view, "#pref-theme-system[checked]")
  end
end
