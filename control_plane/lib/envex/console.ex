defmodule Envex.Console do
  @moduledoc """
  Read model for the operator console and `/api/v1`.

  `state/0` gathers raw state from the running processes, and does so safely
  when one isn't running. Every other function is pure and turns that state
  into view data, so the views have no logic of their own and the API shows
  exactly what the UI shows.
  """

  alias Envex.Control.V1alpha1, as: IR
  alias Envex.{Bridge, EnvoyAdmin, History, Planner, Store, Workload}

  @type state :: %{plan: map(), bridge: map(), workloads: [Workload.t()], envoy: map()}

  @spec state() :: state()
  def state do
    %{
      plan:
        safe(Planner, &Planner.current/0, %{
          generation: 0,
          fingerprint: nil,
          snapshot: nil,
          diagnostics: [],
          compiled_at: nil,
          waiting_for: [],
          tls_hosts: [],
          policies: %{},
          held: []
        }),
      bridge:
        safe(Bridge, &Bridge.status/0, %{
          connected: false,
          server: nil,
          applied: nil,
          last_error: "bridge not running",
          nodes: [],
          events: [],
          target: nil,
          desired_generation: nil
        }),
      workloads: if(:ets.whereis(:envex_workloads) != :undefined, do: Store.list(), else: []),
      envoy: envoy(EnvoyAdmin.all(), Envex.Telemetry.nodes()),
      certs: Envex.Certs.status()
    }
  end

  @doc """
  Per Envoy: endpoint detail from the admin API (read on change), liveness
  and uptime from the stats Envoy pushes. A node that pushes nothing keeps
  what its admin API said.
  """
  def envoy(admin, pushed, now_ms \\ System.system_time(:millisecond)) do
    for id <- Enum.uniq(Map.keys(admin) ++ Map.keys(pushed)), into: %{} do
      a =
        Map.get(admin, id) ||
          %{reachable?: false, server_info: nil, ready: false, clusters: %{}, error: nil, at: nil}

      case Map.get(pushed, id) do
        nil ->
          {id, a}

        p ->
          uptime = p.uptime_s + div(max(now_ms - p.at, 0), 1000)

          {id,
           %{
             a
             | reachable?: p.reachable?,
               ready: p.live? and p.reachable?,
               server_info:
                 Map.merge(a.server_info || %{}, %{
                   state: if(p.live?, do: "LIVE", else: "NOT LIVE"),
                   uptime: duration(uptime)
                 })
           }}
      end
    end
  end

  @doc "Seconds as `3d 4h`, `2h 5m`, `5m 12s`, `42s`."
  def duration(s) when s >= 86_400, do: "#{div(s, 86_400)}d #{div(rem(s, 86_400), 3600)}h"
  def duration(s) when s >= 3600, do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
  def duration(s) when s >= 60, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  def duration(s), do: "#{s}s"

  # ── certificates ───────────────────────────────────────────────────────────

  @doc "Which CA issues certificates, for the console."
  def acme do
    directory = Application.get_env(:envex, Envex.Certs, [])[:directory]

    kind =
      cond do
        directory in [nil, ""] -> :off
        directory =~ "acme-staging" -> :staging
        directory =~ "api.letsencrypt.org" -> :production
        true -> :custom
      end

    %{kind: kind, directory: directory}
  end

  @doc "Rows for the Certificates page, with what to show and how urgent it is."
  def certificates(state) do
    for row <- state.certs do
      Map.merge(row, %{
        tone: cert_tone(row.phase),
        label: cert_label(row.phase),
        days_left: row.cert && div(DateTime.diff(row.cert.not_after, DateTime.utc_now()), 86_400)
      })
    end
  end

  defp cert_tone(p) when p in [:valid], do: :ok
  defp cert_tone(p) when p in [:issuing, :renewing, :queued], do: :info
  defp cert_tone(p) when p in [:renew_due, :acme_disabled, :other_ca], do: :warning
  defp cert_tone(:failed), do: :error
  defp cert_tone(_), do: :neutral

  defp cert_label(:valid), do: "valid"
  defp cert_label(:renew_due), do: "renewal due"
  defp cert_label(:other_ca), do: "from another CA; replacing"
  defp cert_label(:issuing), do: "issuing…"
  defp cert_label(:renewing), do: "renewing…"
  defp cert_label(:queued), do: "queued"
  defp cert_label(:failed), do: "failed, will retry"
  defp cert_label(:acme_disabled), do: "no certificate (ACME off)"
  defp cert_label(:unused), do: "not used by any route"

  defp safe(name, fun, default), do: if(GenServer.whereis(name), do: fun.(), else: default)

  def snapshot(%{plan: %{snapshot: %IR.Snapshot{} = s}}), do: s
  def snapshot(_), do: %IR.Snapshot{}

  # ── header status ──────────────────────────────────────────────────────────

  @doc "Overall health, worst first: what the status bar shows."
  def health(state) do
    nodes = nodes(state)
    errors = Enum.count(state.plan.diagnostics, &(&1.level == :error))

    cond do
      not state.bridge.connected ->
        {:error, "xds_server unreachable"}

      nodes == [] ->
        {:warning, "no Envoy connected"}

      Enum.any?(nodes, &(&1.status == :nack)) ->
        {:error, "Envoy rejected a config"}

      state.plan.waiting_for != [] ->
        {:warning, "waiting for #{Enum.join(state.plan.waiting_for, ", ")} to sync"}

      Enum.any?(nodes, &(&1.status == :pending)) ->
        {:info, "Envoy is applying a config"}

      errors > 0 ->
        {:warning, "#{errors} routing problem(s)"}

      true ->
        {:ok, "All Envoys in sync"}
    end
  end

  def counts(state) do
    s = snapshot(state)
    endpoints = Enum.flat_map(s.services, & &1.endpoints)

    %{
      routes: length(s.routes),
      hosts: s.routes |> Enum.flat_map(& &1.hosts) |> Enum.uniq() |> length(),
      services: length(s.services),
      endpoints: length(endpoints),
      draining: Enum.count(endpoints, &(&1.health == :ENDPOINT_HEALTH_DRAINING)),
      containers:
        Enum.count(state.workloads, &(enabled?(&1) and &1.provider not in [:file, :kubernetes])),
      # Envex.Providers.Kubernetes: one workload per pod address and port.
      k8s_pods:
        for(w <- state.workloads, w.provider == :kubernetes, uniq: true, do: w.networks["k8s"])
        |> length(),
      # Envex.Providers.File: one workload per backend, grouped by route.
      file_routes:
        for(w <- state.workloads, w.provider == :file, w.group_hint, uniq: true, do: w.group_hint)
        |> length(),
      nodes: length(state.bridge.nodes),
      errors: Enum.count(state.plan.diagnostics, &(&1.level == :error)),
      warnings: Enum.count(state.plan.diagnostics, &(&1.level == :warning))
    }
  end

  # ── routes ─────────────────────────────────────────────────────────────────

  def routes(state) do
    s = snapshot(state)
    services = Map.new(s.services, &{&1.name, &1})
    diags = Enum.group_by(state.plan.diagnostics, & &1.route)

    for r <- s.routes do
      svc = services[r.service]
      eps = if svc, do: svc.endpoints, else: []

      %{
        id: "route-" <> dom_id(r.name),
        name: r.name,
        hosts: r.hosts,
        path: path_label(r.path),
        matches: matches_label(r),
        service: r.service,
        strip_prefix: r.strip_prefix,
        https: r.certificate != "",
        https_redirect: r.https_redirect,
        timeout_ms: r.timeout_ms,
        priority: r.priority,
        serving: Enum.count(eps, &(&1.health == :ENDPOINT_HEALTH_HEALTHY)),
        endpoints: length(eps),
        diagnostics: Map.get(diags, r.name, []),
        policy: route_policy(r),
        # Envex.Providers.File: the route file it came from.
        file: r.origin && r.origin.provider == "file" && r.origin.attributes["source"],
        # Envex.Providers.Kubernetes: the Ingress (namespace/name) it came from.
        kubernetes: kubernetes_origin(r.origin),
        path_rewrite: r.path_rewrite,
        # [{service, percent}]: copies of requests, answers ignored.
        mirrors: Enum.map(r.mirrors, &{&1.service, &1.percent}),
        middlewares: r.middlewares,
        redirect: r.redirect && redirect_label(r.redirect),
        backend_tls:
          case svc && svc.upstream_tls do
            %{insecure: true} -> :insecure
            %{sni: sni} -> {:verified, sni}
            _ -> nil
          end
      }
    end
  end

  @doc false
  def kubernetes_origin(%{provider: "kubernetes", attributes: a}),
    do:
      Envex.Providers.Kubernetes.ingress_of(a["source"], a["route"]) ||
        "service " <> (a["source"] || "?")

  def kubernetes_origin(_), do: nil

  @doc "TCP routes: port, where it goes, public or internal, who may connect."
  def tcp_routes(state) do
    s = snapshot(state)
    services = Map.new(s.services, &{&1.name, &1})

    https = for e <- s.entrypoints, e.protocol == :ENTRYPOINT_PROTOCOL_HTTPS, do: e.port

    for t <- Enum.sort_by(s.tcp_routes, &{&1.port, &1.sni_hosts}) do
      eps = (services[t.service] && services[t.service].endpoints) || []

      %{
        id: "tcp-" <> dom_id(t.name),
        name: t.name,
        port: t.port,
        # TLS passthrough on envex's HTTPS port: public like its sites.
        https: t.port in https,
        public: t.public or t.port in https,
        sni_hosts: t.sni_hosts,
        ip_allow: t.ip_allow,
        # "TCPRoute ns/name" for a TCPRoute's.
        kubernetes:
          t.origin && t.origin.provider == "kubernetes" &&
            Envex.Providers.Kubernetes.ingress_of(:tcp, t.name),
        endpoints: Enum.map(eps, &"#{&1.address}:#{&1.port}"),
        serving: Enum.count(eps, &(&1.health == :ENDPOINT_HEALTH_HEALTHY))
      }
    end
  end

  @doc "UDP routes: port, where it goes, public or internal, who may send."
  def udp_routes(state) do
    s = snapshot(state)
    services = Map.new(s.services, &{&1.name, &1})

    for u <- Enum.sort_by(s.udp_routes, & &1.port) do
      eps = (services[u.service] && services[u.service].endpoints) || []

      %{
        id: "udp-" <> dom_id(u.name),
        name: u.name,
        port: u.port,
        public: u.public,
        ip_allow: u.ip_allow,
        idle_timeout_ms: u.idle_timeout_ms,
        # "UDPRoute ns/name" for a UDPRoute's.
        kubernetes:
          u.origin && u.origin.provider == "kubernetes" &&
            Envex.Providers.Kubernetes.ingress_of(:udp, u.name),
        endpoints: Enum.map(eps, &"#{&1.address}:#{&1.port}"),
        serving: Enum.count(eps, &(&1.health == :ENDPOINT_HEALTH_HEALTHY))
      }
    end
  end

  @doc "Where a redirect route sends people, as text (`308 → https://example.com`)."
  def redirect_label(%IR.Redirect{} = to) do
    port = if to.port > 0, do: ":#{to.port}", else: ""

    path =
      cond do
        to.prefix != "" -> to.prefix <> "…"
        to.path == "" -> "…"
        true -> to.path
      end

    scheme = if to.scheme == "", do: "", else: to.scheme <> ":"
    host = if to.host == "", do: "(same host)", else: to.host
    "#{to.code} → #{scheme}//#{host}#{port}#{path}"
  end

  @doc """
  A route's policies: the named ones (in order), whether it has options of
  its own, and the effective result as `%Envex.Policy{}`.
  """
  def route_policy(%IR.Route{} = r) do
    attrs = (r.origin && r.origin.attributes) || %{}

    effective = effective_policy(r.policy)

    %{
      names: attrs |> Map.get("policies", "") |> String.split(",", trim: true),
      inline: Map.get(attrs, "inline_policy") == "true",
      effective: effective,
      # The route's own timeout is shown apart; this is what policies add.
      summary: Envex.Policy.summary(%{effective | timeout_ms: nil})
    }
  end

  @doc "The IR policy back as `%Envex.Policy{}` (nil fields: not set)."
  def effective_policy(nil), do: Envex.Policy.empty()

  def effective_policy(%IR.RoutePolicy{} = p) do
    # Values back as they were written ({client_ip}, 100%).
    pairs = fn hs -> Map.new(hs, &{&1.name, Envex.Transform.from_envoy(&1.value)}) end
    {req_add, req_set} = Enum.split_with(p.request_headers_set, & &1.append)
    {resp_add, resp_set} = Enum.split_with(p.response_headers_set, & &1.append)
    signin = p.forward_auth && Envex.SignIn.parse_check_url(p.forward_auth.url)

    %{
      Envex.Policy.empty()
      | request_set: pairs.(req_set),
        request_add: pairs.(req_add),
        request_remove: p.request_headers_remove,
        response_set: pairs.(resp_set),
        response_add: pairs.(resp_add),
        response_remove: p.response_headers_remove,
        query_set: pairs.(p.query_set),
        query_remove: p.query_remove,
        ip_allow: p.ip_allow && p.ip_allow.cidrs,
        cors:
          p.cors &&
            %{
              origins: p.cors.origins,
              methods: p.cors.methods,
              headers: p.cors.headers,
              expose: p.cors.expose_headers,
              credentials: p.cors.credentials,
              max_age_s: if(p.cors.max_age_s > 0, do: p.cors.max_age_s)
            },
        rate_limit:
          p.rate_limit &&
            %{
              requests: p.rate_limit.requests,
              per_s: p.rate_limit.per_seconds,
              burst: p.rate_limit.burst
            },
        compress: if(p.compress, do: true),
        retries: if(p.retries > 0, do: p.retries),
        basic_auth:
          p.basic_auth &&
            %{
              users: Map.new(p.basic_auth.users, &{&1.name, &1.hash}),
              realm: if(p.basic_auth.realm != "", do: p.basic_auth.realm)
            },
        signin: if(signin, do: :envex),
        signin_groups: signin && signin.groups,
        signin_users: signin && signin.users,
        forward_auth:
          if p.forward_auth && !signin do
            %{
              url: p.forward_auth.url,
              response_headers: p.forward_auth.response_headers,
              timeout_ms: if(p.forward_auth.timeout_ms > 0, do: p.forward_auth.timeout_ms)
            }
          end
    }
  end

  # ── policies ───────────────────────────────────────────────────────────────

  @policy_codes [:invalid_policy, :policy_conflict, :policy_unresolved]

  @doc "Named policies (sorted) and the diagnostics about policies."
  def policies(state) do
    named =
      for {name, e} <- Enum.sort(Map.get(state.plan, :policies, %{})) do
        %{
          id: "policy-" <> dom_id(name),
          name: name,
          status: e.status,
          defined_by: e.defined_by,
          used_by: e.used_by,
          errors: e.errors,
          details: if(e.policy, do: Envex.Policy.details(e.policy), else: [])
        }
      end

    %{named: named, problems: Enum.filter(state.plan.diagnostics, &(&1.code in @policy_codes))}
  end

  def path_label(%IR.PathMatch{kind: {:prefix, p}}), do: p
  def path_label(%IR.PathMatch{kind: {:exact, p}}), do: "= " <> p
  def path_label(%IR.PathMatch{kind: {:regex, p}}), do: "~ " <> p
  def path_label(_), do: "/"

  @doc """
  What a route requires besides host and path, short: `GET`,
  `x-env: canary`, `?v=2`; a regex is written `~`.
  """
  def matches_label(%IR.Route{} = r) do
    sep = fn m, eq -> if m.regex, do: " ~ ", else: eq end

    List.wrap(if r.method not in [nil, ""], do: r.method) ++
      Enum.map(r.headers, &(&1.name <> sep.(&1, ": ") <> &1.value)) ++
      Enum.map(r.query, &("?" <> &1.name <> sep.(&1, "=") <> &1.value))
  end

  # ── services ───────────────────────────────────────────────────────────────

  @doc "Services with each endpoint as Docker sees it and as every Envoy sees it."
  def services(state) do
    s = snapshot(state)

    by_ip =
      Map.new(state.workloads, fn w -> {Map.values(w.networks), w} end)
      |> Enum.flat_map(fn {ips, w} -> Enum.map(ips, &{&1, w}) end)
      |> Map.new()

    for svc <- s.services do
      endpoints =
        for e <- svc.endpoints do
          addr = "#{e.address}:#{e.port}"
          w = by_ip[e.address]

          %{
            address: addr,
            container: (w && w.name) || get_in(e.origin.attributes, ["name"]),
            container_id: w && Workload.short_id(w),
            docker_health: (w && w.health) || :none,
            draining: e.health == :ENDPOINT_HEALTH_DRAINING,
            weight: max(e.weight, 1),
            envoy:
              for {node, data} <- Enum.sort(state.envoy), into: %{} do
                {node, get_in(data, [:clusters, svc.name, addr])}
              end
          }
        end

      %{
        id: "service-" <> dom_id(svc.name),
        name: svc.name,
        protocol: protocol_label(svc.protocol),
        health_check: svc.health_check && svc.health_check.http_path,
        routes: for(r <- s.routes, r.service == svc.name, do: r.name),
        endpoints: endpoints
      }
    end
  end

  defp protocol_label(:UPSTREAM_PROTOCOL_H2C), do: "h2c"
  defp protocol_label(:UPSTREAM_PROTOCOL_GRPC), do: "gRPC"
  defp protocol_label(_), do: "HTTP/1.1"

  @doc "Labelled containers that are *not* serving traffic, with the reason."
  def unrouted(state) do
    serving =
      snapshot(state).services |> Enum.flat_map(& &1.endpoints) |> MapSet.new(& &1.address)

    diags = Enum.group_by(state.plan.diagnostics, & &1.workload)

    for w <- Enum.sort_by(state.workloads, & &1.name),
        enabled?(w),
        # A file's named policies are no backends.
        not (w.provider == :file and w.networks == %{}),
        not Enum.any?(Map.values(w.networks), &MapSet.member?(serving, &1)) do
      %{
        id:
          "unrouted-" <>
            case w.provider do
              :file -> "file-" <> dom_id(w.id)
              :kubernetes -> "k8s-" <> dom_id(w.id)
              _ -> Workload.short_id(w)
            end,
        name: w.name,
        health: w.health,
        diagnostics: Map.get(diags, w.name, [])
      }
    end
  end

  defp enabled?(%Workload{labels: labels}),
    do: Enum.any?(labels, fn {k, _} -> String.ends_with?(k, ".enable") end)

  # ── Envoy nodes ────────────────────────────────────────────────────────────

  @types ~w(CDS EDS SDS LDS RDS)

  def nodes(state) do
    for n <- state.bridge.nodes do
      types =
        for t <- @types do
          st = Map.get(n.types, t)

          status =
            cond do
              st == nil -> :none
              st.nacked_version != "" -> :nack
              st.pending_version != "" -> :pending
              st.acked_version != "" -> :ok
              true -> :none
            end

          %{
            type: t,
            status: status,
            acked: st && st.acked_version,
            pending: st && st.pending_version,
            nacked: st && st.nacked_version,
            error: st && st.last_error
          }
        end

      status =
        cond do
          Enum.any?(types, &(&1.status == :nack)) -> :nack
          Enum.any?(types, &(&1.status == :pending)) -> :pending
          true -> :ok
        end

      admin = state.envoy[n.node.id]

      %{
        id: "node-" <> dom_id(n.node.stream_id),
        node_id: n.node.id,
        cluster: n.node.cluster,
        version: n.node.envoy_version,
        peer: n.node.peer_address,
        connected_at: n.connected_at && DateTime.from_unix!(n.connected_at, :millisecond),
        types: types,
        status: status,
        admin: admin
      }
    end
  end

  # ── topology (data for the TypeScript island) ──────────────────────────────

  @doc "Layered graph: hosts → routes → services → endpoints."
  def topology(state) do
    s = snapshot(state)
    services = services(state)

    host_nodes =
      s.routes
      |> Enum.flat_map(& &1.hosts)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(
        &%{
          id: "h:" <> &1,
          layer: 0,
          label: &1,
          status: "ok",
          href: "/routes?q=" <> URI.encode_www_form(&1)
        }
      )

    route_nodes =
      for r <- s.routes do
        %{
          id: "r:" <> r.name,
          layer: 1,
          label: path_label(r.path),
          sublabel: r.name,
          status: "ok",
          href: "/routes?q=" <> URI.encode_www_form(r.name)
        }
      end

    service_nodes =
      for svc <- services do
        serving = Enum.count(svc.endpoints, &(not &1.draining))

        %{
          id: "s:" <> svc.name,
          layer: 2,
          label: svc.name,
          sublabel:
            Gettext.gettext(EnvexWeb.Gettext, "%{up}/%{all} serving",
              up: serving,
              all: length(svc.endpoints)
            ),
          status: if(serving == 0, do: "error", else: "ok"),
          href: "/services#" <> svc.id
        }
      end

    endpoint_nodes =
      for svc <- services, e <- svc.endpoints do
        %{
          id: "e:#{svc.name}:#{e.address}",
          layer: 3,
          label: e.address,
          sublabel: e.container,
          status: endpoint_status(e),
          href: "/services#" <> svc.id
        }
      end

    links =
      for(r <- s.routes, h <- r.hosts, do: %{from: "h:" <> h, to: "r:" <> r.name}) ++
        for(r <- s.routes, r.service != "", do: %{from: "r:" <> r.name, to: "s:" <> r.service}) ++
        for svc <- services,
            e <- svc.endpoints,
            do: %{from: "s:" <> svc.name, to: "e:#{svc.name}:#{e.address}"}

    %{nodes: host_nodes ++ route_nodes ++ service_nodes ++ endpoint_nodes, links: links}
  end

  @doc """
  Traffic per topology link, keyed like the island's edges (`"from->to"`):
  host→route links carry the route's figures, route→service links the
  pair's. Only links with traffic in the last minute.
  """
  def link_traffic(%{links: links}, traffic) do
    for %{from: from, to: to} <- links,
        f = link_figures(from, to, traffic),
        f != nil and f.requests > 0,
        into: %{} do
      {from <> "->" <> to,
       %{rps: Float.round(f.rps * 1.0, 2), err: Float.round(f.error_rate * 1.0, 4)}}
    end
  end

  defp link_figures("h:" <> _, "r:" <> route, t), do: t.routes[route]
  defp link_figures("r:" <> route, "s:" <> svc, t), do: t.links[{route, svc}]
  defp link_figures(_, _, _), do: nil

  defp endpoint_status(%{draining: true}), do: "warning"

  defp endpoint_status(%{envoy: envoy}) do
    if Enum.any?(Map.values(envoy), &(&1 && &1.health not in ["HEALTHY", "UNKNOWN"])),
      do: "error",
      else: "ok"
  end

  # ── timeline / inspector ───────────────────────────────────────────────────

  def timeline(limit \\ 200), do: History.entries(limit)

  @doc "Pretty JSON of an IR snapshot (proto3 JSON, like grpcurl)."
  def ir_json(%IR.Snapshot{} = s) do
    {:ok, encodable} = Protobuf.JSON.to_encodable(redact(s))
    Jason.encode!(encodable, pretty: true)
  end

  @doc "The snapshot with password hashes replaced, for display."
  def redact(%IR.Snapshot{} = s) do
    routes =
      for r <- s.routes do
        case r.policy do
          %IR.RoutePolicy{basic_auth: %IR.BasicAuth{} = auth} = p ->
            users = Enum.map(auth.users, &%{&1 | hash: "(hidden)"})
            %{r | policy: %{p | basic_auth: %{auth | users: users}}}

          _ ->
            r
        end
      end

    %{s | routes: routes}
  end

  @doc """
  Pretty JSON with keys sorted at every level, so two encodings of the same
  resource compare equal line by line. A top-level `@type` (config_dump
  wraps resources in Any) is dropped.

  With `normalize: true` (used to compare intended vs running config):
  * proto3 default values (`0`, `false`, `""`, `{}`, `[]`) are removed, since
    Envoy's config_dump prints defaults that xds_server leaves out;
  * integer strings become numbers, since proto3 JSON writes 64-bit
    integers as strings;
  * defaults that Envoy fills in (`policy.overprovisioning_factor: 140`) are
    removed.
  Both sides are normalized the same way, so a real difference still shows.
  """
  def canonical_json(term, opts \\ []) do
    term = Map.delete(term, "@type")
    term = if opts[:normalize], do: normalize(term) || %{}, else: term
    term |> sort_keys() |> Jason.encode!(pretty: true)
  end

  @envoy_filled %{"policy" => %{"overprovisioning_factor" => 140}}

  defp normalize(%{} = map) when not is_struct(map) do
    map
    |> Enum.reject(fn {k, v} -> Map.get(@envoy_filled, k) == v end)
    |> Enum.flat_map(fn {k, v} ->
      case normalize(v) do
        nil -> []
        n -> [{k, n}]
      end
    end)
    |> case do
      [] -> nil
      kv -> Map.new(kv)
    end
  end

  defp normalize(list) when is_list(list) do
    case list |> Enum.map(&(normalize(&1) || %{})) do
      [] -> nil
      l -> l
    end
  end

  defp normalize(v) when v in [0, false, "", nil], do: nil

  defp normalize(s) when is_binary(s) do
    case Integer.parse(s) do
      {0, ""} -> nil
      {i, ""} -> i
      _ -> s
    end
  end

  defp normalize(v), do: v

  defp sort_keys(%{} = map) when not is_struct(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {k, v} -> {k, sort_keys(v)} end)
    |> Jason.OrderedObject.new()
  end

  defp sort_keys(list) when is_list(list), do: Enum.map(list, &sort_keys/1)
  defp sort_keys(other), do: other

  @doc """
  Intended (rendered by xds_server) vs actual (Envoy config_dump), per
  resource: `[%{type, name, status: :same | :differs | :missing | :extra, intended, actual}]`.
  """
  def compare_resources(intended, actual) do
    keys = MapSet.union(MapSet.new(Map.keys(intended)), MapSet.new(Map.keys(actual)))

    for {type, name} = key <- Enum.sort(keys) do
      i = intended[key]
      a = actual[key]

      status =
        cond do
          is_nil(a) -> :missing
          is_nil(i) -> :extra
          i == a -> :same
          true -> :differs
        end

      %{type: type, name: name, status: status, intended: i, actual: a}
    end
  end

  def dom_id(name), do: name |> String.replace(~r/[^A-Za-z0-9_-]/, "-") |> String.downcase()
end
