defmodule Envex.TargetsTest do
  use ExUnit.Case, async: true

  alias Envex.{Targets, Workload}

  defp c(name, hint, ip),
    do: %Workload{
      provider: :docker,
      id: name <> "-id-0000000000",
      name: name,
      group_hint: hint,
      networks: %{"envex_edge" => ip},
      exposed_ports: [80],
      health: :healthy
    }

  test "a target follows the container, or every replica of a compose service" do
    t = %Workload{
      provider: :connector,
      id: "cx-a:shop-web",
      name: "cx-a@shop-web",
      group_hint: "cx-a",
      labels: %{"edge.enable" => "true"},
      target: "shop-web"
    }

    t2 = %{t | id: "cx-b:missing", name: "cx-b@missing", group_hint: "cx-b", target: "missing"}

    ws = [
      c("shop-web-1", "shop-web", "10.0.0.2"),
      c("shop-web-2", "shop-web", "10.0.0.3"),
      c("other", nil, "10.0.0.4"),
      t,
      t2
    ]

    {out, [d]} = Targets.expand(ws)
    copies = Enum.filter(out, &(&1.provider == :connector))
    assert Enum.map(copies, & &1.networks["envex_edge"]) == ["10.0.0.2", "10.0.0.3"]

    assert Enum.all?(
             copies,
             &(&1.target == nil and &1.health == :healthy and &1.group_hint == "cx-a")
           )

    assert d.code == :target_missing and d.route == "cx-b"
    assert length(out) == 5
  end
end
