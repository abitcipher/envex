defmodule EnvexWeb.LocaleTest do
  use EnvexWeb.ConnCase

  import Phoenix.LiveViewTest

  test "English by default", %{conn: conn} do
    html = conn |> get("/") |> html_response(200)
    assert html =~ ~r/<html[^>]* lang="en"/
    assert html =~ "Overview"
  end

  test "the browser's language when none was chosen", %{conn: conn} do
    html =
      conn
      |> put_req_header("accept-language", "uk-UA,uk;q=0.9,en;q=0.5")
      |> get("/")
      |> html_response(200)

    assert html =~ ~r/<html[^>]* lang="uk"/
    assert html =~ "Огляд"
  end

  test "the chosen language (cookie) wins, also in the LiveView", %{conn: conn} do
    conn =
      conn
      |> put_req_header("accept-language", "uk")
      |> put_req_cookie("envex_locale", "zh_CN")

    assert conn |> get("/") |> html_response(200) =~ ~r/<html[^>]* lang="zh-CN"/

    {:ok, view, _} = live(conn, "/settings")
    assert has_element?(view, "nav a", "概览")
    assert has_element?(view, ~s(#pref-language option[value="zh_CN"][selected]))
  end

  test "the topology island gets its texts translated, placeholders kept", %{conn: conn} do
    html = conn |> put_req_cookie("envex_locale", "uk") |> get("/") |> html_response(200)
    [_, json] = Regex.run(~r/id="topology"[^>]*data-t="([^"]*)"/, html)
    texts = json |> unescape() |> Jason.decode!()

    assert texts["Services"] == "Сервіси"
    assert texts["%{from} → %{to}: no traffic in the last 10 s"] =~ "%{from} → %{to}"
    assert texts["Topology: %{parts}."] =~ "%{parts}"
  end

  defp unescape(s),
    do:
      s
      |> String.replace("&quot;", "\"")
      |> String.replace("&#39;", "'")
      |> String.replace("&amp;", "&")

  test "an unknown cookie value is ignored", %{conn: conn} do
    html = conn |> put_req_cookie("envex_locale", "../xx") |> get("/") |> html_response(200)
    assert html =~ ~r/<html[^>]* lang="en"/
  end

  test "choosing a language is saved by the browser (cookie set in app.js)", %{conn: conn} do
    {:ok, view, _} = live(conn, "/settings")

    view
    |> element("#settings-form")
    |> render_change(%{"_target" => ["prefs", "language"], "prefs" => %{"language" => "de"}})

    assert_push_event(view, "prefs:save", %{"language" => "de"})

    html =
      view
      |> element("#settings-form")
      |> render_change(%{"_target" => ["prefs", "language"], "prefs" => %{"language" => "xx"}})

    assert html =~ "allowed"
  end
end
