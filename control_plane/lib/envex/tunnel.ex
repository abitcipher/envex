defmodule Envex.Tunnel do
  @moduledoc """
  The WireGuard tunnel between this server and remote ones (on when
  `ENVEX_TUNNEL_PORT`, the public UDP port, is set).

  A sidecar in each Envoy's network namespace keeps the interface up; Envoy
  then reaches other servers' Envoys at their tunnel addresses (port
  #{15080}), for sites whose backends run there (xds_server's per-server
  views). This server is 10.89.0.1 and links to every remote server;
  remote servers (10.89.0.2, ...) link to this one only.

  Keys: this server's in the data volume (`remote/tunnel.key`); a remote
  server's private key only in its kit (its public key and address in
  `servers.json`). The sidecar's config is written to `ENVEX_TUNNEL_DIR`.
  """

  require Logger

  alias Envex.Control.V1alpha1, as: IR

  @listener_port 15080
  @prefix "10.89.0."
  @local_address @prefix <> "1"

  def listener_port, do: @listener_port

  @doc "The public UDP port (nil: the tunnel is off)."
  def port do
    case System.get_env("ENVEX_TUNNEL_PORT") do
      p when p in [nil, ""] -> nil
      p -> String.to_integer(p)
    end
  end

  def enabled?, do: port() != nil

  def dir, do: System.get_env("ENVEX_TUNNEL_DIR", "/var/lib/envex/tunnel")

  @doc "A new WireGuard key pair: `{private_b64, public_b64}`."
  def keypair do
    {pub, priv} = :crypto.generate_key(:ecdh, :x25519)
    {Base.encode64(priv), Base.encode64(pub)}
  end

  @doc "The next free tunnel address for a new server (keeps a server's own)."
  def address_for(name, servers) do
    case Enum.find(servers, &(&1.name == name and is_binary(&1[:tunnel_ip]))) do
      %{tunnel_ip: ip} ->
        ip

      nil ->
        used = MapSet.new(servers, & &1[:tunnel_ip])
        n = Enum.find(2..254, &(not MapSet.member?(used, @prefix <> Integer.to_string(&1))))
        n && @prefix <> Integer.to_string(n)
    end
  end

  @doc "The IR's tunnel: nil when off."
  def ir(servers \\ Envex.Remote.servers()) do
    if enabled?() do
      %IR.Tunnel{
        port: @listener_port,
        servers: [
          %IR.TunnelPeer{server: Envex.Servers.local(), address: @local_address}
          | for(
              s <- Enum.sort_by(peers(servers), & &1.tunnel_ip),
              do: %IR.TunnelPeer{server: s.name, address: s.tunnel_ip}
            )
        ]
      }
    end
  end

  @doc """
  Writes this server's sidecar config (wg0.conf, address) when the tunnel
  is on. Only rewrites files that change.
  """
  def sync(servers \\ Envex.Remote.servers()) do
    if enabled?() do
      {priv, _pub} = local_keys()

      peers =
        for s <- Enum.sort_by(peers(servers), & &1.tunnel_ip) do
          "\n[Peer]\n# #{s.name}\nPublicKey = #{s.tunnel_key}\nAllowedIPs = #{s.tunnel_ip}/32\n"
        end

      conf = "[Interface]\nPrivateKey = #{priv}\nListenPort = 51820\n" <> Enum.join(peers)
      write(Path.join(dir(), "wg0.conf"), conf)
      write(Path.join(dir(), "address"), @local_address <> "/24\n")
    end

    :ok
  rescue
    e -> Logger.error("tunnel: can't write the sidecar config: #{Exception.message(e)}")
  end

  @doc """
  A remote server's sidecar files for its kit: `%{"wg0.conf" => ..,
  "address" => ..}` (empty when the tunnel is off).
  """
  def kit_files(%{tunnel_ip: ip}, server_private) when is_binary(ip) do
    if enabled?() do
      {_priv, pub} = local_keys()
      {host, _} = Envex.Remote.endpoint()

      %{
        "wg0.conf" =>
          "[Interface]\nPrivateKey = #{server_private}\n\n[Peer]\n# envex (#{Envex.Servers.local()})\n" <>
            "PublicKey = #{pub}\nEndpoint = #{host}:#{port()}\nAllowedIPs = #{@local_address}/32\n" <>
            "PersistentKeepalive = 25\n",
        "address" => ip <> "/24\n"
      }
    else
      %{}
    end
  end

  def kit_files(_, _), do: %{}

  # ── internals ─────────────────────────────────────────────────────────────

  defp peers(servers),
    do: Enum.filter(servers, &(is_binary(&1[:tunnel_ip]) and is_binary(&1[:tunnel_key])))

  defp local_keys do
    file = Path.join(Envex.Remote.dir(), "tunnel.key")

    priv =
      case File.read(file) do
        {:ok, b64} ->
          String.trim(b64)

        _ ->
          {priv, _} = keypair()
          File.mkdir_p!(Path.dirname(file))
          write(file, priv <> "\n")
          priv
      end

    {pub, _} = :crypto.generate_key(:ecdh, :x25519, Base.decode64!(priv))
    {priv, Base.encode64(pub)}
  end

  defp write(file, data) do
    if File.read(file) != {:ok, data} do
      File.mkdir_p!(Path.dirname(file))
      tmp = file <> ".tmp"
      File.write!(tmp, "")
      File.chmod!(tmp, 0o600)
      File.write!(tmp, data)
      File.rename!(tmp, file)
    end
  end
end
