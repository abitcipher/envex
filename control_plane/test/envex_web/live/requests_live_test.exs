defmodule EnvexWeb.RequestsLiveTest do
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  defp sample(i, status, path) do
    %{
      id: "s#{i}",
      at: 1_765_000_000_000 + i,
      node: "edge",
      route: "web",
      service: "app",
      method: "GET",
      host: "app.example.com",
      path: path,
      status: status,
      duration_ms: 12,
      client: "203.0.113.9",
      upstream: "172.18.0.5:80",
      flags: if(status >= 500, do: "UF", else: ""),
      protocol: "HTTP/1.1"
    }
  end

  test "new requests appear live; filter and pause", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/requests")

    send(view.pid, {:requests, [sample(1, 200, "/ok"), sample(2, 503, "/broken")]})
    html = render(view)
    assert html =~ "/ok" and html =~ "/broken" and html =~ "UF"

    view |> form("#request-filter", f: %{q: "", status: "5"}) |> render_change()
    send(view.pid, {:requests, [sample(3, 204, "/also-ok"), sample(4, 500, "/also-broken")]})
    html = render(view)
    assert html =~ "/also-broken"
    refute html =~ "/also-ok"

    view |> element("#pause") |> render_click()
    send(view.pid, {:requests, [sample(5, 502, "/while-paused")]})
    html = render(view)
    refute html =~ "/while-paused"
    assert html =~ "1 new request not shown"
  end
end
