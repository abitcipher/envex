defmodule Envex.UdpPorts do
  @moduledoc """
  The host ports envex may publish for UDP routes (`ENVEX_UDP_PORTS`), in
  the same form as `Envex.TcpPorts` (`5353,27015-27020`). UDP ports are
  separate from TCP ones; only the WireGuard tunnel's (51820, inside
  Envoy's network) is taken. A UDP route on a published port must have an
  IP allow-list; any other port stays internal (`envoy:<port>/udp` on
  envex_edge). Pure.
  """

  alias Envex.TcpPorts

  @reserved [51_820]

  def reserved, do: @reserved

  @spec parse(String.t() | nil) :: {:ok, TcpPorts.ranges()} | {:error, String.t()}
  def parse(text), do: TcpPorts.parse(text, @reserved)

  defdelegate member?(ranges, port), to: TcpPorts
  defdelegate text(range), to: TcpPorts

  @doc "The published ranges, from the configuration (invalid: none)."
  def configured do
    case parse(Application.get_env(:envex, __MODULE__, [])[:ports]) do
      {:ok, rs} -> rs
      {:error, _} -> []
    end
  end
end
