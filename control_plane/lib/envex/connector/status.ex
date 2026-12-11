defmodule Envex.Connector.Status do
  @moduledoc """
  What the Connector page shows next to the document. Pure.

    * `palette/1`: running containers to drag in, grouped by compose
      project, with ports, health and whether Envoy can reach them;
    * `nodes/3`: problems and live state per block of a document;
    * `locked/1`: routes that come from labels, route files or Kubernetes
      (read-only; Kubernetes ones can't be imported).
  """

  alias Envex.Connector.Graph

  @own_project "envex"

  @doc "Containers for the palette (envex's own are left out)."
  def palette(workloads, edge \\ "envex_edge") do
    for w <- workloads,
        w.provider == :docker,
        w.labels["com.docker.compose.project"] != @own_project do
      %{
        id: w.id,
        name: w.name,
        image: w.image,
        project: w.labels["com.docker.compose.project"],
        service: w.group_hint,
        ports: w.exposed_ports,
        health: to_string(w.health),
        state: to_string(w.state),
        on_edge: Map.has_key?(w.networks, edge),
        labelled: Map.has_key?(w.labels, "edge.enable")
      }
    end
    |> Enum.sort_by(&{&1.project || "~", &1.name})
  end

  @doc """
  Per block: `problems` (from the document itself and from the live plan)
  and, for container blocks, what they currently match.
  """
  def nodes(doc, diagnostics, workloads, edge \\ "envex_edge", extra \\ []) do
    {routes, doc_problems} = Graph.compile(doc)
    containers = Enum.filter(workloads, &(&1.provider == :docker))

    by_block =
      Enum.group_by(doc_problems, & &1.route, &problem/1)

    # Problems of the live plan concern routes; show them on the blocks the
    # route goes through that can fix them (the endpoints).
    live =
      for d <- diagnostics,
          route = route_of(d, routes),
          route != nil,
          id <- endpoint_blocks(route, doc),
          do: {id, problem(d)}

    by_block =
      Enum.reduce(live, by_block, fn {id, p}, acc ->
        Map.update(acc, id, [p], &Enum.uniq(&1 ++ [p]))
      end)

    container_state =
      for %{"id" => id, "type" => "container", "data" => d} <- nodes_of(doc), into: %{} do
        ref = d["container"]
        matches = Enum.filter(containers, &(&1.name == ref or &1.group_hint == ref))

        {to_string(id),
         %{
           matches: length(matches),
           healthy: Enum.count(matches, &(&1.health in [:healthy, :none])),
           on_edge: matches != [] and Enum.all?(matches, &Map.has_key?(&1.networks, edge)),
           off_edge: for(m <- matches, not Map.has_key?(m.networks, edge), do: m.id),
           containers:
             for m <- Enum.sort_by(matches, & &1.name) do
               %{
                 id: m.id,
                 name: m.name,
                 health: to_string(m.health),
                 state: to_string(m.state),
                 on_edge: Map.has_key?(m.networks, edge)
               }
             end
         }}
      end

    domain_state =
      for %{"id" => id, "type" => "domain", "data" => d} <- nodes_of(doc), into: %{} do
        {to_string(id), domain(hosts(d["hosts"]), d["tls"] in [true, "true"], extra)}
      end

    published = Keyword.get(extra, :tcp_public, [])

    tcp_state =
      for %{"id" => id, "type" => "tcp", "data" => d} <- nodes_of(doc), into: %{} do
        port =
          d["port"] &&
            to_string(d["port"])
            |> Integer.parse()
            |> then(fn
              {p, _} -> p
              _ -> nil
            end)

        # Passthrough names without a port: on envex's HTTPS port (443).
        https = port == nil and sni?(d["sni"])

        {to_string(id),
         %{public: port != nil and Envex.TcpPorts.member?(published, port), https: https}}
      end

    udp_published = Keyword.get(extra, :udp_public, [])

    udp_state =
      for %{"id" => id, "type" => "udp", "data" => d} <- nodes_of(doc), into: %{} do
        port =
          case Integer.parse(to_string(d["port"] || "")) do
            {p, _} -> p
            :error -> nil
          end

        {to_string(id), %{public: port != nil and Envex.UdpPorts.member?(udp_published, port)}}
      end

    ids = for n <- nodes_of(doc), do: to_string(n["id"])

    Map.new(ids, fn id ->
      {id,
       %{
         problems: Map.get(by_block, id, []),
         container: container_state[id],
         domain: domain_state[id],
         tcp: tcp_state[id],
         udp: udp_state[id]
       }}
    end)
  end

  @doc "Host names of a domain block's `hosts` value."
  def hosts(v) when is_list(v), do: v |> Enum.map_join(",", &to_string/1) |> hosts()

  def hosts(v) when is_binary(v),
    do: v |> String.split(~r/[\s,]+/, trim: true) |> Enum.map(&String.downcase/1) |> Enum.uniq()

  def hosts(_), do: []

  @doc "Every host named by the document's domain blocks."
  def doc_hosts(doc),
    do:
      for(
        %{"type" => "domain", "data" => d} <- nodes_of(doc),
        h <- hosts(d["hosts"]),
        uniq: true,
        do: h
      )

  # Per host: DNS and reach (Envex.Domains), certificate (Envex.Certs).
  defp domain(hosts, tls?, extra) do
    results = Keyword.get(extra, :domains, %{})
    certs = Map.new(Keyword.get(extra, :certs, []), &{&1.host, &1})

    for h <- hosts do
      r = results[h]
      c = certs[h]

      %{
        host: h,
        checked: r != nil,
        dns: r && r.dns,
        addresses: (r && r.addresses) || [],
        public: (r && r.public) || [],
        reach: r && r.reach,
        reach_detail: r && r.reach_detail,
        tls: tls?,
        cert: cert(tls?, c),
        cert_detail: cert_detail(c)
      }
    end
  end

  defp cert(false, _), do: "off"
  defp cert(true, nil), do: "after_apply"
  defp cert(true, %{phase: phase}), do: to_string(phase)

  defp cert_detail(%{failure: %{reason: reason}}) when is_binary(reason), do: reason
  defp cert_detail(%{cert: %{not_after: na}}) when not is_nil(na), do: "valid until #{na}"
  defp cert_detail(_), do: nil

  @doc """
  Routes not drawn in the Connector, for the canvas as locked blocks.
  `importable?` says whether a label / file route can be imported
  (`Envex.Connector.Import.check/4`); Kubernetes routes never can.
  """
  def locked(snapshot, importable? \\ fn _name -> true end) do
    for r <- snapshot.routes, (r.origin && r.origin.provider) != "connector" do
      source =
        case r.origin do
          %{provider: "file", attributes: %{"source" => f}} -> "file #{f}"
          %{provider: "kubernetes"} = o -> "kubernetes " <> Envex.Console.kubernetes_origin(o)
          _ -> "labels"
        end

      %{
        id: "locked-" <> r.name,
        name: r.name,
        hosts: r.hosts,
        path: Envex.Console.path_label(r.path),
        service: if(r.redirect, do: Envex.Console.redirect_label(r.redirect), else: r.service),
        source: source,
        # Cluster objects stay the cluster's: never drawn into the Connector.
        importable: (r.origin && r.origin.provider) != "kubernetes" and importable?.(r.name),
        https: r.certificate != ""
      }
    end
  end

  defp problem(d), do: %{level: d.level, message: d.message}

  defp nodes_of(%{"nodes" => ns}) when is_list(ns), do: ns
  defp nodes_of(_), do: []

  # "cx-<route>@…" (workloads) or the route name itself.
  defp route_of(%{workload: w, route: r}, routes) do
    name =
      cond do
        is_binary(w) and String.starts_with?(w, "cx-") -> w |> String.split("@") |> hd()
        is_binary(r) and String.starts_with?(r, "cx-") -> r
        true -> nil
      end

    name && Enum.find(routes, &(&1.name == name))
  end

  defp endpoint_blocks(route, doc) do
    types = Map.new(nodes_of(doc), &{to_string(&1["id"]), &1["type"]})
    Enum.filter(route.nodes, &(types[&1] in ["container", "external"]))
  end

  defp sni?(l) when is_list(l), do: Enum.any?(l, &(String.trim(to_string(&1)) != ""))
  defp sni?(s) when is_binary(s), do: String.trim(s) != ""
  defp sni?(_), do: false
end
