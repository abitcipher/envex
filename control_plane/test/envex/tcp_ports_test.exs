defmodule Envex.TcpPortsTest do
  use ExUnit.Case, async: true

  alias Envex.TcpPorts

  test "a list of ports and ranges" do
    assert TcpPorts.parse("15432-15440, 3307,25000-25010") ==
             {:ok, [{3307, 3307}, {15432, 15440}, {25000, 25010}]}

    assert TcpPorts.parse("") == {:ok, []}
    assert TcpPorts.parse(nil) == {:ok, []}
    {:ok, rs} = TcpPorts.parse("15432-15440,3307")
    assert TcpPorts.member?(rs, 3307) and TcpPorts.member?(rs, 15440)
    refute TcpPorts.member?(rs, 3308)
  end

  test "mistakes are explained" do
    assert {:error, "\"abc\": a port" <> _} = TcpPorts.parse("abc")
    assert {:error, "\"20-10\": the range goes backwards"} = TcpPorts.parse("20-10")
    assert {:error, "\"70000\"" <> _} = TcpPorts.parse("70000")

    assert {:error, "\"440-450\": includes port(s) envex already uses: 443"} =
             TcpPorts.parse("440-450")

    assert {:error, "15432-15440 and 15440-15441 overlap"} =
             TcpPorts.parse("15432-15440,15440-15441")
  end
end
