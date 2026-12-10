defmodule Envex.CompilerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Envex.{Compiler, Workload}
  alias Envex.Control.V1alpha1, as: IR

  defp w(name, labels, opts \\ []) do
    %Workload{
      provider: :docker,
      id: Keyword.get(opts, :id, name <> "-id"),
      name: name,
      labels: Map.put(labels, "edge.enable", "true"),
      networks:
        Keyword.get(opts, :networks, %{"envex_edge" => Keyword.get(opts, :ip, "10.0.0.1")}),
      exposed_ports: Keyword.get(opts, :ports, []),
      created_at: Keyword.get(opts, :at, ~U[2026-01-01 00:00:00Z]),
      health: Keyword.get(opts, :health, :none),
      state: Keyword.get(opts, :state, :running),
      group_hint: Keyword.get(opts, :group)
    }
  end

  defp codes(%{diagnostics: d}), do: Enum.map(d, & &1.code)

  test "replicas group into one service with sorted endpoints" do
    %{snapshot: s} =
      Compiler.compile([
        w("web-2", %{"edge.host" => "a.test", "edge.port" => "80"},
          ip: "10.0.0.9",
          group: "p-web"
        ),
        w("web-1", %{"edge.host" => "a.test", "edge.port" => "80"},
          ip: "10.0.0.2",
          group: "p-web"
        )
      ])

    assert [
             %IR.Service{
               name: "p-web",
               endpoints: [%{address: "10.0.0.2"}, %{address: "10.0.0.9"}]
             }
           ] = s.services

    assert [%IR.Route{name: "p-web", hosts: ["a.test"], service: "p-web"}] = s.routes
    assert [%IR.Entrypoint{name: "web", port: 8080}] = s.entrypoints
  end

  test "port is inferred from a single exposed port, otherwise diagnosed" do
    assert %{snapshot: %{services: [%{endpoints: [%{port: 80}]}]}} =
             Compiler.compile([w("a", %{"edge.host" => "a.test"}, ports: [80])])

    r = Compiler.compile([w("a", %{"edge.host" => "a.test"}, ports: [80, 443])])
    assert r.snapshot.services == []
    assert codes(r) == [:port_unknown]
  end

  test "containers not on the edge network are unreachable" do
    r =
      Compiler.compile([
        w("a", %{"edge.host" => "a.test", "edge.port" => "80"}, networks: %{"other" => "1.2.3.4"})
      ])

    assert r.snapshot.services == []
    assert [%{code: :unreachable, workload: "a", message: msg}] = r.diagnostics
    assert msg =~ "attached: other"

    r2 =
      Compiler.compile([
        w("a", %{"edge.host" => "a.test", "edge.port" => "80", "edge.network" => "other"},
          networks: %{"other" => "1.2.3.4"}
        )
      ])

    assert [%{endpoints: [%{address: "1.2.3.4"}]}] = r2.snapshot.services
  end

  test "not-ready containers are withheld; draining ones are marked DRAINING" do
    labels = %{"edge.host" => "a.test", "edge.port" => "80"}

    r =
      Compiler.compile([
        w("a", labels, ip: "10.0.0.1", health: :starting, group: "g"),
        w("b", labels, ip: "10.0.0.2", health: :unhealthy, group: "g"),
        w("c", labels, ip: "10.0.0.3", state: :draining, group: "g"),
        w("d", labels, ip: "10.0.0.4", health: :healthy, group: "g")
      ])

    assert [%{endpoints: eps}] = r.snapshot.services

    assert Enum.map(eps, &{&1.address, &1.health}) == [
             {"10.0.0.3", :ENDPOINT_HEALTH_DRAINING},
             {"10.0.0.4", :ENDPOINT_HEALTH_HEALTHY}
           ]

    assert codes(r) == [:not_ready, :not_ready]
  end

  test "named routes become separate services" do
    labels = %{
      "edge.routes.web.host" => "app.test",
      "edge.routes.web.port" => "4000",
      "edge.routes.admin.host" => "admin.test",
      "edge.routes.admin.port" => "4001"
    }

    %{snapshot: s} = Compiler.compile([w("app", labels, group: "p-app")])

    assert Enum.map(s.services, &{&1.name, hd(&1.endpoints).port}) == [
             {"p-app-admin", 4001},
             {"p-app-web", 4000}
           ]
  end

  test "host+path conflicts: priority wins, then age; losers drop only that host" do
    older =
      w("old", %{"edge.host" => "a.test,b.test", "edge.port" => "80"},
        group: "old",
        at: ~U[2026-01-01 00:00:00Z]
      )

    newer =
      w("new", %{"edge.host" => "a.test", "edge.port" => "80"},
        group: "new",
        at: ~U[2026-02-01 00:00:00Z],
        ip: "10.0.0.2"
      )

    r = Compiler.compile([newer, older])
    assert [%{name: "old", hosts: ["a.test", "b.test"]}] = r.snapshot.routes
    assert codes(r) == [:route_conflict, :route_dropped]

    vip =
      w("new", %{"edge.host" => "a.test", "edge.port" => "80", "edge.priority" => "10"},
        group: "new",
        ip: "10.0.0.2"
      )

    r = Compiler.compile([vip, older])

    assert Enum.map(r.snapshot.routes, &{&1.name, &1.hosts}) == [
             {"new", ["a.test"]},
             {"old", ["b.test"]}
           ]
  end

  test "edge.match.*: header, query and method matches; different matches don't conflict" do
    r =
      Compiler.compile([
        w(
          "canary",
          %{
            "edge.host" => "a.test",
            "edge.port" => "80",
            "edge.match.header.X-Env" => "canary",
            "edge.match.query.v.regex" => "[0-9]+",
            "edge.match.method" => "get"
          },
          group: "canary"
        ),
        w("web", %{"edge.host" => "a.test", "edge.port" => "80"}, group: "web", ip: "10.0.0.2")
      ])

    assert r.diagnostics == []
    canary = Enum.find(r.snapshot.routes, &(&1.name == "canary"))
    assert [%IR.ValueMatch{name: "x-env", value: "canary", regex: false}] = canary.headers
    assert [%IR.ValueMatch{name: "v", value: "[0-9]+", regex: true}] = canary.query
    assert canary.method == "GET"
    web = Enum.find(r.snapshot.routes, &(&1.name == "web"))
    assert web.headers == [] and web.method == ""
  end

  test "edge.match.*: invalid values are reported" do
    for {k, v} <- [
          {"edge.match.method", "FETCH"},
          {"edge.match.header.bad name", "x"},
          {"edge.match.query.v.regex", "("}
        ] do
      r = Compiler.compile([w("a", %{"edge.host" => "a.test", "edge.port" => "80", k => v})])
      assert :invalid_label in codes(r), "#{k}=#{v}"
      assert r.snapshot.routes == []
    end
  end

  test "same host on different paths is not a conflict" do
    r =
      Compiler.compile([
        w("api", %{"edge.host" => "a.test", "edge.port" => "80", "edge.path" => "/api"},
          group: "api"
        ),
        w("web", %{"edge.host" => "a.test", "edge.port" => "80"}, group: "web", ip: "10.0.0.2")
      ])

    assert length(r.snapshot.routes) == 2
    assert r.diagnostics == []
  end

  test "replica label mismatch: the oldest wins, with a warning" do
    r =
      Compiler.compile([
        w("b", %{"edge.host" => "b.test", "edge.port" => "80"},
          group: "g",
          at: ~U[2026-03-01 00:00:00Z],
          ip: "10.0.0.2"
        ),
        w("a", %{"edge.host" => "a.test", "edge.port" => "80"},
          group: "g",
          at: ~U[2026-01-01 00:00:00Z]
        )
      ])

    assert [%{hosts: ["a.test"]}] = r.snapshot.routes
    assert [%{code: :replica_mismatch, workload: "b"}] = r.diagnostics
  end

  test "unlabelled workloads are ignored" do
    plain = %{w("x", %{}) | labels: %{}}
    assert %{snapshot: %{services: [], routes: []}, diagnostics: []} = Compiler.compile([plain])
  end

  property "deterministic: input order never changes the snapshot or its fingerprint" do
    hosts = ~w(a.test b.test c.test)

    workload =
      gen all(
            # Wide id space: uniq_list_of gives up after 10 duplicates in a
            # row, which 50 possible ids made happen once in a while.
            n <- integer(1..5_000),
            host <- member_of(hosts),
            path <- member_of(["/", "/api", "/x"]),
            group <- member_of(~w(g1 g2 g3 g4)),
            prio <- integer(-2..2),
            health <- member_of([:none, :healthy, :starting])
          ) do
        w(
          "c#{n}",
          %{
            "edge.host" => host,
            "edge.path" => path,
            "edge.port" => "80",
            "edge.priority" => "#{prio}"
          },
          id: "id#{n}",
          ip: "10.0.#{div(n, 250)}.#{rem(n, 250)}",
          group: group,
          health: health,
          at: DateTime.add(~U[2026-01-01 00:00:00Z], n, :second)
        )
      end

    check all(
            ws <- uniq_list_of(workload, uniq_fun: & &1.id, max_length: 25),
            shuffled <- constant(Enum.shuffle(ws))
          ) do
      a = Compiler.compile(ws)
      b = Compiler.compile(shuffled)
      assert a.snapshot == b.snapshot
      assert Compiler.fingerprint(a.snapshot) == Compiler.fingerprint(b.snapshot)
    end
  end
end
