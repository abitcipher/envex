defmodule Envex.SnapshotDiffTest do
  use ExUnit.Case, async: true

  import Envex.IRFixtures
  alias Envex.SnapshotDiff

  test "first snapshot is all additions" do
    changes = SnapshotDiff.diff(nil, demo())
    assert Enum.all?(changes, &(&1.op == :added))
    assert Enum.count(changes, &(&1.kind == :route)) == 3
  end

  test "identical snapshots have no changes" do
    assert SnapshotDiff.diff(demo(), %{demo() | generation: 9}) == []
    assert SnapshotDiff.summary([]) == "no routing change"
  end

  test "scaling and route edits are reported" do
    old = demo()
    [web, api] = old.services

    new = %{
      old
      | services: [%{web | endpoints: tl(web.endpoints)}, api],
        routes: Enum.reject(old.routes, &(&1.name == "health"))
    }

    changes = SnapshotDiff.diff(old, new)

    assert %{op: :removed, kind: :route, name: "health"} in Enum.map(
             changes,
             &Map.delete(&1, :detail)
           )

    assert Enum.any?(
             changes,
             &(&1.op == :removed and &1.kind == :endpoint and &1.name =~ "10.0.0.2")
           )

    assert SnapshotDiff.summary(changes) =~ "route"
  end

  describe "lost/2: addresses that work now and would stop" do
    alias Envex.Control.V1alpha1, as: IR

    test "a route gone, or left without endpoints" do
      old = demo()
      [web, api] = old.services
      assert SnapshotDiff.lost(old, old) == []
      assert SnapshotDiff.lost(nil, old) == []

      # The route moves to another name with the same address: nothing lost.
      renamed = %{old | routes: Enum.map(old.routes, &%{&1 | name: "cx-" <> &1.name})}
      assert SnapshotDiff.lost(old, renamed) == []

      gone = %{old | routes: Enum.reject(old.routes, &(&1.name == "health"))}
      assert SnapshotDiff.lost(old, gone) == ["app.test = /healthz"]

      no_api = %{old | services: [web, %{api | endpoints: []}]}
      assert SnapshotDiff.lost(old, no_api) == ["app.test = /healthz", "app.test/api"]
    end

    test "a route already down isn't lost again; redirects need no endpoints" do
      [web, api] = demo().services
      down = %{demo() | services: [web, %{api | endpoints: []}]}

      assert SnapshotDiff.lost(down, %{down | routes: tl(down.routes)}) == [
               "*.app.test/",
               "app.test/"
             ]

      redirect = %{route("old", ["old.test"], "/", "") | redirect: %IR.Redirect{}}
      with_redirect = %{demo() | routes: [redirect | demo().routes]}
      assert SnapshotDiff.lost(with_redirect, demo()) == ["old.test/"]
    end

    test "TCP and UDP ports" do
      tcp = %IR.TcpRoute{name: "db", port: 15432, service: "api"}
      sni = %IR.TcpRoute{name: "mail", port: 443, service: "web", sni_hosts: ["mail.test"]}
      udp = %IR.UdpRoute{name: "dns", port: 15353, service: "web"}
      old = %{demo() | tcp_routes: [tcp, sni], udp_routes: [udp]}

      assert SnapshotDiff.lost(old, demo()) == ["TCP 15432", "TCP 443 (mail.test)", "UDP 15353"]
    end
  end
end
