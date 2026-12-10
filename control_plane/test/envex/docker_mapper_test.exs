defmodule Envex.Providers.Docker.MapperTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Docker.Mapper

  @inspect "test/support/fixtures/inspect_api.json" |> File.read!() |> Jason.decode!()

  test "maps a real docker inspect payload" do
    w = Mapper.from_inspect(@inspect)
    assert w.provider == :docker
    assert w.name == "envex-demo-api-1"
    assert w.group_hint == "envex-demo-api"
    assert %{"envex_edge" => "172." <> _} = w.networks
    assert w.labels["edge.enable"] == "true"
    assert w.health == :healthy
    assert %DateTime{} = w.created_at
    assert Mapper.running?(@inspect)
  end

  test "paused or stopped containers are not running" do
    refute Mapper.running?(put_in(@inspect, ["State", "Paused"], true))
    refute Mapper.running?(put_in(@inspect, ["State", "Running"], false))
  end
end
