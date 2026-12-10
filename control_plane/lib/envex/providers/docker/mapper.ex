defmodule Envex.Providers.Docker.Mapper do
  @moduledoc "Pure: Docker `GET /containers/{id}/json` (inspect) → `Envex.Workload`."

  alias Envex.Workload

  @spec from_inspect(map()) :: Workload.t()
  def from_inspect(%{"Id" => id} = c) do
    config = c["Config"] || %{}
    labels = config["Labels"] || %{}
    state = c["State"] || %{}

    %Workload{
      provider: :docker,
      id: id,
      name: String.trim_leading(c["Name"] || id, "/"),
      labels: labels,
      networks: networks(c),
      exposed_ports: exposed_ports(config["ExposedPorts"]),
      created_at: parse_time(c["Created"]),
      state: :running,
      health: health(get_in(state, ["Health", "Status"])),
      group_hint: group_hint(labels),
      image: config["Image"]
    }
  end

  @doc "Whether the inspected container should currently receive traffic at all."
  def running?(%{"State" => %{"Running" => true} = state}),
    do: not Map.get(state, "Paused", false)

  def running?(_), do: false

  defp networks(c) do
    for {name, %{"IPAddress" => ip}} <- get_in(c, ["NetworkSettings", "Networks"]) || %{},
        is_binary(ip) and ip != "",
        into: %{},
        do: {name, ip}
  end

  defp exposed_ports(nil), do: []

  defp exposed_ports(ports) do
    ports
    |> Map.keys()
    |> Enum.flat_map(fn key ->
      case String.split(key, "/") do
        [p, "tcp"] -> [String.to_integer(p)]
        [p] -> [String.to_integer(p)]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  defp health("starting"), do: :starting
  defp health("healthy"), do: :healthy
  defp health("unhealthy"), do: :unhealthy
  defp health(_), do: :none

  defp group_hint(%{"com.docker.compose.project" => p, "com.docker.compose.service" => s}),
    do: "#{p}-#{s}"

  defp group_hint(_), do: nil

  defp parse_time(nil), do: ~U[1970-01-01 00:00:00Z]

  defp parse_time(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> ~U[1970-01-01 00:00:00Z]
    end
  end
end
