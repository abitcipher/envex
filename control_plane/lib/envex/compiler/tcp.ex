defmodule Envex.Compiler.Tcp do
  @moduledoc """
  TCP routes (`Envex.Labels.Tcp`) → IR services and `TcpRoute`s. Pure.

  Replicas share one service, like HTTP routes; the oldest replica's
  settings win. A route is held back (with a diagnostic) when its port is
  envex's own or another route's, or when it is published
  (`ENVEX_TCP_PORTS`) without an IP allow-list.

  TLS passthrough routes (`sni`) without a port sit on the HTTPS
  entrypoint, next to envex's certificates; routes with names share a
  port, one name each. A name envex serves over HTTPS itself (`tls_hosts`)
  is never passed through.
  """

  alias Envex.{Diagnostic, Workload}
  alias Envex.Control.V1alpha1, as: IR
  alias Envex.Labels.Tcp

  @admin_port 9901

  @spec compile([Workload.t()], keyword()) ::
          {[IR.Service.t()], [IR.TcpRoute.t()], [Diagnostic.t()]}
  def compile(workloads, opts) do
    prefix = Keyword.get(opts, :label_prefix, "edge.")
    network = Keyword.get(opts, :edge_network, "envex_edge")
    published = Keyword.get(opts, :tcp_public, [])
    entrypoints = Keyword.get(opts, :entrypoints, [])
    https = for e <- entrypoints, e[:protocol] == :https, do: e.port
    tls_hosts = MapSet.new(Keyword.get(opts, :tls_hosts, []))

    # Ports never shared (envex's HTTP entrypoints, Envoy's admin), and per
    # shared port whether its catch-all is taken and the names routed there.
    taken = %{
      reserved:
        MapSet.new([@admin_port | for(e <- entrypoints, e.port not in https, do: e.port)]),
      https: https,
      ports: %{}
    }

    {cands, diags} =
      workloads
      |> Enum.filter(&enabled?(&1, prefix))
      |> Enum.sort_by(&{DateTime.to_unix(&1.created_at, :microsecond), &1.id})
      |> Enum.flat_map_reduce([], fn w, ds ->
        {specs, spec_diags} = Tcp.parse(w.labels, prefix)
        spec_diags = Enum.map(spec_diags, &%{&1 | workload: w.name})

        {cs, cds} =
          Enum.reduce(specs, {[], []}, fn spec, {cs, cds} ->
            case candidate(w, spec, network) do
              {:ok, c} -> {[c | cs], cds}
              {:error, d} -> {cs, [d | cds]}
            end
          end)

        {Enum.reverse(cs), ds ++ spec_diags ++ Enum.reverse(cds)}
      end)

    {services, routes, group_diags, _ports} =
      cands
      # Grouped in order of the oldest replica, so the first route on a port keeps it.
      |> Enum.group_by(& &1.service)
      |> Enum.sort_by(fn {_, [first | _]} -> first.order end)
      |> Enum.reduce({[], [], [], taken}, fn {name, [leader | _] = group}, {ss, rs, ds, used} ->
        spec = leader.spec
        ctx = [workload: leader.workload.name, route: "tcp." <> spec.name]
        port = spec.port || List.first(https)
        on_https = port in https
        public = not on_https and port != nil and Envex.TcpPorts.member?(published, port)
        spec = %{spec | port: port}
        # A name envex terminates itself can't also be passed through there.
        terminated = on_https && Enum.find(spec.sni, &MapSet.member?(tls_hosts, &1))

        problem =
          cond do
            port == nil ->
              "tcp.#{spec.name}.sni without a port needs the HTTPS entrypoint, which is off; set tcp.#{spec.name}.port; route held back"

            MapSet.member?(used.reserved, port) ->
              "port #{port} is already in use (envex itself or another TCP route); route held back"

            spec.sni == [] and on_https ->
              "port #{port} is envex's HTTPS port: set tcp.#{spec.name}.sni (the names to pass through); route held back"

            spec.sni == [] and get_in(used, [:ports, port, :catch_all]) ->
              "port #{port} is already in use (envex itself or another TCP route); route held back"

            dup =
                Enum.find(
                  spec.sni,
                  &MapSet.member?(get_in(used, [:ports, port, :names]) || MapSet.new(), &1)
                ) ->
              "#{dup} is already passed through on port #{port} by another TCP route; route held back"

            terminated ->
              "#{terminated} is served over HTTPS by envex (edge.tls); it can't also be passed through; route held back"

            public and spec.ip_allow == [] ->
              "port #{port} is published (ENVEX_TCP_PORTS): set tcp.#{spec.name}.ipallow; route held back"

            true ->
              nil
          end

        if problem do
          {ss, rs, ds ++ [Diagnostic.error(:tcp_route_held, problem, ctx)], used}
        else
          {[service(name, group, leader) | ss],
           [
             %IR.TcpRoute{
               name: name,
               port: spec.port,
               service: name,
               ip_allow: spec.ip_allow,
               public: public,
               sni_hosts: spec.sni,
               servers:
                 if(leader.workload.server, do: [leader.workload.server], else: spec.servers),
               origin: %IR.Origin{provider: to_string(leader.workload.provider), ref: name}
             }
             | rs
           ], ds, claim(used, port, spec.sni)}
        end
      end)

    {Enum.reverse(services), Enum.sort_by(routes, & &1.port), diags ++ group_diags}
  end

  defp claim(used, port, sni) do
    update_in(used, [:ports, Access.key(port, %{catch_all: false, names: MapSet.new()})], fn p ->
      if sni == [],
        do: %{p | catch_all: true},
        else: %{p | names: MapSet.union(p.names, MapSet.new(sni))}
    end)
  end

  defp enabled?(%Workload{labels: labels}, prefix),
    do: String.downcase(labels[prefix <> "enable"] || "") in ~w(true 1 yes on)

  defp candidate(w, spec, default_network) do
    ctx = [workload: w.name, route: "tcp." <> spec.name]
    net = spec.network || default_network

    with {:ok, address} <- address(w, net, ctx),
         {:ok, port} <- port(w, spec, ctx) do
      {:ok,
       %{
         service: service_name(w, spec),
         spec: spec,
         workload: w,
         address: address,
         port: port,
         order: {DateTime.to_unix(w.created_at, :microsecond), w.id}
       }}
    end
  end

  # A route file's or the Connector's TCP route is named after itself.
  defp service_name(%Workload{server: s} = w, spec) when is_binary(s),
    do: "#{s}--" <> service_name(%{w | server: nil}, spec)

  defp service_name(%Workload{group_hint: name}, %{name: name}), do: "tcp-" <> name
  defp service_name(w, spec), do: "#{w.group_hint || w.name}-tcp-#{spec.name}"

  defp address(w, net, ctx) do
    case Map.fetch(w.networks, net) do
      {:ok, ip} ->
        {:ok, ip}

      :error ->
        {:error,
         Diagnostic.error(
           :unreachable,
           "not attached to network #{inspect(net)}, so Envoy cannot reach it",
           ctx
         )}
    end
  end

  defp port(_w, %{target_port: p}, _ctx) when is_integer(p), do: {:ok, p}
  defp port(%Workload{exposed_ports: [p]}, _spec, _ctx), do: {:ok, p}

  defp port(_w, spec, ctx),
    do:
      {:error,
       Diagnostic.error(
         :port_unknown,
         "set tcp.#{spec.name}.target_port (the container's port)",
         ctx
       )}

  defp service(name, group, leader) do
    spec = leader.spec

    %IR.Service{
      name: name,
      protocol: :UPSTREAM_PROTOCOL_HTTP1,
      lb_policy: :LB_POLICY_ROUND_ROBIN,
      endpoints:
        group
        |> Enum.uniq_by(&{&1.address, &1.port})
        |> Enum.reject(&(&1.workload.health == :unhealthy))
        |> Enum.map(fn c ->
          %IR.Endpoint{
            address: c.address,
            port: c.port,
            weight: c.spec.weight,
            health:
              if(c.workload.state == :draining,
                do: :ENDPOINT_HEALTH_DRAINING,
                else: :ENDPOINT_HEALTH_HEALTHY
              ),
            server: c.workload.server || "",
            origin: %IR.Origin{
              provider: to_string(c.workload.provider),
              ref: Workload.short_id(c.workload),
              attributes: %{"name" => c.workload.name}
            }
          }
        end)
        |> Enum.sort_by(&{&1.address, &1.port}),
      origin: %IR.Origin{provider: to_string(leader.workload.provider), ref: name},
      upstream_tls:
        spec.backend_tls &&
          %IR.UpstreamTls{
            sni: spec.backend_tls_servername || "",
            insecure: spec.backend_tls_insecure
          }
    }
  end
end
