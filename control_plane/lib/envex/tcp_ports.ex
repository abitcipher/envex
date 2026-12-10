defmodule Envex.TcpPorts do
  @moduledoc """
  The host ports envex may publish for TCP routes (`ENVEX_TCP_PORTS`): a
  list of ports and ranges, `15432-15440,3307,25000-25010` (a single port is
  a one-port range). Envoy publishes them once (`deploy/compose.tcp.yaml`,
  made by `scripts/compose-tcp.sh`); a TCP route on one of them is public
  and must have an IP allow-list. Any other port stays internal
  (`envoy:<port>` on envex_edge). Pure.
  """

  # Host and Envoy ports already in use: HTTP(S) and their container side,
  # Envoy's admin, the console, xds_server.
  @reserved [80, 443, 8080, 8443, 9901, 4000, 15080, 18000, 18001, 18443]

  @type ranges :: [{pos_integer(), pos_integer()}]

  def reserved, do: @reserved

  @doc "`\"15432-15440, 3307\"` → `{:ok, [{15432, 15440}, {3307, 3307}]}`."
  @spec parse(String.t() | nil, [pos_integer()]) :: {:ok, ranges()} | {:error, String.t()}
  def parse(text, reserved \\ @reserved)
  def parse(nil, _reserved), do: {:ok, []}

  def parse(text, reserved) when is_binary(text) do
    text
    |> String.split([",", " ", "\n"], trim: true)
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case range(item, reserved) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        {:error, msg} -> {:halt, {:error, "#{inspect(item)}: #{msg}"}}
      end
    end)
    |> case do
      {:ok, rs} -> check_overlap(Enum.sort(rs))
      error -> error
    end
  end

  defp range(item, reserved) do
    with [a | b] when length(b) <= 1 <- String.split(item, "-"),
         {:ok, lo} <- port(a),
         {:ok, hi} <- port(List.first(b, a)),
         true <- lo <= hi || {:error, "the range goes backwards"},
         [] <- Enum.filter(reserved, &(&1 in lo..hi)) do
      {:ok, {lo, hi}}
    else
      {:error, msg} ->
        {:error, msg}

      [_ | _] = taken ->
        {:error, "includes port(s) envex already uses: #{Enum.join(taken, ", ")}"}

      _ ->
        {:error, "a port (3307) or a range (15432-15440)"}
    end
  end

  defp port(s) do
    case Integer.parse(String.trim(s)) do
      {p, ""} when p in 1..65_535 -> {:ok, p}
      _ -> {:error, "a port (3307) or a range (15432-15440)"}
    end
  end

  defp check_overlap(rs) do
    rs
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find(fn [{_, hi}, {lo, _}] -> lo <= hi end)
    |> case do
      nil -> {:ok, rs}
      [a, b] -> {:error, "#{text(a)} and #{text(b)} overlap"}
    end
  end

  @doc "Is `port` published?"
  def member?(ranges, port), do: Enum.any?(ranges, fn {lo, hi} -> port in lo..hi end)

  @doc "As written in compose: `15432-15440`, `3307`."
  def text({p, p}), do: Integer.to_string(p)
  def text({lo, hi}), do: "#{lo}-#{hi}"

  @doc "The published ranges, from the configuration (invalid: none)."
  def configured do
    case parse(Application.get_env(:envex, __MODULE__, [])[:ports]) do
      {:ok, rs} -> rs
      {:error, _} -> []
    end
  end
end
