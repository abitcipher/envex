defmodule Envex.Connector.ImportTest do
  use ExUnit.Case, async: true

  alias Envex.Connector.{Graph, Import}
  alias Envex.Workload

  defp w(name, labels, opts) do
    %Workload{
      provider: :docker,
      id: name <> "-id",
      name: name,
      labels: Map.put(labels, "edge.enable", "true"),
      networks: %{"envex_edge" => "10.0.0.1"},
      exposed_ports: [80],
      created_at: Keyword.get(opts, :at, ~U[2026-01-01 00:00:00Z]),
      group_hint: Keyword.get(opts, :group),
      server: Keyword.get(opts, :server)
    }
  end

  @empty %{"nodes" => [], "edges" => []}

  # Import, compile the document back, compare with what was declared.
  defp round_trip(labels) do
    ws = [w("shop-web-1", labels, group: "shop-web")]
    {:ok, src} = Import.source("shop-web", ws, [])
    {:ok, doc, skipped} = Import.blocks(src, @empty)
    {[route], problems} = Graph.compile(doc)
    assert problems == [], inspect(problems)
    {route, skipped, doc}
  end

  test "a simple label route" do
    {route, [], doc} = round_trip(%{"edge.host" => "shop.test"})
    assert route.options["host"] == "shop.test"
    assert route.targets == [{:container, "shop-web", nil}]

    assert [%{"data" => %{"adopts" => "shop-web"}}] =
             Enum.filter(doc["nodes"], &(&1["type"] == "domain"))
  end

  test "mirror settings are listed as skipped (copies are drawn from the Service block)" do
    {route, skipped, _} =
      round_trip(%{
        "edge.host" => "shop.test",
        "edge.mirror" => "next",
        "edge.mirror.percent" => "5"
      })

    assert skipped == ["mirror", "mirror.percent"]
    refute Map.has_key?(route.options, "mirror")
  end

  test "every kind of option lands in a block and compiles back the same" do
    labels = %{
      "edge.host" => "a.test,b.test",
      "edge.tls" => "true",
      "edge.path" => "/api",
      "edge.strip_prefix" => "true",
      "edge.timeout" => "15s",
      "edge.port" => "8080",
      "edge.protocol" => "h2c",
      "edge.healthcheck.path" => "/health",
      "edge.ratelimit" => "10/s",
      "edge.cors.origins" => "https://app.test",
      "edge.headers.response.set.x-a" => "1",
      "edge.headers.request.remove" => "x-b",
      "edge.basicauth.users.ann" =>
        "$2y$05$abcdefghijklmnopqrstuv1234567890123456789012345678901",
      "edge.policies" => "baseline"
    }

    {route, [], doc} = round_trip(labels)
    expected = labels |> Map.new(fn {"edge." <> k, v} -> {k, v} end) |> Map.delete("port")

    for {k, v} <- expected do
      assert route.options[k] == v, "#{k}: #{inspect(route.options[k])} != #{inspect(v)}"
    end

    assert route.targets == [{:container, "shop-web", 8080}]
    assert route.name == "cx-shop-web-api"
    types = Enum.map(doc["nodes"], & &1["type"])
    assert types == ~w(domain path transform auth policy service container)
  end

  test "envex sign-in with group and user limits round-trips through an auth block" do
    labels = %{
      "edge.host" => "a.test",
      "edge.signin" => "envex",
      "edge.signin.groups" => "ops,devs",
      "edge.signin.users" => "alice"
    }

    {route, [], doc} = round_trip(labels)
    assert route.options["signin"] == "envex"
    assert route.options["signin.groups"] == "ops,devs"
    assert route.options["signin.users"] == "alice"

    assert [%{"data" => %{"kind" => "signin", "groups" => ["ops", "devs"], "users" => ["alice"]}}] =
             Enum.filter(doc["nodes"], &(&1["type"] == "auth"))
  end

  test "a redirect route ends in a redirect block" do
    {route, [], _} =
      round_trip(%{
        "edge.host" => "old.test",
        "edge.redirect" => "https://new.test",
        "edge.redirect.code" => "301"
      })

    assert route.options["redirect"] == "https://new.test"
    assert route.options["redirect.code"] == "301"
    assert route.targets == []
  end

  test "replicas are one container block (the compose service); options with no block are listed" do
    ws = [
      w("shop-web-2", %{"edge.host" => "s.test", "edge.weight" => "2"},
        group: "shop-web",
        at: ~U[2026-01-02 00:00:00Z]
      ),
      w("shop-web-1", %{"edge.host" => "s.test", "edge.weight" => "2"}, group: "shop-web")
    ]

    {:ok, src} = Import.source("shop-web", ws, [])
    assert src.targets == [{:container, "shop-web", nil}]
    assert {:ok, _, ["weight"]} = Import.blocks(src, @empty)
  end

  test "a route file route with backends" do
    file = [
      %{
        name: "legacy",
        file: "legacy.yaml",
        options: %{"host" => "legacy.test"},
        backends: [
          %{host: "10.1.2.3", port: 8080, tls: false},
          %{host: "b.test", port: 443, tls: true}
        ],
        containers: []
      }
    ]

    {:ok, src} = Import.source("legacy", [], file)
    assert src.from == "file legacy.yaml"
    {:ok, doc, []} = Import.blocks(src, @empty)
    {[route], []} = Graph.compile(doc)
    assert route.options["host"] == "legacy.test"
    assert length(route.targets) == 2
  end

  test "envex's own console route and routes on another network are never imported" do
    console =
      w(
        "envex-control_plane-1",
        %{
          "edge.host" => "console.test",
          "edge.service" => "envex-console",
          "edge.network" => "envex_mesh"
        },
        []
      )

    assert {:error, msg} = Import.source("envex-console", [console], [])
    assert msg =~ "own console"
    assert {:error, _} = Import.check("envex-console", [console], [])

    # Another network: the Connector's copy couldn't reach the container.
    mesh =
      w("db-admin-1", %{"edge.host" => "db.test", "edge.network" => "backend"}, group: "db-admin")

    assert {:error, msg} = Import.source("db-admin", [mesh], [])
    assert msg =~ "backend"

    file = [
      %{
        name: "nas",
        file: "nas.yaml",
        options: %{"host" => "nas.test", "network" => "lan"},
        backends: [],
        containers: ["nas"]
      }
    ]

    assert {:error, _} = Import.source("nas", [], file)

    ok = w("x-1", %{"edge.host" => "x.test"}, group: "x")
    assert Import.check("x", [ok], []) == :ok
  end

  test "importing twice, another server's route, an unknown route" do
    ws = [w("x-1", %{"edge.host" => "x.test"}, group: "x")]
    {:ok, src} = Import.source("x", ws, [])
    {:ok, doc, _} = Import.blocks(src, @empty)
    assert {:error, _} = Import.blocks(src, doc)

    remote = [w("y-1", %{"edge.host" => "y.test"}, group: "y", server: "lodocnet")]
    assert {:error, msg} = Import.source("lodocnet--y", remote, [])
    assert msg =~ "lodocnet"

    assert {:error, _} = Import.source("nope", ws, [])
  end

  test "new blocks go below the existing drawing, with unique ids" do
    ws = [
      w("x-1", %{"edge.host" => "x.test"}, group: "x"),
      w("z-1", %{"edge.host" => "z.test"}, group: "z")
    ]

    {:ok, sx} = Import.source("x", ws, [])
    {:ok, sz} = Import.source("z", ws, [])
    {:ok, doc, _} = Import.blocks(sx, @empty)
    {:ok, doc, _} = Import.blocks(sz, doc)

    ids = Enum.map(doc["nodes"], & &1["id"])
    assert ids == Enum.uniq(ids)
    ys = doc["nodes"] |> Enum.filter(&(&1["type"] == "domain")) |> Enum.map(& &1["position"]["y"])
    assert ys == [0, 160]
    assert {routes, []} = Graph.compile(doc)
    assert length(routes) == 2
  end

  test "method, header and query matches land in the path block and compile back the same" do
    labels = %{
      "edge.host" => "shop.test",
      "edge.match.method" => "POST",
      "edge.match.header.x-env" => "canary",
      "edge.match.header.user-agent.regex" => ".*Mobile.*",
      "edge.match.query.preview" => "1"
    }

    {route, [], doc} = round_trip(labels)

    [path] = Enum.filter(doc["nodes"], &(&1["type"] == "path"))

    assert path["data"] == %{
             "match" => "prefix",
             "value" => "/",
             "method" => "POST",
             "headers" => [
               %{"name" => "user-agent", "value" => ".*Mobile.*", "regex" => true},
               %{"name" => "x-env", "value" => "canary", "regex" => false}
             ],
             "query" => [%{"name" => "preview", "value" => "1", "regex" => false}]
           }

    refute Enum.any?(doc["nodes"], &(&1["type"] == "policy"))

    for {"edge." <> k, v} <- labels, do: assert(route.options[k] == v, k)
  end
end
