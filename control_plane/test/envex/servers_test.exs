defmodule Envex.ServersTest do
  use ExUnit.Case, async: true

  alias Envex.{Compiler, Workload}

  defp w(name, labels, at) do
    %Workload{
      provider: :docker,
      id: name <> "-id",
      name: name,
      labels: Map.merge(%{"edge.enable" => "true", "edge.port" => "80"}, labels),
      networks: %{"envex_edge" => "10.0.0.1"},
      created_at: at
    }
  end

  test "routes carry their servers; bad names are refused" do
    %{snapshot: s} =
      Compiler.compile([
        w(
          "a",
          %{"edge.host" => "a.test", "edge.servers" => "main, eu-2"},
          ~U[2026-01-01 00:00:00Z]
        )
      ])

    assert [%{servers: ["main", "eu-2"]}] = s.routes

    %{snapshot: s, diagnostics: d} =
      Compiler.compile([
        w("b", %{"edge.host" => "b.test", "edge.servers" => "Main"}, ~U[2026-01-01 00:00:00Z])
      ])

    assert s.routes == []
    assert Enum.any?(d, &(&1.message =~ "not a server name"))
  end

  test "the same host on different servers doesn't conflict; on shared ones it does" do
    t1 = ~U[2026-01-01 00:00:00Z]
    t2 = ~U[2026-01-02 00:00:00Z]

    %{snapshot: s, diagnostics: d} =
      Compiler.compile([
        w("on-main", %{"edge.host" => "x.test", "edge.servers" => "main"}, t1),
        w("on-b", %{"edge.host" => "x.test", "edge.servers" => "b"}, t2)
      ])

    assert Enum.map(s.routes, & &1.servers) |> Enum.sort() == [["b"], ["main"]]
    refute Enum.any?(d, &(&1.code == :route_conflict))

    # A route for every server and one naming a server: both kept (the named
    # one wins on its server; see xds_server's views). Two for every server
    # still conflict.
    %{snapshot: s, diagnostics: d} =
      Compiler.compile([
        w("on-main", %{"edge.host" => "x.test", "edge.servers" => "main"}, t1),
        w("everywhere", %{"edge.host" => "x.test"}, t2)
      ])

    assert Enum.map(s.routes, & &1.servers) |> Enum.sort() == [[], ["main"]]
    refute Enum.any?(d, &(&1.code == :route_conflict))

    %{diagnostics: d} =
      Compiler.compile([
        w("one", %{"edge.host" => "x.test"}, t1),
        w("two", %{"edge.host" => "x.test"}, t2)
      ])

    assert Enum.any?(d, &(&1.code == :route_conflict))
  end

  test "TCP routes, route files and Connector blocks set servers too" do
    {[spec], []} =
      Envex.Labels.Tcp.parse(%{"edge.tcp.db.port" => "3307", "edge.tcp.db.servers" => "eu-2"})

    assert spec.servers == ["eu-2"]

    yaml = """
    routes:
      shop:
        host: shop.test
        backends: [10.0.0.5:80]
        servers: [main, eu-2]
    """

    {[r], [], []} = Envex.Providers.File.Parser.parse([{"s.yaml", yaml}])
    assert r.options["servers"] == "main,eu-2"

    doc = %{
      "nodes" => [
        %{
          "id" => "d",
          "type" => "domain",
          "data" => %{"hosts" => "a.test", "servers" => "main, eu-2"}
        },
        %{"id" => "c", "type" => "container", "data" => %{"container" => "x", "port" => 80}}
      ],
      "edges" => [%{"id" => "d-c", "source" => "d", "target" => "c"}]
    }

    {[route], []} = Envex.Connector.Graph.compile(doc)
    assert route.options["servers"] == "main,eu-2"

    # Without a running bridge: no servers known, no crash.
    assert is_list(Envex.Servers.connected())
  end

  test "envex's own networks are refused as backends, except for routes served only elsewhere" do
    denied? = fn ip -> ip == "172.21.0.3" end

    route = fn servers ->
      %{
        name: "r",
        file: "f.yaml",
        backends: [%{host: "172.21.0.3", port: 80, tls: false}],
        options: Map.merge(%{"host" => "r.test"}, servers)
      }
    end

    addresses = %{}

    assert [_] = Envex.Providers.File.Parser.denied([route.(%{})], addresses, denied?)

    assert [_] =
             Envex.Providers.File.Parser.denied(
               [route.(%{"servers" => "main,eu-2"})],
               addresses,
               denied?
             )

    assert [] =
             Envex.Providers.File.Parser.denied(
               [route.(%{"servers" => "eu-2"})],
               addresses,
               denied?
             )
  end

  test "a remote server's containers: served there only, never merged with same-named ones" do
    json = fn id ->
      Jason.encode!(%{
        "Id" => id,
        "Name" => "/shop-web-1",
        "Created" => 1_765_000_000,
        "Config" => %{
          "Labels" => %{
            "edge.enable" => "true",
            "edge.host" => "shop.test",
            "com.docker.compose.project" => "shop",
            "com.docker.compose.service" => "web"
          },
          "ExposedPorts" => %{"80/tcp" => %{}}
        },
        "State" => %{"Running" => true},
        "NetworkSettings" => %{"Networks" => %{"envex_edge" => %{"IPAddress" => "172.20.0.5"}}}
      })
    end

    remote = Envex.Providers.Remote.workload("eu-2", json.("abc"))
    assert %{provider: :remote, server: "eu-2", name: "eu-2/shop-web-1"} = remote
    assert remote.created_at == DateTime.from_unix!(1_765_000_000)

    assert Envex.Providers.Remote.workload("eu-2", ~s({"Id":"x","State":{"Running":false}})) ==
             nil

    assert Envex.Providers.Remote.workload("eu-2", "not json") == nil

    # The same compose project here: a separate service and route.
    local = %{remote | provider: :docker, server: nil, id: "local", name: "shop-web-1"}

    local = %{
      local
      | networks: %{"envex_edge" => "10.0.0.7"},
        labels: Map.put(local.labels, "edge.host", "shop-main.test")
    }

    %{snapshot: s} = Compiler.compile([local, remote])
    by_name = Map.new(s.routes, &{&1.name, &1.servers})
    assert by_name == %{"shop-web" => [], "eu-2--shop-web" => ["eu-2"]}
    assert Enum.map(s.services, & &1.name) |> Enum.sort() == ["eu-2--shop-web", "shop-web"]
  end

  test "overview: this server first, statuses, routes served" do
    node = fn cluster, status ->
      %{cluster: cluster, status: status, node_id: cluster <> "-1", version: "1.40", types: []}
    end

    routes = [%{servers: []}, %{servers: ["eu-2"]}, %{servers: ["ghost"]}]
    remote = [%{name: "eu-2", issued_at: "2026-12-06T00:00:00Z"}]
    reports = %{"eu-2" => %{containers: 3, at: ~U[2026-12-06 00:00:00Z]}}

    rows =
      Envex.Servers.overview(
        [node.("main", :ok), node.("eu-2", :nack), node.("rogue", :ok)],
        remote,
        reports,
        routes,
        "main"
      )

    assert Enum.map(rows, &{&1.name, &1.status}) ==
             [{"main", :ok}, {"eu-2", :nack}, {"ghost", :offline}, {"rogue", :unknown}]

    eu = Enum.find(rows, &(&1.name == "eu-2"))
    assert {eu.routes, eu.own_routes, eu.agent.containers} == {2, 1, 3}
  end

  test "a Wasm route goes only to servers that have its module" do
    at = ~U[2026-01-01 00:00:00Z]

    labels = %{
      "edge.host" => "w.test",
      "edge.middleware.greet.wasm" => "add_header.wasm",
      "edge.middlewares" => "greet"
    }

    compile = fn remote, extra ->
      Compiler.compile([w("app", Map.merge(labels, extra), at)],
        wasm_modules: ["add_header.wasm"],
        wasm_remote: remote,
        local_server: "main"
      )
    end

    # Every server has it: still a route for every server.
    %{snapshot: %{routes: [r]}} = compile.(%{"eu-2" => ["add_header.wasm"]}, %{})
    assert r.servers == []

    # eu-2 doesn't: only main serves it (eu-2's Envoy would refuse the update).
    %{snapshot: %{routes: [r]}} = compile.(%{"eu-2" => []}, %{})
    assert r.servers == ["main"]

    # Named servers are narrowed the same way; none left: held back.
    %{snapshot: %{routes: [r]}} =
      compile.(%{"eu-2" => [], "eu-3" => ["add_header.wasm"]}, %{"edge.servers" => "eu-2,eu-3"})

    assert r.servers == ["eu-3"]

    %{snapshot: %{routes: []}, diagnostics: d} =
      compile.(%{"eu-2" => []}, %{"edge.servers" => "eu-2"})

    assert Enum.any?(d, &(&1.message =~ "module add_header.wasm is not in deploy/wasm"))
  end
end
