defmodule Envex.TunnelTest do
  # Uses the environment (ENVEX_DATA_DIR, ENVEX_TUNNEL_*): not async.
  use ExUnit.Case, async: false

  alias Envex.{Remote, Tunnel}

  setup do
    dir = Path.join(System.tmp_dir!(), "envex-tunnel-#{System.unique_integer([:positive])}")
    vars = ~w(ENVEX_DATA_DIR ENVEX_REMOTE_HOST ENVEX_TUNNEL_PORT ENVEX_TUNNEL_DIR)
    old = Map.new(vars, &{&1, System.get_env(&1)})
    System.put_env("ENVEX_DATA_DIR", dir)
    System.put_env("ENVEX_REMOTE_HOST", "envex.example.test")
    System.put_env("ENVEX_TUNNEL_DIR", Path.join(dir, "tunnel"))
    System.delete_env("ENVEX_TUNNEL_PORT")

    on_exit(fn ->
      File.rm_rf!(dir)
      for {k, v} <- old, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    %{dir: dir}
  end

  test "off: no IR, no sidecar config, kits still get the sidecar", %{dir: dir} do
    {:ok, out} = Remote.kit("eu-2", Path.join(dir, "kit"))
    assert Tunnel.ir() == nil
    refute File.exists?(Path.join(dir, "tunnel/wg0.conf"))
    assert File.exists?(Path.join(out, "tunnel-image/tunnel.sh"))
    assert File.ls!(Path.join(out, "tunnel")) == []
  end

  test "on: addresses, keys and both ends' configs", %{dir: dir} do
    System.put_env("ENVEX_TUNNEL_PORT", "51820")
    {:ok, out} = Remote.kit("eu-2", Path.join(dir, "kit"))
    {:ok, _} = Remote.issue("eu-3")

    # This server is .1; servers get the next free addresses.
    %{servers: peers, port: 15080} = Tunnel.ir()

    assert Enum.map(peers, &{&1.server, &1.address}) ==
             [{"main", "10.89.0.1"}, {"eu-2", "10.89.0.2"}, {"eu-3", "10.89.0.3"}]

    # Re-issued: same address.
    {:ok, _} = Remote.issue("eu-2")
    assert Tunnel.address_for("eu-2", Remote.servers()) == "10.89.0.2"

    # This server's side: one peer per server, its public key, 0600.
    conf = File.read!(Path.join(dir, "tunnel/wg0.conf"))
    eu2 = Enum.find(Remote.servers(), &(&1.name == "eu-2"))
    assert conf =~ "ListenPort = 51820"
    assert conf =~ "PublicKey = #{eu2.tunnel_key}\nAllowedIPs = 10.89.0.2/32"
    assert File.read!(Path.join(dir, "tunnel/address")) == "10.89.0.1/24\n"
    assert File.stat!(Path.join(dir, "tunnel/wg0.conf")).mode |> Bitwise.band(0o777) == 0o600

    # The kit's side: its private key (whose public key this server's config
    # had at the time), this server as its one peer.
    kit = File.read!(Path.join(out, "tunnel/wg0.conf"))
    [_, priv] = Regex.run(~r/PrivateKey = (\S+)/, kit)
    {pub, _} = :crypto.generate_key(:ecdh, :x25519, Base.decode64!(priv))
    assert byte_size(Base.decode64!(priv)) == 32 and byte_size(pub) == 32
    assert kit =~ "Endpoint = envex.example.test:51820\nAllowedIPs = 10.89.0.1/32"
    assert File.read!(Path.join(out, "tunnel/address")) == "10.89.0.2/24\n"

    # Revoked: gone from this server's config.
    :ok = Remote.revoke("eu-3")
    refute File.read!(Path.join(dir, "tunnel/wg0.conf")) =~ "10.89.0.3"
  end
end
