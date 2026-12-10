defmodule Envex.InternalNetworksTest do
  use ExUnit.Case, async: true

  alias Envex.InternalNetworks, as: N

  test "subnet membership" do
    nets = [{{127, 0, 0, 0}, 8}, {{172, 19, 0, 0}, 16}, {{10, 0, 0, 7}, 32}]
    assert N.internal?("127.8.9.1", nets)
    assert N.internal?("172.19.255.3", nets)
    assert N.internal?("10.0.0.7", nets)
    refute N.internal?("10.0.0.8", nets)
    refute N.internal?("172.20.0.1", nets)
    refute N.internal?("not an ip", nets)
  end

  test "always includes loopback" do
    assert {{127, 0, 0, 0}, 8} in N.subnets()
  end
end
