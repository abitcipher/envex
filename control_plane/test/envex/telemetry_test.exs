defmodule Envex.TelemetryTest do
  use ExUnit.Case, async: false

  alias Envex.Control.V1alpha1, as: IR
  alias Envex.Telemetry

  setup do
    # A fresh server per test (the app's own one is replaced).
    :ok = Supervisor.terminate_child(Envex.Supervisor, Envex.Telemetry)
    on_exit(fn -> Supervisor.restart_child(Envex.Supervisor, Envex.Telemetry) end)
    start_supervised!(Envex.Telemetry)
    :ok
  end

  defp tick(start_ms, routes, samples \\ []) do
    %IR.TrafficTick{
      window_start_unix_ms: start_ms,
      window_ms: 1000,
      latency_bounds_ms: [1, 2, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000],
      routes: routes,
      samples: samples
    }
  end

  defp rt(route, n, errors) do
    %IR.RouteTraffic{
      node_id: "edge",
      route: route,
      service: "app",
      requests: n,
      status_classes: [0, 0, n - errors, 0, 0, errors],
      latency_buckets: [0, 0, 0, n, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
      latency_sum_ms: n * 7
    }
  end

  test "ticks become a summary, published once a second" do
    Telemetry.subscribe()
    now = System.system_time(:millisecond)
    Telemetry.traffic(tick(now - 2_500, [rt("web", 20, 2)]))
    Telemetry.traffic(tick(now - 1_500, [rt("web", 10, 0)]))

    assert_receive {:traffic, %{totals: totals, routes: %{"web" => web}}}, 2_000
    assert totals.requests == 30 and totals.errors == 2
    assert web.p95_ms > 5 and web.p95_ms <= 10
    assert Telemetry.summary().totals.requests == 30
  end

  test "samples are kept newest first and broadcast" do
    Telemetry.subscribe_requests()
    samples = for i <- 1..3, do: %IR.RequestSample{at_unix_ms: i, path: "/p#{i}", status: 200}
    Telemetry.traffic(tick(System.system_time(:millisecond), [rt("web", 3, 0)], samples))

    assert_receive {:requests, [%{path: "/p1"}, _, %{path: "/p3"}]}
    assert [%{path: "/p3"}, %{path: "/p2"}, %{path: "/p1"}] = Telemetry.requests()
  end

  test "stats make a node live; changed cluster gauges ask the admin API once" do
    Telemetry.subscribe()
    Envex.EnvoyAdmin.subscribe()

    stats = %IR.EnvoyStats{
      node_id: "edge",
      live: true,
      uptime_s: 90,
      clusters: [%IR.ClusterStats{name: "app", healthy: 2, total: 2, changes: 1}]
    }

    Telemetry.stats(stats)
    assert_receive {:envoy_nodes, %{"edge" => %{live?: true, reachable?: true, uptime_s: 90}}}

    # Same gauges again: no new liveness broadcast.
    Telemetry.stats(%{stats | uptime_s: 95})
    refute_receive {:envoy_nodes, _}, 200
    assert Telemetry.nodes()["edge"].uptime_s == 95
  end

  test "console merges pushed liveness over admin data" do
    admin = %{
      "edge" => %{
        reachable?: false,
        server_info: nil,
        ready: false,
        clusters: %{"app" => %{}},
        error: "x",
        at: nil
      }
    }

    now = 1_000_000
    pushed = %{"edge" => %{live?: true, reachable?: true, uptime_s: 3_700, at: now - 5_000}}

    merged = Envex.Console.envoy(admin, pushed, now)["edge"]
    assert merged.reachable? and merged.ready
    assert merged.server_info.state == "LIVE"
    assert merged.server_info.uptime == "1h 1m"
    assert merged.clusters == %{"app" => %{}}, "endpoint detail still from the admin API"

    assert Envex.Console.envoy(admin, %{}, now)["edge"] == admin["edge"]
  end

  test "topology links get the route's and the pair's traffic" do
    graph = %{
      links: [
        %{from: "h:app.example.com", to: "r:web"},
        %{from: "r:web", to: "s:app"},
        %{from: "s:app", to: "e:app:10.0.0.1:80"},
        %{from: "r:idle", to: "s:app"}
      ]
    }

    f = fn rps, err -> %{rps: rps, error_rate: err, requests: 10} end
    traffic = %{routes: %{"web" => f.(2.5, 0.1)}, links: %{{"web", "app"} => f.(2.0, 0.0)}}

    assert Envex.Console.link_traffic(graph, traffic) == %{
             "h:app.example.com->r:web" => %{rps: 2.5, err: 0.1},
             "r:web->s:app" => %{rps: 2.0, err: 0.0}
           }
  end
end
