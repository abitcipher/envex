defmodule Envex.ConnectorTest do
  use ExUnit.Case, async: false

  alias Envex.{Connector, Store, Workload}

  defp n(id, type, data),
    do: %{"id" => id, "type" => type, "data" => data, "position" => %{"x" => 0, "y" => 0}}

  defp e(s, t), do: %{"id" => "#{s}-#{t}", "source" => s, "target" => t}

  defp doc(host, target) do
    %{
      "nodes" => [
        n("d", "domain", %{"hosts" => host}),
        n("c", "container", %{"container" => target, "port" => 80})
      ],
      "edges" => [e("d", "c")],
      "viewport" => %{"x" => 0, "y" => 0, "zoom" => 1}
    }
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-connector-#{System.unique_integer([:positive])}")
    Store.forget(:connector)
    Store.forget(:docker)

    Store.put(%Workload{
      provider: :docker,
      id: "web-0123456789ab",
      name: "web",
      networks: %{"envex_edge" => "10.0.0.9"},
      exposed_ports: [80]
    })

    on_exit(fn ->
      Store.forget(:connector)
      Store.forget(:docker)
      File.rm_rf!(dir)
    end)

    start_supervised!({Connector, dir: dir, internal_subnets: [{{127, 0, 0, 0}, 8}]})
    {:ok, dir: dir}
  end

  defp routes do
    Envex.Planner.recompile()
    # recompile is a cast: wait until the Planner has handled it.
    _ = :sys.get_state(Envex.Planner)
    Envex.Planner.current().snapshot.routes
  end

  test "a service's copies: the route mirrors to the copy container" do
    Store.put(%Workload{
      provider: :docker,
      id: "next-0123456789ab",
      name: "next",
      networks: %{"envex_edge" => "10.0.0.10"},
      exposed_ports: [80]
    })

    doc = %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "shop.test"}),
        n("s", "service", %{"mirror_percent" => 50}),
        n("c", "container", %{"container" => "web", "port" => 80}),
        n("m", "container", %{"container" => "next", "port" => 80})
      ],
      "edges" => [
        e("d", "s"),
        e("s", "c"),
        %{"id" => "copy", "source" => "s", "target" => "m", "sourceHandle" => "mirror"}
      ],
      "viewport" => %{"x" => 0, "y" => 0, "zoom" => 1}
    }

    {:ok, _} = Connector.apply(doc)
    assert [route] = routes()
    assert [%{service: "cx-s-mirror", percent: 50}] = route.mirrors
    svc = Enum.find(Envex.Planner.current().snapshot.services, &(&1.name == "cx-s-mirror"))
    assert [%{address: "10.0.0.10", port: 80}] = svc.endpoints
  end

  test "draft, preview, apply, versions, restore", %{dir: dir} do
    assert %{doc: %{"nodes" => []}, version: 0, dirty: false} = Connector.draft()

    d1 = doc("shop.test", "web")
    {:ok, _} = Connector.save_draft(d1)
    assert %{doc: ^d1, dirty: true} = Connector.draft()
    assert Store.list() |> Enum.filter(&(&1.provider == :connector)) == []

    {:ok, changes, [], []} = Connector.preview(d1)
    assert Envex.SnapshotDiff.summary(changes) =~ "route"

    {:ok, 1} = Connector.apply(d1)
    assert %{version: 1, dirty: false} = Connector.draft()
    assert %{doc: ^d1, version: 1} = Connector.applied()
    assert [%{target: "web"}] = Enum.filter(Store.list(), &(&1.provider == :connector))
    assert Enum.any?(routes(), &(&1.hosts == ["shop.test"]))

    {:ok, 2} = Connector.apply(doc("shop2.test", "web"))
    assert [%{version: 2, routes: 1}, %{version: 1}] = Connector.versions()
    {:ok, ^d1} = Connector.restore(1)
    assert %{doc: ^d1, dirty: true} = Connector.draft()

    # Moving a block is layout, not a routing change.
    moved = put_in(d1, ["nodes", Access.at(0), "position"], %{"x" => 500, "y" => 9})
    {:ok, 3} = Connector.apply(d1)
    {:ok, _} = Connector.save_draft(moved)
    assert %{doc: ^moved, dirty: false} = Connector.draft()
    {:ok, ^d1} = Connector.restore(1)

    # An apply from elsewhere keeps the editor's unsaved draft.
    {:ok, 4} = Connector.apply(doc("shop3.test", "web"))
    assert %{doc: ^d1, dirty: true, version: 4} = Connector.draft()

    # Survives a restart: the applied version and the draft come back.
    stop_supervised!(Connector)
    start_supervised!({Connector, dir: dir, internal_subnets: [{{127, 0, 0, 0}, 8}]})
    assert %{version: 4, doc: ^d1, dirty: true} = Connector.draft()
  end

  test "problems are diagnostics; loopback externals are refused" do
    bad = %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "x.test"}),
        n("x", "external", %{"backend" => "127.0.0.1:9901"}),
        n("e", "domain", %{})
      ],
      "edges" => [e("d", "x")]
    }

    {:ok, _} = Connector.apply(bad)

    msgs =
      Store.diagnostics()
      |> Enum.filter(&(&1.code == :connector_invalid))
      |> Enum.map(&{&1.route, &1.message})

    assert {"e", "enter a domain"} in msgs

    assert Enum.any?(
             msgs,
             &match?({"x", "127.0.0.1:9901 (127.0.0.1) is on envex's own network" <> _}, &1)
           )

    assert Enum.filter(Store.list(), &(&1.provider == :connector)) == []
  end

  test "a save on top of a newer draft is refused; editors hear about every change" do
    Connector.subscribe()
    %{rev: r0} = Connector.draft()
    d = doc("a.test", "web")

    {:ok, r1} = Connector.save_draft(d, r0)
    assert r1 > r0
    assert_receive {:draft, ^r1, _}

    # An editor still on r0 (another window, or left open over a restart).
    assert {:error, :conflict} = Connector.save_draft(doc("stale.test", "web"), r0)
    assert %{doc: ^d, rev: ^r1} = Connector.draft()
  end

  test "a redirect block becomes a live redirect route" do
    doc = %{
      "nodes" => [
        n("d", "domain", %{"hosts" => "www.shop.test"}),
        n("r", "redirect", %{"url" => "https://shop.test"})
      ],
      "edges" => [e("d", "r")]
    }

    {:ok, _} = Connector.apply(doc)

    assert [%{redirect: %{host: "shop.test", code: 308}, service: ""}] =
             Enum.filter(routes(), &(&1.hosts == ["www.shop.test"]))
  end

  test "a TCP port block becomes a live TCP route to the container" do
    doc = %{
      "nodes" => [
        n("t", "tcp", %{"port" => 3307, "ipallow" => ["10.0.0.0/8"]}),
        n("c", "container", %{"container" => "web", "port" => 80})
      ],
      "edges" => [e("t", "c")]
    }

    {:ok, _} = Connector.apply(doc)
    routes()

    assert [%{port: 3307, ip_allow: ["10.0.0.0/8"], service: svc}] =
             Envex.Planner.current().snapshot.tcp_routes

    assert [%{address: "10.0.0.9", port: 80}] =
             Enum.find(Envex.Planner.current().snapshot.services, &(&1.name == svc)).endpoints
  end

  test "documents are checked" do
    assert {:error, _} = Connector.save_draft("nope")
    assert {:error, _} = Connector.apply(%{"nodes" => "x"})
  end
