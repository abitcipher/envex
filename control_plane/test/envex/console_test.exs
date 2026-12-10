defmodule Envex.ConsoleTest do
  use ExUnit.Case, async: true

  import Envex.IRFixtures
  alias Envex.Console

  defp state(opts \\ []) do
    %{
      plan: %{
        generation: 1,
        fingerprint: "f",
        snapshot: Keyword.get(opts, :snapshot, demo()),
        diagnostics: Keyword.get(opts, :diagnostics, []),
        compiled_at: nil,
        waiting_for: []
      },
      bridge: %{
        connected: Keyword.get(opts, :connected, true),
        server: nil,
        applied: nil,
        last_error: nil,
        nodes: Keyword.get(opts, :nodes, []),
        events: [],
        target: nil,
        desired_generation: 1
      },
      workloads: [],
      envoy: %{}
    }
  end

  defp node_status(types) do
    %{
      node: %{
        id: "edge-1",
        cluster: "edge",
        envoy_version: "1.40",
        peer_address: "10.0.0.9:1",
        stream_id: "s1"
      },
      connected_at: 0,
      types:
        Map.new(types, fn {t, acked, pending, nacked} ->
          {t,
           %{
             acked_version: acked,
             pending_version: pending,
             nacked_version: nacked,
             last_error: "bad"
           }}
        end)
    }
  end

  test "health reflects the worst condition" do
    assert {:error, "xds_server unreachable"} = Console.health(state(connected: false))
    assert {:warning, "no Envoy connected"} = Console.health(state())

    ok = node_status([{"CDS", "a", "", ""}, {"LDS", "b", "", ""}])
    assert {:ok, _} = Console.health(state(nodes: [ok]))

    nack = node_status([{"CDS", "a", "", "c"}])
    assert {:error, _} = Console.health(state(nodes: [nack]))
    assert [%{status: :nack, types: types}] = Console.nodes(state(nodes: [nack]))
    assert %{type: "CDS", status: :nack} = Enum.find(types, &(&1.type == "CDS"))
  end

  test "counts and routes" do
    c = Console.counts(state())
    assert %{routes: 3, services: 2, endpoints: 3, hosts: 2} = c

    routes = Console.routes(state())
    api = Enum.find(routes, &(&1.name == "api"))
    assert %{path: "/api", serving: 1, endpoints: 1, strip_prefix: true, id: "route-api"} = api
    assert Enum.find(routes, &(&1.name == "health")).path == "= /healthz"
  end

  test "topology links hosts → routes → services → endpoints" do
    %{nodes: nodes, links: links} = Console.topology(state())
    ids = MapSet.new(nodes, & &1.id)

    assert Enum.all?(links, &(MapSet.member?(ids, &1.from) and MapSet.member?(ids, &1.to)))
    assert Enum.count(nodes, &(&1.layer == 3)) == 3
    assert %{from: "r:api", to: "s:api"} in links

    # Every node links to the page that explains it.
    assert Enum.all?(nodes, &is_binary(&1.href))
    assert Enum.find(nodes, &(&1.id == "s:api")).href == "/services#service-api"
    assert Enum.find(nodes, &(&1.id == "h:app.test")).href == "/routes?q=app.test"
  end

  test "an empty plan renders without crashing" do
    s = state(snapshot: nil)
    assert Console.routes(s) == []
    assert Console.topology(s) == %{nodes: [], links: []}
  end

  test "compare_resources classifies intended vs actual" do
    i = %{{"CDS", "a"} => "1", {"CDS", "b"} => "1", {"CDS", "c"} => "1"}
    a = %{{"CDS", "a"} => "1", {"CDS", "b"} => "2", {"CDS", "d"} => "1"}
    statuses = Console.compare_resources(i, a) |> Map.new(&{&1.name, &1.status})
    assert statuses == %{"a" => :same, "b" => :differs, "c" => :missing, "d" => :extra}
  end

  test "canonical_json sorts keys and drops @type" do
    assert Console.canonical_json(%{"b" => 1, "@type" => "x", "a" => %{"z" => 1, "y" => 2}}) ==
             ~s({\n  "a": {\n    "y": 2,\n    "z": 1\n  },\n  "b": 1\n})
  end

  test "normalized JSON ignores proto defaults and int64-as-string" do
    intended = %{"lb_endpoints" => [%{"endpoint" => %{"port" => 80}}], "retry" => %{"max" => 3}}

    actual = %{
      "@type" => "type.googleapis.com/x",
      "lb_endpoints" => [
        %{
          "endpoint" => %{"port" => 80, "health_check_config" => %{}},
          "load_balancing_weight" => 0
        }
      ],
      "retry" => %{"max" => "3"},
      "policy" => %{"overprovisioning_factor" => 140}
    }

    assert Console.canonical_json(intended, normalize: true) ==
             Console.canonical_json(actual, normalize: true)

    refute Console.canonical_json(intended, normalize: true) ==
             Console.canonical_json(%{actual | "retry" => %{"max" => "4"}}, normalize: true)
  end
end
