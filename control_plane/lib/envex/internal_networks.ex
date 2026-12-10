defmodule Envex.InternalNetworks do
  @moduledoc """
  Addresses no route file or Connector backend may point at: envex's own
  networks (the control plane's interfaces, i.e. `envex_mesh` where
  xds_server's control API lives, and `envex_docker` with the Docker API)
  and loopback (from Envoy's side that is Envoy itself, admin included).

  App containers are never on those networks, so nothing legitimate is lost.
  Docker labels are not checked: a container routes only to its own address.
  """

  import Bitwise

  @type subnet :: {:inet.ip4_address(), 0..32}

  @doc "The control plane's IPv4 subnets plus 127.0.0.0/8."
  @spec subnets() :: [subnet()]
  def subnets do
    own =
      case :inet.getifaddrs() do
        {:ok, ifs} ->
          for {_name, opts} <- ifs,
              {addr, mask} <- pairs(opts),
              tuple_size(addr) == 4,
              do: {addr, prefix_len(mask)}

        _ ->
          []
      end

    Enum.uniq([{{127, 0, 0, 0}, 8} | own])
  end

  @doc "Is this IPv4 address (string) inside one of `subnets`?"
  @spec internal?(String.t(), [subnet()]) :: boolean()
  def internal?(ip, subnets) do
    case :inet.parse_ipv4strict_address(String.to_charlist(ip)) do
      {:ok, a} -> Enum.any?(subnets, fn {net, len} -> same_net?(a, net, len) end)
      _ -> false
    end
  end

  defp pairs(opts) do
    addrs = for {:addr, a} <- opts, do: a
    masks = for {:netmask, m} <- opts, do: m
    Enum.zip(addrs, masks)
  end

  defp prefix_len({a, b, c, d}), do: Enum.sum(for o <- [a, b, c, d], do: popcount(o))
  defp prefix_len(_), do: 32

  defp popcount(0), do: 0
  defp popcount(n), do: (n &&& 1) + popcount(n >>> 1)

  defp same_net?(a, net, len) do
    mask = if len == 0, do: 0, else: bnot((1 <<< (32 - len)) - 1) &&& 0xFFFFFFFF
    (to_int(a) &&& mask) == (to_int(net) &&& mask)
  end

  defp to_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d
end
