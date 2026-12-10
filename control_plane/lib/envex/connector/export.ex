defmodule Envex.Connector.Export do
  @moduledoc """
  A Connector document as a route file (`deploy/routes/*.yaml`,
  `Envex.Providers.File`): the same routes, in a form to keep in git, review
  or move to another server. Pure.

  Every key and value is written as a JSON string, which is also YAML, so
  no host name, path or hash can break the file. Problems that hold a route
  back are written as comments, and that route is left out.
  """

  alias Envex.Connector.Graph
  alias Envex.Providers.File.Parser

  @spec yaml(map(), keyword()) :: String.t()
  def yaml(doc, opts \\ []) do
    {routes, problems} = Graph.compile(doc)

    header = [
      "# Exported from the envex Connector",
      case Enum.reject([opts[:version] && "version #{opts[:version]}", opts[:at]], &is_nil/1) do
        [] -> ""
        parts -> " (#{Enum.join(parts, ", ")})"
      end,
      ".\n",
      "# A route file: put it in deploy/routes/ (see docs/LABELS.md, \"Route files\").\n",
      "# On this server, remove these routes from the Connector first: the same\n",
      "# route names in both places would be merged into one service.\n"
    ]

    held =
      for d <- problems, uniq: true do
        "# held back (#{d.route || "document"}): #{one_line(d.message)}\n"
      end

    body =
      case routes do
        [] -> "routes: {}\n"
        _ -> ["routes:\n" | Enum.map(routes, &route/1)]
      end

    IO.iodata_to_binary([header, held, body])
  end

  defp route(r) do
    containers = for {:container, name, _} <- r.targets, do: name
    ports = for({:container, _, port} <- r.targets, port != nil, uniq: true, do: port)
    backends = for {:backend, b} <- r.targets, do: backend(b)

    port_lines =
      case ports do
        [p] -> [kv("port", Integer.to_string(p))]
        [] -> []
        many -> ["    # containers use different ports (#{Enum.join(many, ", ")}); set one\n"]
      end

    [
      "  #{q(r.name)}:\n",
      for({k, v} <- Enum.sort(r.options), do: kv(k, v)),
      if(containers != [], do: list("container", containers), else: []),
      if(containers != [], do: port_lines, else: []),
      if(backends != [], do: list("backends", backends), else: [])
    ]
  end

  defp kv(k, v), do: "    #{q(k)}: #{q(v)}\n"
  defp list(k, vs), do: "    #{q(k)}: [#{Enum.map_join(vs, ", ", &q/1)}]\n"

  defp backend(%{tls: true, host: h, port: p}), do: "https://#{h}:#{p}"
  defp backend(%{host: h, port: p}), do: "#{h}:#{p}"

  defp q(s), do: Jason.encode!(to_string(s))
  defp one_line(s), do: s |> String.replace(~r/\s+/, " ") |> String.trim()

  @doc false
  def parse_back(yaml), do: Parser.parse([{"export.yaml", yaml}])
end
