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
end
