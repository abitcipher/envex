defmodule Envex.Compiler do
  @moduledoc """
  Pure and deterministic: workloads → IR snapshot + diagnostics.

  The same set of workloads, in any order, always yields the same snapshot,
  so its `fingerprint/1` only changes when routing really changes.
  Resolution rules are in docs/LABELS.md.
  """

  alias Envex.{Diagnostic, Labels, Policy, Workload}
  alias Envex.Certs.Cert
  alias Envex.Control.V1alpha1, as: IR

  @type result :: %{
          snapshot: IR.Snapshot.t(),
          diagnostics: [Diagnostic.t()],
          tls_hosts: [String.t()]
        }

  @typedoc """
  `certificates` (host → `Envex.Certs.Cert`), `challenges` and `acme` come
  from `Envex.Certs.compile_inputs/0`.
  """
  @type opts :: [
          label_prefix: String.t(),
          edge_network: String.t(),
          entrypoints: [%{name: String.t(), port: pos_integer(), protocol: :http | :https}],
          certificates: %{String.t() => Cert.t()},
          challenges: [%{host: String.t(), token: String.t(), key_authorization: String.t()}],
          acme: boolean()
        ]

  @spec compile([Workload.t()], opts()) :: result()
  def compile(workloads, opts \\ []) do
    prefix = Keyword.get(opts, :label_prefix, "edge.")
    network = Keyword.get(opts, :edge_network, "envex_edge")
    entrypoints = Keyword.get(opts, :entrypoints, [%{name: "web", port: 8080}])

    {candidates, {diags, defs}} =
      workloads
      |> Enum.sort_by(&order_key/1)
      |> Enum.flat_map_reduce({[], []}, fn w, {acc, defs} ->
        {cands, ds, ws_defs} = candidates(w, prefix, network)
        {cands, {acc ++ ds, defs ++ ws_defs}}
      end)

    {candidates, held} =
      hold(
        candidates,
        MapSet.new(Keyword.get(opts, :disabled, [])),
        MapSet.new(Keyword.get(opts, :adopted, []))
      )

    {registry, registry_diags} = policy_registry(defs)
    {mw_defs, mw_diags} = middleware_registry(workloads, prefix)
    # With the Wasm modules each server has: this one's, and those remote
    # servers' agents report (nil: not checked).
    server_modules =
      case Keyword.get(opts, :wasm_modules) do
        nil ->
          nil

        local ->
          Keyword.get(opts, :wasm_remote, %{})
          |> Map.put(Keyword.get(opts, :local_server, "main"), local)
      end

    mw_registry = {mw_defs, server_modules, Keyword.get(opts, :wasm_failed, %{})}

    registry_diags = registry_diags ++ mw_diags

    groups =
      candidates
      |> Enum.group_by(& &1.service)
      |> Enum.sort_by(fn {name, _} -> name end)

    # TLS settings come from the oldest replica, like every route setting.
    tls_specs =
      Map.new(groups, fn {name, [leader | _]} ->
        {name, {leader.spec.tls, leader.spec.tls_redirect}}
      end)

    {services, routes, group_diags} =
      groups
      |> Enum.map(fn {name, cands} -> build_service(name, cands, registry, mw_registry) end)
      |> Enum.reduce({[], [], []}, fn
        {svc, nil, ds}, {ss, rs, dd} -> {List.wrap(svc) ++ ss, rs, dd ++ ds}
        {svc, route, ds}, {ss, rs, dd} -> {List.wrap(svc) ++ ss, [route | rs], dd ++ ds}
      end)

    {services, routes, mirror_diags} = mirrors(services, Enum.reverse(routes), groups)
    {routes, conflict_diags} = resolve_conflicts(routes)

    certs = Keyword.get(opts, :certificates, %{})

    {routes, tls_hosts, tls_diags} =
      apply_tls(routes, tls_specs, certs, Keyword.get(opts, :acme, false))

    {tcp_services, tcp_routes, tcp_diags} =
      Envex.Compiler.Tcp.compile(
        workloads,
        opts |> Keyword.put(:entrypoints, entrypoints) |> Keyword.put(:tls_hosts, tls_hosts)
      )

    {udp_services, udp_routes, udp_diags} = Envex.Compiler.Udp.compile(workloads, opts)

    snapshot = %IR.Snapshot{
      generation: 0,
      entrypoints:
        Enum.map(
          entrypoints,
          &%IR.Entrypoint{
            name: &1.name,
            port: &1.port,
            protocol: entrypoint_protocol(&1[:protocol])
          }
        ),
      services: Enum.reverse(services) ++ tcp_services ++ udp_services,
      tcp_routes: tcp_routes,
      udp_routes: udp_routes,
      routes: Enum.sort_by(routes, & &1.name),
      certificates: certificates(tls_hosts, certs),
      remote: Keyword.get(opts, :remote),
      challenges:
        for c <- Keyword.get(opts, :challenges, []) do
          %IR.HttpChallenge{host: c.host, token: c.token, key_authorization: c.key_authorization}
        end
    }

    %{
      snapshot: snapshot,
      diagnostics:
        diags ++
          registry_diags ++
          group_diags ++ mirror_diags ++ conflict_diags ++ tls_diags ++ tcp_diags ++ udp_diags,
      tls_hosts: tls_hosts,
      policies: policy_view(registry, groups),
      held: held
    }
  end

  # ── routes held back on purpose ────────────────────────────────────────────

  # Disabled routes (any source) and routes the Connector has taken over
  # (their label / route-file version) are left out; `held` says which and
  # why, for the console. Policies and middlewares they define stay usable.
  defp hold(candidates, disabled, adopted) do
    candidates
    |> Enum.group_by(& &1.service)
    |> Enum.reduce({candidates, []}, fn {name, cands}, {keep, held} ->
      cond do
        MapSet.member?(disabled, name) ->
          {keep -- cands, [held(name, :disabled, cands) | held]}

        MapSet.member?(adopted, name) ->
          case Enum.reject(cands, &(&1.workload.provider == :connector)) do
            [] -> {keep, held}
            outside -> {keep -- outside, [held(name, :connector, outside) | held]}
          end

        true ->
          {keep, held}
      end
    end)
    |> then(fn {keep, held} -> {keep, Enum.sort_by(held, & &1.name)} end)
  end

  defp held(name, reason, [leader | _] = cands) do
    %{
      name: name,
      reason: reason,
      hosts: leader.spec.hosts,
      path: path_text(leader.spec.path),
      source: source(leader.workload),
      workloads: cands |> Enum.map(& &1.workload.name) |> Enum.uniq()
    }
  end

  defp path_text({:prefix, p}), do: p
  defp path_text({:exact, p}), do: "= " <> p
  defp path_text({:regex, p}), do: "~ " <> p
  defp path_text(_), do: "/"

  @doc "Where a workload's routes come from: `\"labels\"`, `\"file <name>\"`, `\"kubernetes <ns>/<service>\"` or `\"connector\"`."
  def source(%Workload{provider: :file, source: f}), do: "file #{f}"
  def source(%Workload{provider: :connector}), do: "connector"
  def source(%Workload{provider: :kubernetes, source: s}), do: "kubernetes #{s}"
  def source(%Workload{}), do: "labels"

  defp entrypoint_protocol(:https), do: :ENTRYPOINT_PROTOCOL_HTTPS
  defp entrypoint_protocol(_), do: :ENTRYPOINT_PROTOCOL_HTTP

  # ── TLS ────────────────────────────────────────────────────────────────────

  # A TLS route is served on HTTPS for every host that has a usable
  # certificate. HTTP redirects to HTTPS only once *all* its hosts are
  # covered, so a host never redirects to an HTTPS endpoint that can't answer.
  defp apply_tls(routes, tls_specs, certs, acme?) do
    {routes, {hosts, diags}} =
      Enum.map_reduce(routes, {MapSet.new(), []}, fn r, {hosts, diags} ->
        case tls_specs[r.name] do
          {true, redirect} ->
            {wildcard, plain} = Enum.split_with(r.hosts, &String.starts_with?(&1, "*"))
            # Only a certificate from a Kubernetes Secret serves a wildcard.
            {wild_ok, wildcard} = Enum.split_with(wildcard, &usable?(certs, &1))
            {covered, missing} = Enum.split_with(plain, &usable?(certs, &1))

            route = %{
              r
              | certificate: List.first(covered ++ wild_ok) || "",
                https_redirect:
                  redirect != false and covered ++ wild_ok != [] and missing == [] and
                    wildcard == []
            }

            new_diags =
              Enum.map(wildcard, &wildcard_diag(&1, r.name)) ++
                Enum.map(missing, &pending_diag(&1, r.name, acme?))

            {route, {MapSet.union(hosts, MapSet.new(plain ++ wild_ok)), diags ++ new_diags}}

          _ ->
            {r, {hosts, diags}}
        end
      end)

    {routes, hosts |> MapSet.to_list() |> Enum.sort(), diags}
  end

  defp usable?(certs, host) do
    case certs[host] do
      nil -> false
      cert -> Cert.usable?(cert, host)
    end
  end

  defp certificates(tls_hosts, certs) do
    for host <- tls_hosts, usable?(certs, host) do
      cert = certs[host]

      %IR.Certificate{
        name: host,
        sni_hosts: [host],
        source:
          {:files,
           %IR.FileCertificate{cert_chain_path: cert.chain_path, private_key_path: cert.key_path}}
      }
    end
  end

  defp wildcard_diag(host, route) do
    Diagnostic.warning(
      :tls_wildcard,
      "#{host}: wildcard certificates need DNS validation, which envex doesn't do; this host is served over HTTP only",
      route: route
    )
  end

  defp pending_diag(host, route, true) do
    Diagnostic.warning(
      :certificate_pending,
      "#{host}: no certificate yet; HTTPS (and the redirect to it) starts once it is issued",
      route: route
    )
  end

  defp pending_diag(host, route, false) do
    Diagnostic.warning(
      :certificate_pending,
      "#{host}: no certificate, and ACME is off (set ENVEX_ACME_DIRECTORY); served over HTTP only",
      route: route
    )
  end

  @doc "Content fingerprint of a snapshot, ignoring its generation."
  @spec fingerprint(IR.Snapshot.t()) :: String.t()
  def fingerprint(%IR.Snapshot{} = s) do
    :crypto.hash(:sha256, IR.Snapshot.encode(%{s | generation: 0}))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  # ── per workload ───────────────────────────────────────────────────────────

  defp order_key(%Workload{created_at: t, id: id}), do: {DateTime.to_unix(t, :microsecond), id}

  defp candidates(%Workload{} = w, prefix, default_network) do
    case Labels.parse_all(w.labels, prefix) do
      {:disabled, []} ->
        {[], [], []}

      {:ok, specs, policies, label_diags} ->
        label_diags = Enum.map(label_diags, &%{&1 | workload: w.name})

        {cands, ds} =
          Enum.reduce(specs, {[], []}, fn spec, {cs, ds} ->
            case candidate(w, spec, default_network) do
              {:ok, c} -> {[c | cs], ds}
              {:error, d} -> {cs, [d | ds]}
            end
          end)

        defs = for {name, result} <- policies, do: {name, result, w.name}
        {Enum.reverse(cands), label_diags ++ Enum.reverse(ds), defs}
    end
  end

  # ── named policies ─────────────────────────────────────────────────────────

  # name => %{status: :ok | :invalid | :conflict, policy, defined_by, errors}.
  # Replicas define the same policy; two *different* definitions conflict,
  # and a conflicting policy is unusable until one of them changes.
  defp policy_registry(defs) do
    defs
    |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
    |> Enum.sort()
    |> Enum.reduce({%{}, []}, fn {name, entries}, {acc, ds} ->
      defined_by = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
      oks = for {{:ok, p}, _} <- entries, uniq: true, do: p
      errors = for {{:error, es}, _} <- entries, e <- es, uniq: true, do: e

      cond do
        errors != [] ->
          {Map.put(acc, name, %{
             status: :invalid,
             policy: nil,
             defined_by: defined_by,
             errors: errors
           }), ds}

        length(oks) > 1 ->
          msg =
            "policy #{name} is defined differently by #{Enum.join(defined_by, ", ")}; " <>
              "make the definitions identical or rename one"

          {Map.put(acc, name, %{
             status: :conflict,
             policy: nil,
             defined_by: defined_by,
             errors: [msg]
           }), ds ++ [Diagnostic.error(:policy_conflict, msg, policy: name)]}

        true ->
          {Map.put(acc, name, %{status: :ok, policy: hd(oks), defined_by: defined_by, errors: []}),
           ds}
      end
    end)
  end

  # Effective policy for a route, or why it can't have one. A route never
  # goes out without a policy it asked for: it is held back instead.
  defp resolve_policy(spec, registry) do
    problems =
      Enum.flat_map(spec.policies, fn name ->
        case registry[name] do
          %{status: :ok} -> []
          nil -> ["policy #{name} is not defined by any container (edge.policy.#{name}.*)"]
          %{status: :invalid} -> ["policy #{name} has invalid options"]
          %{status: :conflict} -> ["policy #{name} has conflicting definitions"]
        end
      end)

    if problems == [] do
      named = Enum.map(spec.policies, &registry[&1].policy)
      policy = Policy.merge_all(named ++ List.wrap(spec.inline))

      cond do
        policy.signin && policy.forward_auth ->
          {:error, ["signin=envex and forwardauth.* both apply; a route asks one auth service"]}

        !policy.signin && (policy.signin_groups || policy.signin_users) ->
          {:error, ["signin.groups and signin.users need signin=envex"]}

        true ->
          {:ok, policy}
      end
    else
      {:error, problems}
    end
  end

  defp policy_view(registry, groups) do
    used_by =
      for {service, [leader | _]} <- groups, name <- leader.spec.policies, reduce: %{} do
        acc -> Map.update(acc, name, [service], &[service | &1])
      end

    referenced = Map.keys(used_by) -- Map.keys(registry)

    missing =
      Map.new(referenced, fn name ->
        {name,
         %{
           status: :missing,
           policy: nil,
           defined_by: [],
           errors: ["not defined by any container"]
         }}
      end)

    registry
    |> Map.merge(missing)
    |> Map.new(fn {name, e} ->
      {name, Map.put(e, :used_by, Enum.sort(Map.get(used_by, name, [])))}
    end)
  end

  # A redirect answers by itself: no address or port needed.
  defp candidate(w, %{redirect: %{}} = spec, _default_network),
    do: {:ok, %{service: service_name(w, spec), spec: spec, workload: w, address: nil, port: nil}}

  defp candidate(w, spec, default_network) do
    ctx = [workload: w.name, route: spec.name]
    network = spec.network || default_network

    with {:ok, address} <- address(w, network, ctx),
         {:ok, port} <- port(w, spec, ctx) do
      {:ok,
       %{service: service_name(w, spec), spec: spec, workload: w, address: address, port: port}}
    end
  end

  defp address(w, network, ctx) do
    case Map.fetch(w.networks, network) do
      {:ok, ip} ->
        {:ok, ip}

      :error ->
        {:error,
         Diagnostic.error(
           :unreachable,
           "not attached to network #{inspect(network)}, so Envoy cannot reach it " <>
             "(attached: #{w.networks |> Map.keys() |> Enum.sort() |> Enum.join(", ") |> blank("none")}); " <>
             "join #{inspect(network)} or set edge.network",
           ctx
         )}
    end
  end

  defp port(%Workload{}, %{port: p}, _ctx) when is_integer(p), do: {:ok, p}
  defp port(%Workload{exposed_ports: [p]}, _spec, _ctx), do: {:ok, p}

  defp port(%Workload{exposed_ports: ports}, _spec, ctx) do
    why =
      if ports == [],
        do: "the image exposes no port",
        else: "the image exposes several (#{Enum.join(ports, ", ")})"

    {:error, Diagnostic.error(:port_unknown, "set edge.port: #{why}", ctx)}
  end

  # A remote server's services are its own: never replicas of same-named
  # ones elsewhere (their addresses are only reachable there).
  @doc "The route (service) name a workload's label route gets."
  def route_name(%Workload{} = w, %Labels.Spec{} = spec), do: service_name(w, spec)

  defp service_name(%Workload{server: s} = w, spec) when is_binary(s),
    do: "#{s}--" <> service_name(%{w | server: nil}, spec)

  defp service_name(%Workload{} = w, %Labels.Spec{service: explicit, name: route}) do
    cond do
      explicit -> explicit
      route == "default" -> w.group_hint || w.name
      true -> "#{w.group_hint || w.name}-#{route}"
    end
  end

  # ── per service (replicas) ─────────────────────────────────────────────────

  # Fields that must agree across replicas; the oldest replica wins.
  @route_fields ~w(hosts path strip_prefix protocol timeout_ms priority healthcheck_path tls tls_redirect policies inline
                   backend_tls backend_tls_servername backend_tls_insecure backend_host backend_path
                   redirect redirect_code match_headers match_query match_method mirror mirror_percent)a

  defp build_service(name, [leader | _] = cands, registry, mw_registry) do
    spec = leader.spec

    mismatch =
      for c <- cands,
          c.workload.id != leader.workload.id,
          Map.take(c.spec, @route_fields) != Map.take(spec, @route_fields) do
        Diagnostic.warning(
          :replica_mismatch,
          "labels differ from the oldest replica #{leader.workload.name}; using its route settings",
          workload: c.workload.name,
          route: spec.name
        )
      end

    {service, not_ready_diags} =
      if spec.redirect, do: {nil, []}, else: service(name, cands, leader, spec)

    case with(
           {:ok, policy} <- resolve_policy(spec, registry),
           # A remote server's containers are served there, unless their
           # labels name servers (others reach them through the tunnel).
           base_servers =
             if(leader.workload.server && spec.servers == [],
               do: [leader.workload.server],
               else: spec.servers
             ),
           {:ok, {lua, wasm, servers}} <- resolve_middlewares(spec, mw_registry, base_servers),
           do: {:ok, policy, lua, wasm, servers}
         ) do
      # No host: a service only (it receives mirrored copies), no route.
      {:ok, _policy, _lua, _wasm, _servers} when spec.hosts == [] ->
        {service, nil, mismatch ++ not_ready_diags}

      {:ok, policy, lua, wasm, servers} ->
        attributes =
          %{"route" => spec.name}
          |> put_if(spec.policies != [], "policies", Enum.join(spec.policies, ","))
          |> put_if(spec.inline != nil, "inline_policy", "true")
          |> put_if(leader.workload.source != nil, "source", leader.workload.source)

        route = %IR.Route{
          name: name,
          hosts: spec.hosts,
          path: path(spec.path),
          service: if(spec.redirect, do: "", else: name),
          priority: spec.priority,
          strip_prefix: spec.strip_prefix and match?({:prefix, _}, spec.path),
          timeout_ms: spec.timeout_ms || policy.timeout_ms || 0,
          policy: route_policy(policy),
          host_rewrite: spec.backend_host || "",
          path_rewrite: spec.backend_path || "",
          redirect: redirect(spec),
          lua_script: lua,
          wasm: wasm,
          middlewares: spec.middlewares,
          headers: Enum.map(spec.match_headers, &value_match/1),
          query: Enum.map(spec.match_query, &value_match/1),
          method: spec.match_method || "",
          # Checked against the services there are (mirrors/3).
          mirrors:
            for {t, pct} <- spec.mirror do
              %IR.RouteMirror{service: t, percent: pct || spec.mirror_percent}
            end,
          # A remote server's containers are served by that server only;
          # Wasm routes only by servers that have the modules.
          servers: servers,
          origin: %IR.Origin{
            provider: to_string(leader.workload.provider),
            ref: name,
            attributes: attributes
          }
        }

        {service, {route, order_key(leader.workload)}, mismatch ++ not_ready_diags}

      {:error, problems} ->
        held =
          for p <- problems do
            Diagnostic.error(
              :policy_unresolved,
              p <> "; route held back so it is never served without it",
              workload: leader.workload.name,
              route: spec.name
            )
          end

        {service, nil, mismatch ++ not_ready_diags ++ held}
    end
  end

  # ── mirroring ──────────────────────────────────────────────────────────────

  # Mirrors go to HTTP services that exist (not the route's own): an unknown
  # name is a warning and sends no copies, the route itself is served (a
  # missing copy weakens nothing). Services without a host exist only to
  # receive copies: one that no route mirrors to is an error, as a missing
  # host has always been, and is left out.
  defp mirrors(services, routes, groups) do
    names = MapSet.new(services, & &1.name)
    by_name = Map.new(groups)

    {routes, diags} =
      Enum.map_reduce(routes, [], fn {r, age}, acc ->
        {keep, unknown} =
          Enum.split_with(
            r.mirrors,
            &(MapSet.member?(names, &1.service) and &1.service != r.service)
          )

        ds =
          for m <- unknown do
            why =
              if m.service == r.service,
                do: "mirror #{m.service} is this route's own service; no copies sent",
                else: "mirror #{m.service} is not a service here; no copies sent"

            [leader | _] = Map.fetch!(by_name, r.name)

            Diagnostic.warning(:mirror_unknown, why,
              route: leader.spec.name,
              workload: leader.workload.name
            )
          end

        {{%{r | mirrors: keep}, age}, acc ++ ds}
      end)

    used = for {r, _} <- routes, m <- r.mirrors, into: MapSet.new(), do: m.service

    hostless =
      for {name, [leader | _]} <- groups, leader.spec.hosts == [], into: %{}, do: {name, leader}

    unused = for {name, leader} <- hostless, not MapSet.member?(used, name), do: {name, leader}

    unused_diags =
      for {name, leader} <- unused do
        Diagnostic.error(
          :missing_label,
          "host is required (without one, service #{name} only receives mirrored copies, and no route mirrors to it)",
          workload: leader.workload.name,
          route: leader.spec.name
        )
      end

    drop = MapSet.new(unused, &elem(&1, 0))
    {Enum.reject(services, &MapSet.member?(drop, &1.name)), routes, diags ++ unused_diags}
  end

  # ── middleware ─────────────────────────────────────────────────────────────

  # name => {:ok, def} | {:error, why}, from every enabled workload. The same
  # definition from several (replicas, files) is fine; two different ones
  # conflict, and the middleware can't be used until one changes.
  defp middleware_registry(workloads, prefix) do
    {defs, diags} =
      workloads
      |> Enum.filter(&(String.downcase(&1.labels[prefix <> "enable"] || "") in ~w(true 1 yes on)))
      |> Enum.reduce({[], []}, fn w, {defs, ds} ->
        {ok, bad} = Envex.Middleware.defs(w.labels, prefix)
        {defs ++ Enum.map(ok, &{&1, w.name}), ds ++ Enum.map(bad, &%{&1 | workload: w.name})}
      end)

    registry =
      defs
      |> Enum.group_by(fn {d, _} -> d.name end)
      |> Map.new(fn {name, entries} ->
        case entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq() do
          [one] ->
            {name, {:ok, one}}

          _ ->
            {name,
             {:error,
              "middleware #{name} is defined differently by #{entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join(", ")}"}}
        end
      end)

    # Broken definitions are known names too: routes using them are held.
    registry =
      Enum.reduce(diags, registry, fn d, acc ->
        Map.put_new(acc, d.policy, {:error, d.message})
      end)

    conflicts =
      for {name, {:error, msg}} <- registry,
          String.contains?(msg, "defined differently"),
          do: Diagnostic.error(:middleware_conflict, msg, policy: name)

    {registry, diags ++ conflicts}
  end

  @max_wasm 4

  defp resolve_middlewares(%{middlewares: []}, _registry, servers), do: {:ok, {"", [], servers}}

  defp resolve_middlewares(%{middlewares: names}, {registry, modules, failed}, servers) do
    {defs, problems} =
      Enum.reduce(names, {[], []}, fn n, {ok, bad} ->
        case Map.get(registry, n) do
          {:ok, d} -> {ok ++ [d], bad}
          {:error, why} -> {ok, bad ++ ["middleware #{n} can't be used (#{why})"]}
          nil -> {ok, bad ++ ["middleware #{n} is not defined"]}
        end
      end)

    # Lua ones run first (one script), then Wasm ones in the order listed.
    {lua, wasm} = Enum.split_with(defs, &(&1.kind == :lua))

    problems =
      problems ++
        for(
          d <- wasm,
          Map.get(failed, d.name) ==
            Envex.WasmQuarantine.fingerprint(%{module: d.wasm, config: d.config}),
          do:
            "middleware #{d.name}: Envoy couldn't load this plugin with this config (see Timeline); change it to retry"
        ) ++
        if(length(wasm) > @max_wasm,
          do: ["at most #{@max_wasm} Wasm middlewares per route"],
          else: []
        )

    calls =
      for d <- wasm,
          do: %IR.WasmCall{name: d.name, module: d.wasm, config: d.config, fail_open: d.fail_open}

    {servers, module_problems} = wasm_servers(wasm, servers, modules)
    problems = problems ++ module_problems

    if problems == [],
      do: {:ok, {Envex.Middleware.script(lua), calls, servers}},
      else: {:error, problems}
  end

  # A route using Wasm modules goes only to servers that have them all (an
  # Envoy without the file would refuse every route update). A route for
  # every server stays so if they all do; otherwise it names those that do.
  defp wasm_servers([], servers, _), do: {servers, []}
  defp wasm_servers(_wasm, servers, nil), do: {servers, []}

  defp wasm_servers(wasm, servers, by_server) do
    needed = wasm |> Enum.map(& &1.wasm) |> Enum.uniq()
    has? = fn s -> (mods = by_server[s]) && Enum.all?(needed, &(&1 in mods)) end
    candidates = if servers == [], do: Map.keys(by_server), else: servers
    ok = Enum.filter(candidates, has?)

    cond do
      ok == [] ->
        {servers,
         for(
           d <- wasm,
           not Enum.any?(candidates, &(by_server[&1] && d.wasm in by_server[&1])),
           uniq: true,
           do: "middleware #{d.name}: module #{d.wasm} is not in deploy/wasm"
         )
         |> then(&if(&1 == [], do: ["the Wasm modules aren't all on any one server"], else: &1))}

      servers == [] and length(ok) == map_size(by_server) ->
        {[], []}

      true ->
        {Enum.sort(ok), []}
    end
  end

  # The cluster behind a forwarding route: its endpoints and settings.
  defp service(name, cands, leader, spec) do
    {endpoints, not_ready} =
      cands
      |> Enum.uniq_by(&{&1.address, &1.port})
      |> Enum.split_with(&serving?(&1.workload))

    not_ready_diags =
      for c <- not_ready do
        Diagnostic.warning(:not_ready, "health is #{c.workload.health}; withheld from traffic",
          workload: c.workload.name
        )
      end

    service = %IR.Service{
      name: name,
      protocol: protocol(spec.protocol),
      lb_policy: :LB_POLICY_ROUND_ROBIN,
      health_check: spec.healthcheck_path && %IR.HealthCheck{http_path: spec.healthcheck_path},
      endpoints:
        endpoints
        |> Enum.map(fn c ->
          %IR.Endpoint{
            address: c.address,
            port: c.port,
            health: health(c.workload),
            weight: c.spec.weight,
            # A remote server's container: reached there, or through the tunnel.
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

    {service, not_ready_diags}
  end

  defp redirect(%{redirect: nil}), do: nil

  defp redirect(%{redirect: r, redirect_code: code}),
    do: %IR.Redirect{
      scheme: r.scheme,
      host: r.host,
      port: r.port,
      path: r.path,
      prefix: r.prefix,
      code: code
    }

  # envex sign-in is forward auth to the control plane (Envex.SignIn).
  # Limits to groups or users travel in the check URL, per route.
  defp forward_auth(%Policy{signin: :envex} = p) do
    %IR.ForwardAuth{
      url: Envex.SignIn.check_url(p.signin_groups, p.signin_users),
      response_headers: ["remote-user", "remote-groups"]
    }
  end

  defp forward_auth(%Policy{forward_auth: %{} = fa}) do
    %IR.ForwardAuth{
      url: fa.url,
      response_headers: fa.response_headers,
      timeout_ms: fa.timeout_ms || 0
    }
  end

  defp forward_auth(_), do: nil

  defp put_if(map, true, k, v), do: Map.put(map, k, v)
  defp put_if(map, false, _k, _v), do: map

  defp route_policy(%Policy{} = p) do
    if Policy.empty?(%{p | timeout_ms: nil}) do
      nil
    else
      # Values may use request variables ({client_ip}, ...): Envoy's format.
      # Policy.parse checked them, so the conversion can't fail here.
      headers = fn m, append ->
        m
        |> Enum.sort()
        |> Enum.map(fn {k, v} ->
          {:ok, envoy} = Envex.Transform.to_envoy(v)
          %IR.HeaderValue{name: k, value: envoy, append: append}
        end)
      end

      %IR.RoutePolicy{
        request_headers_set: headers.(p.request_set, false) ++ headers.(p.request_add, true),
        request_headers_remove: p.request_remove,
        response_headers_set: headers.(p.response_set, false) ++ headers.(p.response_add, true),
        response_headers_remove: p.response_remove,
        query_set: headers.(p.query_set, false),
        query_remove: p.query_remove,
        ip_allow: p.ip_allow && %IR.IpAllow{cidrs: p.ip_allow},
        cors:
          p.cors &&
            %IR.Cors{
              origins: p.cors.origins,
              methods: p.cors.methods,
              headers: p.cors.headers,
              expose_headers: p.cors.expose,
              credentials: p.cors.credentials,
              max_age_s: p.cors.max_age_s || 0
            },
        rate_limit:
          p.rate_limit &&
            %IR.RateLimit{
              requests: p.rate_limit.requests,
              per_seconds: p.rate_limit.per_s,
              burst: p.rate_limit.burst
            },
        compress: p.compress == true,
        retries: p.retries || 0,
        basic_auth:
          p.basic_auth &&
            %IR.BasicAuth{
              realm: p.basic_auth.realm || "",
              users:
                p.basic_auth.users
                |> Enum.sort()
                |> Enum.map(fn {name, hash} -> %IR.BasicAuthUser{name: name, hash: hash} end)
            },
        forward_auth: forward_auth(p)
      }
    end
  end

  # Envoy treats UNKNOWN as healthy and, in panic mode, sends traffic to
  # unhealthy hosts too. A container that isn't ready is left out instead.
  defp serving?(%Workload{state: :draining}), do: true
  defp serving?(%Workload{health: h}), do: h in [:none, :healthy]

  defp health(%Workload{state: :draining}), do: :ENDPOINT_HEALTH_DRAINING
  defp health(_), do: :ENDPOINT_HEALTH_HEALTHY

  defp protocol(:http), do: :UPSTREAM_PROTOCOL_HTTP1
  defp protocol(:h2c), do: :UPSTREAM_PROTOCOL_H2C
  defp protocol(:grpc), do: :UPSTREAM_PROTOCOL_GRPC

  defp path({kind, v}), do: %IR.PathMatch{kind: {kind, v}}

  defp value_match(m), do: %IR.ValueMatch{name: m.name, value: m.value, regex: m.regex}

  # What a request must carry besides host and path; routes differing in it
  # don't compete.
  defp matches_key(r),
    do:
      {r.method, Enum.map(r.headers, &{&1.name, &1.value, &1.regex}),
       Enum.map(r.query, &{&1.name, &1.value, &1.regex})}

  # ── cross-service conflicts ────────────────────────────────────────────────

  # Two services claiming the same host + path: the winner keeps the host,
  # losers drop it. A route left with no hosts is removed.
  # `routes` are `{route, age}`; age is the oldest replica's order key.
  defp resolve_conflicts(routes_with_age) do
    routes = Enum.map(routes_with_age, &elem(&1, 0))

    by_key =
      Enum.reduce(routes_with_age, %{}, fn {r, age}, acc ->
        Enum.reduce(r.hosts, acc, fn h, a ->
          Map.update(a, {h, r.path.kind, matches_key(r)}, [{age, r}], &[{age, r} | &1])
        end)
      end)

    {losers, diags} =
      by_key
      |> Enum.sort()
      |> Enum.reduce({MapSet.new(), []}, fn
        {_key, [_single]}, acc ->
          acc

        {{host, {kind, value}, _matches}, claims}, {lost, ds} ->
          # Highest priority wins; then the earliest (oldest) route. Routes
          # on different servers don't compete.
          [{_, first} | rest] =
            Enum.sort_by(claims, fn {age, r} -> {-r.priority, age, r.name} end)

          {_, l, d} =
            Enum.reduce(rest, {[first], lost, ds}, fn {_, r}, {won, l, d} ->
              case Enum.find(won, &servers_overlap?(&1.servers, r.servers)) do
                nil ->
                  {won ++ [r], l, d}

                winner ->
                  diag =
                    Diagnostic.warning(
                      :route_conflict,
                      "#{host} #{kind} #{value} is also claimed by #{winner.name}, which wins (priority/age)",
                      route: r.name
                    )

                  {won, MapSet.put(l, {r.name, host}), [diag | d]}
              end
            end)

          {l, d}
      end)

    {kept, drop_diags} =
      Enum.reduce(routes, {[], []}, fn r, {keep, ds} ->
        hosts = Enum.reject(r.hosts, &MapSet.member?(losers, {r.name, &1}))

        cond do
          hosts == r.hosts ->
            {[r | keep], ds}

          hosts == [] ->
            {keep,
             [
               Diagnostic.error(:route_dropped, "every host lost a conflict; route not served",
                 route: r.name
               )
               | ds
             ]}

          true ->
            {[%{r | hosts: hosts} | keep], ds}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(diags) ++ Enum.reverse(drop_diags)}
  end

  # Two routes for every server compete; so do two naming a common server.
  # A route naming servers is more specific than one for every server: it
  # wins on those servers (xds_server builds each server's view), the other
  # serves everywhere else. One site, served on each server by its own
  # containers.
  defp servers_overlap?([], []), do: true
  defp servers_overlap?([], _), do: false
  defp servers_overlap?(_, []), do: false
  defp servers_overlap?(a, b), do: Enum.any?(a, &(&1 in b))

  defp blank("", default), do: default
  defp blank(s, _), do: s
end