end

defmodule Envex.ConnectorImportTest do
  use ExUnit.Case, async: false

  alias Envex.{Connector, Store, Workload}

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-connector-#{System.unique_integer([:positive])}")
    Store.forget(:connector)
    Store.forget(:docker)

    Store.put(%Workload{
      provider: :docker,
      id: "shop-0123456789ab",
      name: "shop-web-1",
      group_hint: "shop-web",
      labels: %{"edge.enable" => "true", "edge.host" => "shop.test"},
      networks: %{"envex_edge" => "10.0.0.9"},
      exposed_ports: [80]
    })

    on_exit(fn ->
      Store.forget(:connector)
      Store.forget(:docker)
      :persistent_term.erase({Connector, :disabled})
      :persistent_term.erase({Connector, :adopted})
      File.rm_rf!(dir)
    end)

    start_supervised!({Connector, dir: dir, internal_subnets: [{{127, 0, 0, 0}, 8}]})
    {:ok, dir: dir}
  end

  defp plan do
    Envex.Planner.recompile()
    _ = :sys.get_state(Envex.Planner)
    Envex.Planner.current()
  end

  defp route_names, do: Enum.map(plan().snapshot.routes, & &1.name)

  test "import draws the route; applying takes it over; removing hands it back" do
    assert route_names() == ["shop-web"]

    {:ok, %{doc: doc, skipped: %{}}} = Connector.import_routes(["shop-web"])
    assert %{doc: ^doc, dirty: true} = Connector.draft()
    # Only drawn so far: the label route still serves.
    assert route_names() == ["shop-web"]
    assert Connector.adopted() == []

    {:ok, _} = Connector.apply(doc)
    assert Connector.adopted() == ["shop-web"]
    p = plan()
    assert [%{name: "shop-web", reason: :connector}] = p.held
    [route] = p.snapshot.routes
    assert route.hosts == ["shop.test"]
    assert String.starts_with?(route.name, "cx-") or route.name == "shop-web"

    assert {:error, msg} = Connector.import_routes(["shop-web"])
    assert msg =~ "already"

    # Removing the blocks hands the route back to its labels: the preview
    # must not report its address as lost.
    assert {:ok, _, [], []} = Connector.preview(%{"nodes" => [], "edges" => []})

    {:ok, _} = Connector.apply(%{"nodes" => [], "edges" => []})
    assert Connector.adopted() == []
    assert route_names() == ["shop-web"]
    assert plan().held == []
  end

  # The 2026-12-11 outage: "Import all" took the console route over; the
  # Connector's copy couldn't reach the control plane (envex_mesh), and the
  # label version was held back, so the public console was gone.
  test "a document naming the console route never takes it over" do
    Store.put(%Workload{
      provider: :docker,
      id: "cp-0123456789ab",
      name: "envex-control_plane-1",
      labels: %{
        "edge.enable" => "true",
        "edge.host" => "console.test",
        "edge.service" => "envex-console",
        "edge.network" => "envex_mesh"
      },
      networks: %{"envex_mesh" => "10.0.1.5"},
      exposed_ports: [4000]
    })

    assert "envex-console" in route_names()
    assert {:error, _} = Connector.import_routes(["envex-console"])

    # A document from before the guard: blocks adopting the console route.
    src = %{
      name: "envex-console",
      from: "labels",
      options: %{"host" => "console.test"},
      targets: [{:container, "envex-control_plane-1", 4000}]
    }

    {:ok, doc, _} = Envex.Connector.Import.blocks(src, %{"nodes" => [], "edges" => []})
    {:ok, _} = Connector.apply(doc)

    assert Connector.adopted() == []
    assert "envex-console" in route_names()
    refute Enum.any?(plan().held, &(&1.name == "envex-console"))
  end

  test "a route is switched off and on, and that is kept", %{dir: dir} do
    :ok = Connector.set_disabled("shop-web", true)
    assert route_names() == []
    assert [%{name: "shop-web", reason: :disabled, source: "labels"}] = plan().held
    assert File.read!(Path.join(dir, "disabled.json")) == ~s(["shop-web"])

    :ok = Connector.set_disabled("shop-web", false)
    assert route_names() == ["shop-web"]
    refute File.exists?(Path.join(dir, "disabled.json"))
  end

  test "an unknown route is not imported" do
    assert {:error, _} = Connector.import_routes(["nope"])
  end
end
