defmodule Envex.CompilerHoldTest do
  use ExUnit.Case, async: true

  alias Envex.{Compiler, Workload}

  defp w(name, labels, opts) do
    %Workload{
      provider: Keyword.get(opts, :provider, :docker),
      id: name <> "-id",
      name: name,
      labels: Map.put(labels, "edge.enable", "true"),
      networks: %{"envex_edge" => Keyword.get(opts, :ip, "10.0.0.1")},
      exposed_ports: [80],
      group_hint: Keyword.get(opts, :group, name),
      source: Keyword.get(opts, :source)
    }
  end

  defp names(result), do: Enum.map(result.snapshot.routes, & &1.name)

  setup do
    ws = [
      w("app-1", %{"edge.host" => "app.test"}, group: "app"),
      w("api-1", %{"edge.host" => "api.test", "edge.path" => "/api"},
        group: "api",
        ip: "10.0.0.2"
      )
    ]

    %{ws: ws}
  end

  test "nothing held by default", %{ws: ws} do
    r = Compiler.compile(ws)
    assert names(r) == ["api", "app"]
    assert r.held == []
  end

  test "a disabled route is left out and listed as held", %{ws: ws} do
    r = Compiler.compile(ws, disabled: ["app"])
    assert names(r) == ["api"]
    assert [%{name: "app", reason: :disabled, hosts: ["app.test"], source: "labels"}] = r.held
    refute Enum.any?(r.snapshot.services, &(&1.name == "app"))
  end

  test "an adopted route keeps only the Connector's version", %{ws: ws} do
    cx =
      w("app@cx", %{"edge.host" => "app.test"},
        provider: :connector,
        group: "app",
        ip: "10.0.0.9"
      )

    r = Compiler.compile(ws ++ [cx], adopted: ["app"])
    assert names(r) == ["api", "app"]
    [svc] = Enum.filter(r.snapshot.services, &(&1.name == "app"))
    assert Enum.map(svc.endpoints, & &1.address) == ["10.0.0.9"]
    assert [%{name: "app", reason: :connector, workloads: ["app-1"]}] = r.held
  end

  test "named policies a held route's containers define stay usable" do
    definer =
      w("app-1", %{"edge.host" => "app.test", "edge.policy.p.ratelimit" => "5/s"}, group: "app")

    user =
      w("api-1", %{"edge.host" => "api.test", "edge.policies" => "p"},
        group: "api",
        ip: "10.0.0.2"
      )

    r = Compiler.compile([definer, user], disabled: ["app"])
    assert names(r) == ["api"]
    refute Enum.any?(r.diagnostics, &(&1.level == :error))
  end

  test "route files are named as their source" do
    f =
      w("r@10.0.0.3:80", %{"edge.host" => "f.test"},
        provider: :file,
        group: "f",
        source: "a.yaml"
      )

    assert [%{source: "file a.yaml"}] = Compiler.compile([f], disabled: ["f"]).held
  end
end
