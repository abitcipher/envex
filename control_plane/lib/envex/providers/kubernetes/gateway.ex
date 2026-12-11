defmodule Envex.Providers.Kubernetes.Gateway do
  @moduledoc """
  Gateway API objects → route entries, for `Envex.Providers.Kubernetes.Mapper`
  (which turns them into workloads exactly like Ingress paths). Pure.

  * **GatewayClasses** whose `controllerName` is ours (`controller/0`) make
    their **Gateways** ours.
  * A Gateway's **listeners** serve HTTP on port 80 and HTTPS on 443 (envex's
    entrypoints); others are reported and skipped. `allowedRoutes` decides
    which namespaces may attach (Same, All or a Selector).
  * Each match of each rule of an **HTTPRoute** attached to one of our
    listeners (`parentRefs`, `sectionName`, `port`) is a route. Its hosts
    are the route's hostnames intersected with the listener's.
  * **backendRefs** are Services (port required); several share one route,
    in proportion to their `weight`. Another namespace's Service needs a
    **ReferenceGrant** there.
  * **Filters**: request/response header modifiers, `RequestRedirect` and
    `URLRewrite` map to envex options; `RequestMirror` copies requests to
    its Service (`edge.mirror`, with `percent` or `fraction`);
    `ExtensionRef` and unknown filters hold the rule back.
  * `edge.*` annotations on the HTTPRoute add envex options (rate limits,
    sign-in, ...); the spec wins where both say something.
  * A **TCPRoute** (v1alpha2) attached to a `TCP` listener forwards the
    listener's port (1024 and up) to its backends: an envex TCP route
    (`Envex.Labels.Tcp`). A port published with `ENVEX_TCP_PORTS` needs an
    `edge.ipallow` annotation, as for labels.
  * A **TLSRoute** (v1) attached to a `TLS` listener in `Passthrough` mode
    forwards connections for its hostnames (SNI) still encrypted: a TCP
    route with `sni`. On port 443 it sits next to envex's HTTPS sites;
    another port follows the TCP listener rules.
  * A **GRPCRoute** is read the same way, to backends spoken to over
    HTTP/2 (`protocol=grpc`): a method match is a path (`/service/method`),
    its filters are the header modifiers and `RequestMirror`.
  """

  alias Envex.Diagnostic

  @group "gateway.networking.k8s.io"
  @controller "envex.io/gateway-controller"
  @ports %{"HTTP" => 80, "HTTPS" => 443}
  # Set from the HTTPRoute, never from annotations.
  @owned ~w(host port path path.exact path.regex service network weight tls tls.redirect
            redirect redirect.code redirect.scheme redirect.host redirect.port redirect.path
            redirect.prefix backend.host backend.path)
  # The route kinds envex serves on a listener, and how it names them.
  @route_kinds %{
    "HTTP" => ["HTTPRoute", "GRPCRoute"],
    "HTTPS" => ["HTTPRoute", "GRPCRoute"],
    "TCP" => ["TCPRoute"],
    "TLS" => ["TLSRoute"],
    "UDP" => ["UDPRoute"]
  }
  @kinds %{
    http: %{kind: "HTTPRoute", source: "httproute", base: "hr-"},
    grpc: %{kind: "GRPCRoute", source: "grpcroute", base: "gr-"},
    tcp: %{kind: "TCPRoute", source: "tcproute", base: "tr-"},
    tls: %{kind: "TLSRoute", source: "tlsroute", base: "tl-"},
    udp: %{kind: "UDPRoute", source: "udproute", base: "ur-"}
  }
  # TCPRoute annotations: these TCP route options (Envex.Labels.Tcp).
  @tcp_options ~w(ipallow backend.tls backend.tls.servername backend.tls.insecure servers)
  # UDPRoute annotations: these UDP route options.
  @udp_options ~w(ipallow idle_timeout servers)

  @doc "The `controllerName` envex answers for."
  def controller, do: @controller

  @doc "Annotation keys the HTTPRoute's spec owns."
  def owned, do: @owned

  @type objects :: %{
          optional(:gatewayclasses) => [map()],
          optional(:gateways) => [map()],
          optional(:httproutes) => [map()],
          optional(:grpcroutes) => [map()],
          optional(:tcproutes) => [map()],
          optional(:referencegrants) => [map()],
          optional(:namespaces) => [map()]
        }

  @doc """
  `{entries, diagnostics}`. An entry is
  `%{namespace, service, port_ref, name, origin, source, created_at, options,
  weights}` (the Service backend: its namespace, name and port; `weights`,
  when several backends share the route, `%{{ns, svc, port} => weight}`);
  a redirect has `service: nil`. Options: `:controller`, `:prefix`.
  """
  @spec routes(objects(), keyword()) :: {[map()], [Diagnostic.t()]}
  def routes(objects, opts \\ []) do
    r = analyze(objects, opts)
    {r.entries, r.diagnostics}
  end

  @doc """
  What `routes/2` finds, and the verdicts the status writer
  (`Envex.Providers.Kubernetes.GatewayStatus`) and the certificate sync need:

    * `entries`, `diagnostics`: as `routes/2`;
    * `classes`: the names of our GatewayClasses;
    * `gateways`: `%{{ns, name} => [listener]}` for every listener of our
      Gateways, each `%{name, accepted, resolved, routed, secret, attached,
      hosts}`: `accepted`/`resolved` are `:ok` or `{reason, message}`,
      `routed` whether routes attach to it, `secret` its certificate
      `{ns, name}` (or nil), `attached` how many HTTPRoutes attach, `hosts`
      the hosts they serve on it;
    * `routes`: `%{{ns, name} => %{parents, resolved, invalid}}` for every
      HTTPRoute: `parents` one `%{ref, accepted}` per parentRef naming one
      of our Gateways, `resolved` `:ok` or `{reason, message}` (backends),
      `invalid` the messages of rules held back;
    * `grpcroutes`, `tcproutes`: the same for every GRPCRoute and TCPRoute;
    * `certificates`: `[%{namespace, secret, hosts}]`, the Secrets HTTPS
      listeners name, with the hosts served on them
      (`Envex.Providers.Kubernetes.Certs.sync/3`).

  Options: `:controller`, `:prefix`, `:secrets` (Secrets are read: the
  objects' `:secrets` are the TLS Secrets there are).
  """
  def analyze(objects, opts \\ []) do
    controller = Keyword.get(opts, :controller, @controller)
    prefix = Keyword.get(opts, :prefix, "edge.")

    classes =
      for c <- Map.get(objects, :gatewayclasses, []),
          get_in(c, ["spec", "controllerName"]) == controller,
          into: MapSet.new(),
          do: get_in(c, ["metadata", "name"])

    namespaces =
      Map.new(Map.get(objects, :namespaces, []), fn n ->
        {get_in(n, ["metadata", "name"]), get_in(n, ["metadata", "labels"]) || %{}}
      end)

    grants = Map.get(objects, :referencegrants, [])

    gctx = %{
      namespaces: namespaces,
      grants: grants,
      secrets:
        if(Keyword.get(opts, :secrets, false),
          do: MapSet.new(Map.get(objects, :secrets, []), &key/1),
          else: nil
        )
    }

    {verdicts, gw_diags} =
      Map.get(objects, :gateways, [])
      |> Enum.filter(&MapSet.member?(classes, get_in(&1, ["spec", "gatewayClassName"])))
      |> Enum.sort_by(&key/1)
      |> Enum.reduce({%{}, []}, fn gw, {acc, ds} ->
        {listeners, d} = listeners(gw, gctx)
        {Map.put(acc, key(gw), listeners), ds ++ d}
      end)

    # Listeners routes may attach to, by Gateway.
    gateways = Map.new(verdicts, fn {k, ls} -> {k, Enum.filter(ls, & &1.routed)} end)

    rctx = %{
      grants: grants,
      prefix: prefix,
      services:
        if(Map.has_key?(objects, :services),
          do: MapSet.new(objects.services, &key/1),
          else: nil
        )
    }

    {entries, diags, routes} = xroutes(:http, Map.get(objects, :httproutes, []), gateways, rctx)

    {g_entries, g_diags, grpcroutes} =
      xroutes(:grpc, Map.get(objects, :grpcroutes, []), gateways, rctx)

    {t_entries, t_diags, tcproutes} =
      xroutes(:tcp, Map.get(objects, :tcproutes, []), gateways, rctx)

    {l_entries, l_diags, tlsroutes} =
      xroutes(:tls, Map.get(objects, :tlsroutes, []), gateways, rctx)

    {u_entries, u_diags, udproutes} =
      xroutes(:udp, Map.get(objects, :udproutes, []), gateways, rctx)

    verdicts =
      attach(
        verdicts,
        Map.values(routes) ++
          Map.values(grpcroutes) ++
          Map.values(tcproutes) ++ Map.values(tlsroutes) ++ Map.values(udproutes)
      )

    %{
      entries: entries ++ g_entries ++ t_entries ++ l_entries ++ u_entries,
      diagnostics: gw_diags ++ diags ++ g_diags ++ t_diags ++ l_diags ++ u_diags,
      classes: MapSet.to_list(classes),
      gateways: verdicts,
      routes: routes,
      grpcroutes: grpcroutes,
      tcproutes: tcproutes,
      tlsroutes: tlsroutes,
      udproutes: udproutes,
      certificates: certificate_refs(verdicts)
    }
  end

  defp xroutes(kind, objs, gateways, rctx) do
    objs
    |> Enum.sort_by(&{created(&1), key(&1)})
    |> Enum.reduce({[], [], %{}}, fn obj, {acc, dacc, racc} ->
      {es, ds, verdict} =
        if kind in [:tcp, :tls, :udp],
          do: tcproute(kind, obj, gateways, rctx),
          else: xroute(kind, obj, gateways, rctx)

      {acc ++ es, dacc ++ ds, Map.put(racc, key(obj), verdict)}
    end)
  end

  # Counts the routes attached to each listener and the hosts they serve.
  defp attach(verdicts, routes) do
    on =
      for r <- routes,
          p <- r.parents,
          {gw, lname, hosts} <- p.listeners,
          reduce: %{} do
        acc ->
          Map.update(acc, {gw, lname}, {1, hosts}, fn {n, hs} -> {n + 1, hs ++ hosts} end)
      end

    Map.new(verdicts, fn {gw, ls} ->
      {gw,
       Enum.map(ls, fn l ->
         {n, hosts} = Map.get(on, {gw, l.name}, {0, []})
         %{l | attached: n, hosts: hosts |> Enum.uniq() |> Enum.sort()}
       end)}
    end)
  end

  defp certificate_refs(verdicts) do
    for {_gw, ls} <- verdicts,
        l <- ls,
        l.secret != nil,
        h <- l.hosts,
        h != "*" do
      {l.secret, h}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{ns, name}, hosts} ->
      %{namespace: ns, secret: name, hosts: hosts |> Enum.uniq() |> Enum.sort()}
    end)
    |> Enum.sort_by(&{&1.namespace, &1.secret})
  end

  @doc "Whether a Gateway belongs to one of our GatewayClasses."
  def ours?(gw, gatewayclasses, controller \\ @controller) do
    class = get_in(gw, ["spec", "gatewayClassName"])

    Enum.any?(
      gatewayclasses,
      &(get_in(&1, ["metadata", "name"]) == class and
          get_in(&1, ["spec", "controllerName"]) == controller)
    )
  end

  # ── Gateways ───────────────────────────────────────────────────────────────

  # Every listener, `%{gateway, name, port, tls, hostname, allowed, routed,
  # accepted, resolved, secret, attached, hosts}`; `routed` ones serve
  # routes. Problems as diagnostics too.
  defp listeners(gw, gctx) do
    {ns, name} = key(gw)
    where = "gateway #{ns}/#{name}"

    (get_in(gw, ["spec", "listeners"]) || [])
    |> Enum.reduce({[], []}, fn l, {acc, ds} ->
      ctx = [workload: where, route: l["name"]]
      protocol = l["protocol"]

      accepted =
        cond do
          protocol == "TCP" ->
            tcp_port(l["port"])

          protocol == "UDP" ->
            udp_port(l["port"])

          protocol == "TLS" and get_in(l, ["tls", "mode"]) != "Passthrough" ->
            {"UnsupportedValue", "TLS listeners are served in Passthrough mode only"}

          # Passthrough on 443: next to envex's HTTPS sites.
          protocol == "TLS" and l["port"] == 443 ->
            :ok

          protocol == "TLS" ->
            tcp_port(l["port"])

          not Map.has_key?(@ports, protocol) ->
            {"UnsupportedProtocol",
             "protocol #{protocol} is not supported (HTTP, HTTPS, TLS, TCP and UDP are)"}

          l["port"] != @ports[protocol] ->
            {"PortUnavailable",
             "#{protocol} is served on port #{@ports[protocol]}, not #{l["port"]}"}

          protocol == "HTTPS" and get_in(l, ["tls", "mode"]) == "Passthrough" ->
            {"UnsupportedValue", "TLS passthrough is not supported (Terminate is)"}

          true ->
            :ok
        end

      supported = Map.get(@route_kinds, protocol, [])
      route_kinds = route_kinds(supported, get_in(l, ["allowedRoutes", "kinds"]))

      kinds =
        if route_kinds != [] or supported == [],
          do: :ok,
          else:
            {"InvalidRouteKinds",
             "allowedRoutes.kinds includes none of #{Enum.join(supported, ", ")}"}

      {secret, cert} =
        if accepted == :ok, do: listener_cert(l, ns, gctx), else: {nil, :ok}

      routed = accepted == :ok and kinds == :ok

      listener = %{
        gateway: {ns, name},
        name: l["name"],
        port: l["port"],
        tls: protocol == "HTTPS",
        hostname:
          if(protocol not in ["TCP", "UDP"] and l["hostname"],
            do: String.downcase(l["hostname"])
          ),
        allowed: allowed(get_in(l, ["allowedRoutes", "namespaces"]), ns, gctx.namespaces),
        kinds: route_kinds,
        routed: routed,
        accepted: accepted,
        resolved: if(kinds == :ok, do: cert, else: kinds),
        secret: secret,
        attached: 0,
        hosts: []
      }

      new_ds =
        case {accepted, kinds, cert} do
          {{_, why}, _, _} ->
            [Diagnostic.warning(:gateway_listener, "listener skipped: " <> why, ctx)]

          {_, {_, why}, _} ->
            [Diagnostic.warning(:gateway_listener, "listener skipped: " <> why, ctx)]

          {_, _, {_, why}} ->
            [Diagnostic.warning(:gateway_listener, why, ctx)]

          _ ->
            []
        end

      {acc ++ [listener], ds ++ new_ds}
    end)
  end

  # A TCP listener's port: Envoy listens on it itself, unprivileged, next
  # to its own ports.
  defp tcp_port(port) do
    cond do
      not is_integer(port) or port < 1024 or port > 65_535 ->
        {"PortUnavailable",
         "TCP and TLS listeners need port 443 (TLS only) or a port from 1024 to 65535, not #{port}"}

      port in Envex.TcpPorts.reserved() ->
        {"PortUnavailable", "port #{port} is envex's own"}

      true ->
        :ok
    end
  end

  # The Secret of an HTTPS listener (its first certificateRef):
  # `{{ns, name} | nil, :ok | {reason, message}}`. Without certificateRefs
  # its hosts get certificates from envex (ACME).
  defp listener_cert(%{"protocol" => "HTTPS"} = l, gw_ns, gctx) do
    case get_in(l, ["tls", "certificateRefs"]) || [] do
      [] ->
        {nil, :ok}

      [ref | _] ->
        ns = ref["namespace"] || gw_ns
        name = ref["name"]
        acme = "; its hosts get certificates from envex (ACME)"

        cond do
          (ref["group"] || "") != "" or (ref["kind"] || "Secret") != "Secret" ->
            {nil,
             {"InvalidCertificateRef",
              "certificateRef #{ref["kind"]} #{name}: only Secrets are supported" <> acme}}

          ns != gw_ns and not granted?(gctx.grants, {"Gateway", gw_ns}, {"Secret", ns, name}) ->
            {nil,
             {"RefNotPermitted",
              "Secret #{ns}/#{name}: no ReferenceGrant in #{ns} allows it" <> acme}}

          gctx.secrets == nil ->
            {nil,
             {"InvalidCertificateRef",
              "envex doesn't read Secrets (ENVEX_INGRESS_SECRETS=true turns it on)" <> acme}}

          not MapSet.member?(gctx.secrets, {ns, name}) ->
            {nil,
             {"InvalidCertificateRef",
              "Secret #{ns}/#{name} not found (or not of type kubernetes.io/tls)"}}

          true ->
            {{ns, name}, :ok}
        end
    end
  end

  defp listener_cert(_l, _ns, _gctx), do: {nil, :ok}

  # The route kinds a listener takes (allowedRoutes.kinds; both by default).
  defp route_kinds(supported, nil), do: supported
  defp route_kinds(supported, []), do: supported

  defp route_kinds(supported, kinds),
    do:
      Enum.filter(supported, fn k ->
        Enum.any?(kinds, &(&1["kind"] == k and (&1["group"] || @group) == @group))
      end)

  # Which route namespaces a listener accepts: fn ns -> boolean.
  defp allowed(nil, gw_ns, _), do: &(&1 == gw_ns)

  defp allowed(spec, gw_ns, namespaces) do
    case spec["from"] || "Same" do
      "All" ->
        fn _ -> true end

      "Selector" ->
        sel = spec["selector"] || %{}
        fn ns -> Map.has_key?(namespaces, ns) and selects?(sel, namespaces[ns]) end

      _ ->
        &(&1 == gw_ns)
    end
  end

  @doc false
  # A Kubernetes label selector (matchLabels and matchExpressions).
  def selects?(sel, labels) do
    Enum.all?(sel["matchLabels"] || %{}, fn {k, v} -> labels[k] == v end) and
      Enum.all?(sel["matchExpressions"] || [], fn e ->
        values = e["values"] || []

        case e["operator"] do
          "In" -> Map.has_key?(labels, e["key"]) and labels[e["key"]] in values
          "NotIn" -> not (Map.has_key?(labels, e["key"]) and labels[e["key"]] in values)
          "Exists" -> Map.has_key?(labels, e["key"])
          "DoesNotExist" -> not Map.has_key?(labels, e["key"])
          _ -> false
        end
      end)
  end

  # ── HTTPRoutes and GRPCRoutes ──────────────────────────────────────────────

  # `{entries, diagnostics, verdict}`.
  defp xroute(kind, hr, gateways, rctx) do
    {ns, name} = key(hr)
    k = @kinds[kind]
    where = "#{k.source} #{ns}/#{name}"
    base = k.base <> route_base("#{ns}-#{name}")

    route_hosts =
      Enum.map(get_in(hr, ["spec", "hostnames"]) || [], &String.downcase/1)

    # Our parents: [{listener, hosts}]
    {attached, parent_diags, parent_verdicts} =
      parents(hr, ns, gateways, route_hosts, where, k.kind)

    verdict = %{parents: parent_verdicts, resolved: :ok, invalid: []}

    if attached == [] do
      {[], parent_diags, verdict}
    else
      # host => serve on HTTP, HTTPS or both
      modes =
        for {l, hosts} <- attached, h <- hosts, reduce: %{} do
          acc -> Map.update(acc, h, MapSet.new([l.tls]), &MapSet.put(&1, l.tls))
        end

      groups =
        modes
        |> Enum.group_by(
          fn {_h, set} ->
            case {MapSet.member?(set, false), MapSet.member?(set, true)} do
              {true, true} -> :both
              {false, true} -> :https
              _ -> :http
            end
          end,
          &elem(&1, 0)
        )
        |> Enum.sort()

      {annotations, ann_diags} = annotations(hr, kind, rctx.prefix, where)

      ctx = %{
        kind: kind,
        ns: ns,
        name: name,
        where: where,
        base: base,
        created: created(hr),
        grants: rctx.grants,
        services: rctx.services,
        groups: groups,
        annotations: annotations
      }

      {entries, rule_diags, issues} =
        (get_in(hr, ["spec", "rules"]) || [])
        |> Enum.with_index()
        |> Enum.map(fn {rule, ri} -> rule(rule, ri, ctx) end)
        |> Enum.reduce({[], [], []}, fn {es, ds, is}, {acc, dacc, iacc} ->
          {acc ++ es, dacc ++ ds, iacc ++ is}
        end)

      verdict = %{
        verdict
        | resolved:
            Enum.find_value(issues, :ok, fn
              {:refs, reason, why} -> {reason, why}
              _ -> nil
            end),
          invalid: for({:invalid, why} <- issues, do: why) |> Enum.uniq()
      }

      {entries, parent_diags ++ ann_diags ++ rule_diags, verdict}
    end
  end

  # A UDP listener's port: UDP ports are separate from TCP ones; the
  # WireGuard tunnel's is taken.
  defp udp_port(port) do
    cond do
      not is_integer(port) or port < 1024 or port > 65_535 ->
        {"PortUnavailable", "UDP listeners need a port from 1024 to 65535, not #{port}"}

      port in Envex.UdpPorts.reserved() ->
        {"PortUnavailable", "UDP port #{port} is envex's own (the tunnel)"}

      true ->
        :ok
    end
  end

  # `{entries, diagnostics, verdict}`: one TCP route per port the TCPRoute
  # (or TLSRoute) attaches to, to the backends of its (first) rule. A
  # TLSRoute's route passes its hostnames through (`sni`); on 443 it has no
  # port of its own (the HTTPS entrypoint's). A UDPRoute makes UDP routes.
  defp tcproute(kind, tr, gateways, rctx) do
    {ns, name} = key(tr)
    k = @kinds[kind]
    where = "#{k.source} #{ns}/#{name}"
    base = k.base <> route_base("#{ns}-#{name}")

    route_hosts =
      if kind == :tls,
        do: Enum.map(get_in(tr, ["spec", "hostnames"]) || [], &String.downcase/1),
        else: []

    {attached, parent_diags, parent_verdicts} =
      parents(tr, ns, gateways, route_hosts, where, k.kind)

    verdict = %{parents: parent_verdicts, resolved: :ok, invalid: []}

    if attached == [] do
      {[], parent_diags, verdict}
    else
      {annotations, ann_diags} = annotations(tr, kind, rctx.prefix, where)
      dctx = [workload: where, route: base]

      ctx = %{
        kind: kind,
        ns: ns,
        name: name,
        where: where,
        grants: rctx.grants,
        services: rctx.services
      }

      {rule, extra} =
        case get_in(tr, ["spec", "rules"]) || [] do
          [] -> {%{}, []}
          [r | more] -> {r, more}
        end

      {extra_diags, extra_issues} =
        if extra == [] do
          {[], []}
        else
          why =
            "only the first rule is served (#{if kind == :udp, do: "UDP datagrams", else: "TCP connections"} can't be told apart)"

          {[Diagnostic.warning(:gateway_unsupported, why, dctx)], [{:invalid, why}]}
        end

      {entries, diags, issues} =
        case backends(rule["backendRefs"] || [], :forward, ctx, dctx) do
          {:ok, backends, bdiags, issues} ->
            weights =
              if length(backends) > 1,
                do: Map.new(backends, &{{&1.ns, &1.svc, &1.port}, &1.weight}),
                else: nil

            # Per port, the names served there (TLSRoutes).
            ports =
              attached
              |> Enum.group_by(fn {l, _} -> l.port end, fn {_, hosts} -> hosts end)
              |> Enum.map(fn {port, hs} ->
                {port, hs |> List.flatten() |> Enum.uniq() |> Enum.sort()}
              end)
              |> Enum.sort()

            entries =
              for {port, hosts} <- ports, b <- backends do
                %{
                  kind: if(kind == :udp, do: :udp, else: :tcp),
                  name: "#{base}-#{port}",
                  origin: "#{k.kind} #{ns}/#{name}",
                  created_at: created(tr),
                  namespace: b.ns,
                  service: b.svc,
                  port_ref: b.port,
                  source: "#{b.ns}/#{b.svc}",
                  weights: weights,
                  options: stream_options(kind, annotations, port, hosts)
                }
              end

            {entries, bdiags, issues}

          {:error, ds, issues} ->
            {[], ds, issues}
        end

      issues = issues ++ extra_issues

      verdict = %{
        verdict
        | resolved:
            Enum.find_value(issues, :ok, fn
              {:refs, reason, why} -> {reason, why}
              _ -> nil
            end),
          invalid: for({:invalid, why} <- issues, do: why) |> Enum.uniq()
      }

      {entries, parent_diags ++ ann_diags ++ extra_diags ++ diags, verdict}
    end
  end

  # A TCP route's options: its port, or for a TLSRoute the names it passes
  # through (on 443 without a port: the HTTPS entrypoint's).
  defp stream_options(kind, annotations, port, _hosts) when kind in [:tcp, :udp],
    do: Map.put(annotations, "port", Integer.to_string(port))

  defp stream_options(:tls, annotations, 443, hosts),
    do: Map.put(annotations, "sni", Enum.join(hosts, ","))

  defp stream_options(:tls, annotations, port, hosts),
    do:
      Map.merge(annotations, %{"sni" => Enum.join(hosts, ","), "port" => Integer.to_string(port)})

  # `{[{listener, hosts}], diagnostics, [parent verdict]}`; a verdict is
  # `%{ref, accepted (:ok | {reason, message}), listeners: [{gw, name, hosts}]}`.
  defp parents(hr, ns, gateways, route_hosts, where, route_kind) do
    (get_in(hr, ["spec", "parentRefs"]) || [])
    |> Enum.reduce({[], [], []}, fn ref, {acc, ds, vs} ->
      gw_key = {ref["namespace"] || ns, ref["name"]}

      cond do
        (ref["group"] || @group) != @group or (ref["kind"] || "Gateway") != "Gateway" ->
          {acc, ds, vs}

        not Map.has_key?(gateways, gw_key) ->
          # Not one of ours: another controller's business.
          {acc, ds, vs}

        true ->
          {gns, gname} = gw_key
          ctx = [workload: where, route: "gateway #{gns}/#{gname}"]

          candidates =
            Enum.filter(gateways[gw_key], fn l ->
              ref["sectionName"] in [nil, l.name] and ref["port"] in [nil, l.port]
            end)

          permitted = Enum.filter(candidates, &(&1.allowed.(ns) and route_kind in &1.kinds))

          matched =
            for l <- permitted,
                hosts = intersect(route_hosts, l.hostname),
                hosts != [],
                do: {l, hosts}

          rejected =
            cond do
              candidates == [] ->
                {"NoMatchingParent",
                 "no listener of gateway #{gns}/#{gname} matches this parentRef"}

              permitted == [] ->
                {"NotAllowedByListeners",
                 "gateway #{gns}/#{gname} doesn't allow #{route_kind}s from namespace #{ns}"}

              matched == [] ->
                {"NoMatchingListenerHostname",
                 "no hostname in common with the listeners of gateway #{gns}/#{gname}"}

              true ->
                nil
            end

          case rejected do
            nil ->
              v = %{
                ref: ref,
                accepted: :ok,
                listeners: for({l, hosts} <- matched, do: {gw_key, l.name, hosts})
              }

              {acc ++ matched, ds, vs ++ [v]}

            {_reason, why} = r ->
              {acc, ds ++ [Diagnostic.warning(:gateway_parent, why, ctx)],
               vs ++ [%{ref: ref, accepted: r, listeners: []}]}
          end
      end
    end)
  end

  @doc """
  The hosts a route serves on a listener: its hostnames intersected with
  the listener's hostname (either may be absent: any host, `"*"`).
  """
  def intersect([], nil), do: ["*"]
  def intersect([], listener), do: [listener]
  def intersect(route_hosts, nil), do: Enum.uniq(route_hosts)

  def intersect(route_hosts, listener) do
    route_hosts
    |> Enum.flat_map(fn h ->
      cond do
        h == listener -> [h]
        wildcard_covers?(listener, h) -> [h]
        wildcard_covers?(h, listener) -> [listener]
        true -> []
      end
    end)
    |> Enum.uniq()
  end

  # "*.example.com" covers "a.example.com", "a.b.example.com" and
  # "*.a.example.com"; never "example.com".
  defp wildcard_covers?("*." <> suffix, host),
    do: host != "*." <> suffix and String.ends_with?(host, "." <> suffix)

  defp wildcard_covers?(_, _), do: false

  # ── rules ──────────────────────────────────────────────────────────────────

  # `{entries, diagnostics, issues}`; an issue is `{:refs, reason, message}`
  # (a backend can't be resolved) or `{:invalid, message}` (held back).
  defp rule(rule, ri, ctx) do
    rule_name = "#{ctx.base}-#{ri}"
    dctx = [workload: ctx.where, route: rule_name]

    {mirror_fs, other_fs} =
      Enum.split_with(rule["filters"] || [], &(&1["type"] == "RequestMirror"))

    with {:ok, filter_opts, kind, fdiags} <- filters(other_fs, ctx.kind, dctx),
         {:ok, backends, bdiags, issues} <- backends(rule["backendRefs"] || [], kind, ctx, dctx),
         {:ok, timeout} <- timeout(get_in(rule, ["timeouts", "request"]), dctx) do
      {full_path, filter_opts} = Map.pop(filter_opts, "__full_path")

      {mirror_entries, mirror_opts, mirror_diags, mirror_issues} =
        mirrors(mirror_fs, kind, rule_name, ctx, dctx)

      filter_opts = Map.merge(filter_opts, mirror_opts)
      fdiags = fdiags ++ mirror_diags
      issues = issues ++ mirror_issues

      filter_opts =
        if ctx.kind == :grpc, do: Map.put(filter_opts, "protocol", "grpc"), else: filter_opts

      r = %{
        name: rule_name,
        opts: filter_opts,
        kind: kind,
        backends: backends,
        timeout: timeout,
        full_path: full_path != nil,
        many: length(ctx.groups) > 1
      }

      {entries, mdiags, mwhy} =
        (rule["matches"] || [%{}])
        |> Enum.with_index()
        |> Enum.reduce({[], [], []}, fn {m, mi}, {es, ds, ws} ->
          problem =
            case match_options(ctx.kind, m) do
              {:ok, match_opts} ->
                case match_problem(match_opts, r) do
                  nil -> {:ok, match_opts}
                  why -> why
                end

              {:error, why} ->
                why
            end

          case problem do
            {:ok, match_opts} ->
              {es ++ Enum.flat_map(ctx.groups, &match_entries(match_opts, mi, &1, r, ctx)), ds,
               ws}

            why ->
              {es, ds ++ [Diagnostic.error(:gateway_invalid, why <> "; match skipped", dctx)],
               ws ++ [{:invalid, why}]}
          end
        end)

      # Mirror services only when the rule is served.
      entries = if entries == [], do: [], else: entries ++ mirror_entries
      {entries, fdiags ++ bdiags ++ mdiags, issues ++ mwhy}
    else
      {:error, ds} -> {[], ds, issues_of(ds)}
      {:error, ds, issues} -> {[], ds, issues}
    end
  end

  # A rule held back (unsupported filter, invalid timeout): its messages.
  defp issues_of(ds), do: Enum.map(ds, &{:invalid, &1.message})

  defp match_problem(match_opts, r) do
    exact = Map.has_key?(match_opts, "path.exact")
    regex = Map.has_key?(match_opts, "path.regex")

    cond do
      r.full_path and not exact ->
        "URLRewrite ReplaceFullPath is supported with Exact path matches only"

      regex and
          (Map.has_key?(r.opts, "backend.path") or Map.has_key?(r.opts, "redirect.prefix")) ->
        "ReplacePrefixMatch needs a PathPrefix or Exact match, not a regular expression"

      true ->
        nil
    end
  end

  defp match_entries(match_opts, mi, {mode, hosts}, r, ctx) do
    suffix = if r.many, do: %{http: "h", https: "s", both: "b"}[mode], else: ""
    name = "#{r.name}-#{mi}#{suffix}"

    tls =
      case mode do
        :http -> %{}
        :https -> %{"tls" => "true"}
        :both -> %{"tls" => "true", "tls.redirect" => "false"}
      end

    options =
      ctx.annotations
      |> Map.merge(r.opts)
      |> Map.merge(match_opts)
      |> Map.merge(tls)
      |> Map.merge(if(r.timeout, do: %{"timeout" => r.timeout}, else: %{}))
      |> Map.put("host", Enum.join(Enum.sort(hosts), ","))
      |> exact_redirect(match_opts)

    base = %{
      name: name,
      origin: "#{@kinds[ctx.kind].kind} #{ctx.ns}/#{ctx.name}",
      created_at: ctx.created,
      weights: nil
    }

    case r.kind do
      :redirect ->
        [
          Map.merge(base, %{
            namespace: ctx.ns,
            service: nil,
            port_ref: nil,
            source: "#{@kinds[ctx.kind].source}:#{ctx.ns}/#{ctx.name}",
            options: Map.put(options, "service", service_name(name))
          })
        ]

      :forward ->
        weights =
          if length(r.backends) > 1,
            do: Map.new(r.backends, &{{&1.ns, &1.svc, &1.port}, &1.weight}),
            else: nil

        for b <- r.backends do
          Map.merge(base, %{
            namespace: b.ns,
            service: b.svc,
            port_ref: b.port,
            source: "#{b.ns}/#{b.svc}",
            weights: weights,
            options: Map.put(options, "service", service_name(name))
          })
        end
    end
  end

  # With an Exact match the "prefix" is the whole path.
  defp exact_redirect(options, %{"path.exact" => _}) do
    case Map.pop(options, "redirect.prefix") do
      {nil, o} -> o
      {p, o} -> Map.put(o, "redirect.path", p)
    end
  end

  defp exact_redirect(options, _), do: options

  # A service name for the IR: letters, digits, '.', '_', '-', at most 63.
  defp service_name(route_name) when byte_size(route_name) <= 63, do: route_name

  defp service_name(route_name),
    do: binary_part(route_name, 0, 56) <> "-" <> hash(route_name)

  # ── matches ────────────────────────────────────────────────────────────────

  @doc false
  # One HTTPRouteMatch → route options (path, headers, query, method).
  def match_options(m), do: match_options(:http, m)

  # One GRPCRouteMatch → route options: the method is a path
  # (`/package.Service/Method`), headers as for HTTP.
  def match_options(:grpc, m) do
    with {:ok, path} <- grpc_path(m["method"]),
         {:ok, headers} <- value_options(m["headers"] || [], "match.header.", &String.downcase/1) do
      {:ok, Map.merge(path, headers)}
    end
  end

  def match_options(:http, m) do
    with {:ok, path} <- path_options(m["path"]),
         {:ok, headers} <- value_options(m["headers"] || [], "match.header.", &String.downcase/1),
         {:ok, query} <- value_options(m["queryParams"] || [], "match.query.", & &1) do
      method = if m["method"], do: %{"match.method" => m["method"]}, else: %{}
      {:ok, path |> Map.merge(headers) |> Map.merge(query) |> Map.merge(method)}
    end
  end

  defp grpc_path(nil), do: {:ok, %{"path" => "/"}}

  defp grpc_path(m) do
    service = m["service"]
    method = m["method"]

    case m["type"] || "Exact" do
      "Exact" ->
        case {service, method} do
          {nil, nil} -> {:ok, %{"path" => "/"}}
          {s, nil} -> {:ok, %{"path.regex" => "/" <> Regex.escape(s) <> "/[^/]+"}}
          {nil, me} -> {:ok, %{"path.regex" => "/[^/]+/" <> Regex.escape(me)}}
          {s, me} -> {:ok, %{"path.exact" => "/#{s}/#{me}"}}
        end

      "RegularExpression" ->
        {:ok, %{"path.regex" => "/" <> (service || "[^/]+") <> "/" <> (method || "[^/]+")}}

      other ->
        {:error, "unknown method match type #{inspect(other)}"}
    end
  end

  defp path_options(nil), do: {:ok, %{"path" => "/"}}

  defp path_options(p) do
    value = p["value"] || "/"

    case p["type"] || "PathPrefix" do
      "PathPrefix" -> {:ok, %{"path" => value}}
      "Exact" -> {:ok, %{"path.exact" => value}}
      "RegularExpression" -> {:ok, %{"path.regex" => value}}
      other -> {:error, "unknown path match type #{inspect(other)}"}
    end
  end

  # Header / query matches; the first of a repeated name wins.
  defp value_options(list, prefix, normalize) do
    list
    |> Enum.uniq_by(&normalize.(&1["name"] || ""))
    |> Enum.reduce_while({:ok, %{}}, fn v, {:ok, acc} ->
      n = normalize.(v["name"] || "")

      case v["type"] || "Exact" do
        "Exact" ->
          {:cont, {:ok, Map.put(acc, prefix <> n, v["value"] || "")}}

        "RegularExpression" ->
          {:cont, {:ok, Map.put(acc, prefix <> n <> ".regex", v["value"] || "")}}

        other ->
          {:halt, {:error, "unknown match type #{inspect(other)} for #{n}"}}
      end
    end)
  end

  # ── filters ────────────────────────────────────────────────────────────────

  # `{:ok, options, :forward | :redirect, diagnostics}` or `{:error, [diag]}`.
  defp filters(filters, route_kind, ctx) do
    Enum.reduce_while(filters, {:ok, %{}, :forward, []}, fn f, {:ok, opts, kind, ds} ->
      result =
        if route_kind == :grpc and f["type"] in ["RequestRedirect", "URLRewrite"],
          do: {:error, "filter #{f["type"]} is not part of GRPCRoute"},
          else: filter(f["type"], f)

      case result do
        {:ok, more} ->
          {:cont, {:ok, Map.merge(opts, more), kind, ds}}

        {:redirect, more} ->
          {:cont, {:ok, Map.merge(opts, more), :redirect, ds}}

        {:error, why} ->
          {:halt,
           {:error, [Diagnostic.error(:gateway_unsupported, why <> "; rule held back", ctx)]}}
      end
    end)
    |> case do
      {:ok, opts, :redirect, ds} ->
        if Map.has_key?(opts, "backend.host") or Map.has_key?(opts, "backend.path"),
          do:
            {:error,
             [
               Diagnostic.error(
                 :gateway_invalid,
                 "RequestRedirect and URLRewrite can't be used together; rule held back",
                 ctx
               )
             ]},
          else: {:ok, opts, :redirect, ds}

      other ->
        other
    end
  end

  defp filter("RequestHeaderModifier", f),
    do: {:ok, header_modifier(f["requestHeaderModifier"] || %{}, "headers.request.")}

  defp filter("ResponseHeaderModifier", f),
    do: {:ok, header_modifier(f["responseHeaderModifier"] || %{}, "headers.response.")}

  defp filter("RequestRedirect", f) do
    r = f["requestRedirect"] || %{}

    path =
      case r["path"] do
        %{"type" => "ReplaceFullPath", "replaceFullPath" => p} -> %{"redirect.path" => p}
        %{"type" => "ReplacePrefixMatch", "replacePrefixMatch" => p} -> %{"redirect.prefix" => p}
        _ -> %{}
      end

    opts =
      %{
        "redirect.scheme" => r["scheme"],
        "redirect.host" => r["hostname"],
        "redirect.port" => r["port"] && to_string(r["port"]),
        "redirect.code" => to_string(r["statusCode"] || 302)
      }
      |> Map.merge(path)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    if map_size(opts) == 1,
      do:
        {:error,
         "RequestRedirect sets no scheme, hostname, port or path: clients would loop back here"},
      else: {:redirect, opts}
  end

  defp filter("URLRewrite", f) do
    r = f["urlRewrite"] || %{}

    path =
      case r["path"] do
        %{"type" => "ReplacePrefixMatch", "replacePrefixMatch" => p} ->
          {:ok, %{"backend.path" => p}}

        %{"type" => "ReplaceFullPath"} ->
          {:full, r["path"]["replaceFullPath"]}

        _ ->
          {:ok, %{}}
      end

    host = if r["hostname"], do: %{"backend.host" => r["hostname"]}, else: %{}

    case path do
      {:ok, p} -> {:ok, Map.merge(host, p)}
      # Exact matches only; checked per match (match_problem).
      {:full, p} -> {:ok, host |> Map.put("backend.path", p) |> Map.put("__full_path", "true")}
    end
  end

  defp filter("ExtensionRef", f),
    do:
      {:error,
       "ExtensionRef #{get_in(f, ["extensionRef", "kind"])}/#{get_in(f, ["extensionRef", "name"])} is not supported (use edge.* annotations)"}

  defp filter(other, _), do: {:error, "filter #{inspect(other)} is not supported"}

  # RequestMirror filters → host-less entries for their Services (services
  # that only receive copies) and the rule's `mirror` option. A mirror that
  # can't be used is a warning: the rule is served without it.
  defp mirrors([], _kind, _rule_name, _ctx, _dctx), do: {[], %{}, [], []}

  defp mirrors(_fs, :redirect, _rule_name, _ctx, dctx),
    do:
      {[], %{},
       [
         Diagnostic.warning(
           :gateway_unsupported,
           "RequestMirror on a redirect copies nothing; ignored",
           dctx
         )
       ], []}

  defp mirrors(fs, :forward, rule_name, ctx, dctx) do
    fs
    |> Enum.with_index()
    |> Enum.reduce({[], [], [], []}, fn {f, i}, {es, names, ds, is} ->
      m = f["requestMirror"] || %{}
      ref = m["backendRef"] || %{}

      case {mirror_percent(m), backends([ref], :forward, ctx, dctx)} do
        {0, _} ->
          {es, names, ds, is}

        {pct, {:ok, [b], bds, bis}} ->
          name = service_name("#{rule_name}-m#{i}")

          options =
            if ctx.kind == :grpc,
              do: %{"service" => name, "protocol" => "grpc"},
              else: %{"service" => name}

          entry = %{
            name: "#{rule_name}-m#{i}",
            origin: "#{@kinds[ctx.kind].kind} #{ctx.ns}/#{ctx.name}",
            created_at: ctx.created,
            weights: nil,
            namespace: b.ns,
            service: b.svc,
            port_ref: b.port,
            source: "#{b.ns}/#{b.svc}",
            options: options
          }

          {es ++ [entry], names ++ ["#{name}:#{pct}"], ds ++ bds, is ++ bis}

        {_pct, {:error, bds, bis}} ->
          why = "RequestMirror to #{ref["name"]}: no backend to copy requests to; not mirrored"

          bds = Enum.reject(bds, &(&1.message =~ "rule not served"))
          {es, names, ds ++ bds ++ [Diagnostic.warning(:gateway_backend, why, dctx)], is ++ bis}
      end
    end)
    |> then(fn {es, names, ds, is} ->
      opts = if names == [], do: %{}, else: %{"mirror" => Enum.join(names, ",")}
      {es, opts, ds, is}
    end)
  end

  # `percent` (0-100) or `fraction` (numerator/denominator); all by default.
  defp mirror_percent(%{"percent" => p}) when is_integer(p), do: p |> max(0) |> min(100)

  defp mirror_percent(%{"fraction" => %{"numerator" => n} = f}) when is_integer(n) do
    d = f["denominator"] || 100

    cond do
      n <= 0 or not is_integer(d) or d <= 0 -> 0
      true -> (n * 100 / d) |> round() |> max(1) |> min(100)
    end
  end

  defp mirror_percent(_), do: 100

  defp header_modifier(m, prefix) do
    set =
      for h <- m["set"] || [],
          into: %{},
          do: {prefix <> "set." <> String.downcase(h["name"]), h["value"] || ""}

    add =
      for h <- m["add"] || [],
          into: %{},
          do: {prefix <> "add." <> String.downcase(h["name"]), h["value"] || ""}

    remove =
      case m["remove"] || [] do
        [] -> %{}
        names -> %{(prefix <> "remove") => Enum.map_join(names, ",", &String.downcase/1)}
      end

    set |> Map.merge(add) |> Map.merge(remove)
  end

  # ── backends ───────────────────────────────────────────────────────────────

  # `{:ok, [%{ns, svc, port, weight}], diagnostics, issues}` or
  # `{:error, diagnostics, issues}`; a redirect needs none.
  defp backends(_refs, :redirect, _ctx, _dctx), do: {:ok, [], [], []}

  defp backends(refs, :forward, ctx, dctx) do
    {ok, ds, issues} =
      Enum.reduce(refs, {[], [], []}, fn ref, {ok, ds, is} ->
        svc_ns = ref["namespace"] || ctx.ns
        svc = ref["name"]
        weight = Map.get(ref, "weight", 1)

        problem =
          cond do
            (ref["group"] || "") != "" or (ref["kind"] || "Service") != "Service" ->
              {:skip, "InvalidKind",
               "backend #{ref["kind"]}/#{svc}: only Services are supported; skipped"}

            not is_integer(ref["port"]) ->
              {:error, "backend service #{svc} needs a port"}

            svc_ns != ctx.ns and
                not granted?(
                  ctx.grants,
                  {@kinds[ctx.kind].kind, ctx.ns},
                  {"Service", svc_ns, svc}
                ) ->
              {:skip, "RefNotPermitted",
               "backend service #{svc_ns}/#{svc}: no ReferenceGrant in #{svc_ns} allows it; skipped"}

            ctx.services != nil and not MapSet.member?(ctx.services, {svc_ns, svc}) ->
              # Kept: it may appear any moment (the mapper reports it meanwhile).
              {:missing, "BackendNotFound", "backend service #{svc_ns}/#{svc} not found"}

            ref["filters"] not in [nil, []] ->
              {:warning_keep, "filters on a backendRef are not supported; ignored"}

            true ->
              nil
          end

        b = %{ns: svc_ns, svc: svc, port: ref["port"], weight: weight}

        case problem do
          nil ->
            {ok ++ [b], ds, is}

          {:warning_keep, why} ->
            {ok ++ [b], ds ++ [Diagnostic.warning(:gateway_unsupported, why, dctx)], is}

          {:missing, reason, why} ->
            {ok ++ [b], ds, is ++ [{:refs, reason, why}]}

          {:skip, reason, why} ->
            {ok, ds ++ [Diagnostic.warning(:gateway_backend, why, dctx)],
             is ++ [{:refs, reason, why}]}

          {:error, why} ->
            {ok, ds ++ [Diagnostic.error(:gateway_invalid, why, dctx)], is ++ [{:invalid, why}]}
        end
      end)

    case Enum.filter(ok, &(is_integer(&1.weight) and &1.weight > 0)) do
      [] ->
        {:error,
         ds ++
           [
             Diagnostic.warning(
               :gateway_backend,
               "no backend to send requests to; rule not served",
               dctx
             )
           ], issues}

      backends ->
        {:ok, Enum.uniq_by(backends, &{&1.ns, &1.svc, &1.port}), ds, issues}
    end
  end

  @doc false
  # An HTTPRoute in `from_ns` may use Service `svc` in `to_ns`.
  def granted?(grants, from_ns, to_ns, svc),
    do: granted?(grants, {"HTTPRoute", from_ns}, {"Service", to_ns, svc})

  @doc false
  # A ReferenceGrant in `to_ns` lets objects of `from_kind` (Gateway API
  # group) in `from_ns` refer to the core object `to_kind` `name`.
  def granted?(grants, {from_kind, from_ns}, {to_kind, to_ns, name}) do
    Enum.any?(grants, fn g ->
      get_in(g, ["metadata", "namespace"]) == to_ns and
        Enum.any?(get_in(g, ["spec", "from"]) || [], fn f ->
          f["group"] == @group and f["kind"] == from_kind and f["namespace"] == from_ns
        end) and
        Enum.any?(get_in(g, ["spec", "to"]) || [], fn t ->
          (t["group"] || "") == "" and t["kind"] == to_kind and t["name"] in [nil, "", name]
        end)
    end)
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  # Gateway API durations ("1h30m", "500ms") → "<n>ms"; "0s" means none.
  defp timeout(nil, _ctx), do: {:ok, nil}

  defp timeout(d, ctx) do
    case duration_ms(d) do
      {:ok, 0} ->
        {:ok, nil}

      {:ok, ms} ->
        {:ok, "#{ms}ms"}

      :error ->
        {:error, [Diagnostic.error(:gateway_invalid, "invalid timeout #{inspect(d)}", ctx)]}
    end
  end

  @doc false
  def duration_ms(d) when is_binary(d) do
    parts = Regex.scan(~r/(\d{1,5})(ms|h|m|s)/, d)

    if parts != [] and Enum.map_join(parts, &hd/1) == d do
      {:ok,
       Enum.reduce(parts, 0, fn [_, n, unit], acc ->
         acc +
           String.to_integer(n) *
             %{"h" => 3_600_000, "m" => 60_000, "s" => 1_000, "ms" => 1}[unit]
       end)}
    else
      :error
    end
  end

  def duration_ms(_), do: :error

  defp annotations(hr, kind, prefix, where) do
    owned = if kind == :grpc, do: ["protocol" | @owned], else: @owned
    stream? = kind in [:tcp, :tls, :udp]
    stream_options = if kind == :udp, do: @udp_options, else: @tcp_options
    option? = if stream?, do: &(&1 in stream_options), else: &Envex.Labels.route_key?/1

    (get_in(hr, ["metadata", "annotations"]) || %{})
    |> Enum.filter(fn {k, _} -> String.starts_with?(k, prefix) end)
    |> Enum.sort()
    |> Enum.reduce({%{}, []}, fn {k, v}, {opts, ds} ->
      key = String.replace_prefix(k, prefix, "")

      cond do
        not stream? and (key in owned or String.starts_with?(key, "match.")) ->
          {opts,
           ds ++
             [
               Diagnostic.warning(
                 :k8s_annotation,
                 "annotation #{k} ignored: the #{@kinds[kind].kind}'s spec sets #{key}",
                 workload: where
               )
             ]}

        option?.(key) ->
          {Map.put(opts, key, to_string(v)), ds}

        true ->
          {opts,
           ds ++
             [
               Diagnostic.warning(
                 :k8s_annotation,
                 if(stream?,
                   do:
                     "annotation #{k} is not a #{@kinds[kind].kind} option (#{Enum.join(stream_options, ", ")}); ignored",
                   else: "annotation #{k} is not a route option; ignored"
                 ),
                 workload: where
               )
             ]}
      end
    end)
  end

  defp route_base(name) do
    clean = name |> String.downcase() |> String.replace(~r/[^a-z0-9-]+/, "-") |> String.trim("-")

    if byte_size(clean) <= 30,
      do: clean,
      else: String.slice(clean, 0, 23) <> "-" <> hash(name)
  end

  defp hash(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower) |> binary_part(0, 6)

  defp key(obj), do: {get_in(obj, ["metadata", "namespace"]), get_in(obj, ["metadata", "name"])}

  defp created(obj) do
    with ts when is_binary(ts) <- get_in(obj, ["metadata", "creationTimestamp"]),
         {:ok, dt, _} <- DateTime.from_iso8601(ts) do
      dt
    else
      _ -> ~U[1970-01-01 00:00:00Z]
    end
  end
end
