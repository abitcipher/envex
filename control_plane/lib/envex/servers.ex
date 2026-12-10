defmodule Envex.Servers do
  @moduledoc """
  Servers: groups of Envoys, one per host (an Envoy's `node.cluster`,
  `ENVEX_SERVER` in compose, `main` by default). A route with
  `edge.servers=a,b` is served only by those; a route without it by all.
  """

  @doc "This server's name (`ENVEX_SERVER`, default `main`)."
  def local do
    case System.get_env("ENVEX_SERVER") do
      v when v in [nil, ""] -> "main"
      v -> String.trim(v)
    end
  end

  @doc "Do these servers name only other servers (not this one, not all)?"
  def elsewhere_only?([]), do: false
  def elsewhere_only?(servers), do: local() not in servers

  @doc "Servers with an Envoy connected now, sorted."
  def connected do
    Envex.Bridge.status().nodes
    |> Enum.map(& &1.node.cluster)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.sort()
  catch
    :exit, _ -> []
  end

  @doc """
  One row per server for the console: this one, every server with a
  certificate, and any other server an Envoy announced or a route names.

  `nodes` are `Envex.Console.nodes/1` rows; `remote` is `Envex.Remote.servers/0`;
  `reports` is `Envex.Providers.Remote.summary/0`; `routes` are IR routes.
  """
  def overview(nodes, remote, reports, routes, local \\ local()) do
    remote_by = Map.new(remote, &{&1.name, &1})
    named = routes |> Enum.flat_map(& &1.servers)

    names =
      ([local] ++ Map.keys(remote_by) ++ Enum.map(nodes, & &1.cluster) ++ named)
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()

    for name <- names do
      envoys = Enum.filter(nodes, &(&1.cluster == name))
      cert = remote_by[name]

      %{
        name: name,
        local?: name == local,
        envoys: envoys,
        status: status(envoys, name == local, cert),
        certificate: cert && cert.issued_at,
        agent: reports[name],
        routes: Enum.count(routes, &(&1.servers == [] or name in &1.servers)),
        own_routes: Enum.count(routes, &(name in &1.servers))
      }
    end
    |> Enum.sort_by(&{not &1.local?, &1.name})
  end

  # :ok (connected, in sync), :pending, :nack, :offline, :revoked (an Envoy
  # announces a remote server without a certificate).
  defp status([], _local?, _cert), do: :offline
  defp status(_envoys, false, nil), do: :unknown

  defp status(envoys, _, _) do
    cond do
      Enum.any?(envoys, &(&1.status == :nack)) -> :nack
      Enum.any?(envoys, &(&1.status == :pending)) -> :pending
      true -> :ok
    end
  end
end
