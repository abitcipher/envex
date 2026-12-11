defmodule Envex.Connector.Graph do
  @moduledoc """
  A Connector document (React Flow `toObject()`: `nodes`, `edges`,
  `viewport`) → routes. Pure.

  Blocks (`node.type`, settings in `node.data`):

    * `domain`    `hosts` (list or comma text), `tls`, `redirect`
    * `path`      `match` (prefix | exact | regex), `value`, `strip_prefix`,
                  `rewrite` (path sent to the app instead), `timeout`, `priority`;
                  request matches: `method`, `headers` and `query` (lists of
                  `%{"name", "value", "regex"}`) → `match.*` options
    * `policy`    `options` (label options, e.g. `%{"ratelimit" => "10/s"}`)
                  and/or `use` (named policies, list)
    * `transform` `request_set`, `response_set`, `query_set` (name → value,
                  variables like `{client_ip}` allowed), `request_remove`,
                  `response_remove`, `query_remove` (lists)
    * `auth`      `kind`: `basic` (`users`: name → hash, `realm`),
                  `forward` (`url`, `response_headers`), `signin`
    * `service`   `protocol`, `healthcheck_path`, `backend_tls`,
                  `servername`, `insecure`, `backend_host`, `mirror_percent`
                  (share of requests copied by its "copies" connections)
    * `container` `container` (a container name or compose service), `port`
    * `external`  `backend` (`[http://]host:port` or `https://host[:port]`)
    * `redirect`  `url` (where to send the client), `code` (301/302/307/308)
    * `middleware` `lua` (defines on_request / on_response), `fail_open`
    * `tcp`       `port` (Envoy listens), `ipallow` (list), `sni` (list: TLS
                  passthrough for these names; without a port on the HTTPS
                  port): a TCP route to the containers / external servers it
                  is wired to

  Wiring: a route starts at each domain → path pair (a domain wired past
  any path means path `/`), runs through policy/auth blocks in order, and
  ends at one service or directly at endpoints (container/external). Every
  other connection is a problem on the block where it starts.

  A service's connections from its `mirror` handle (`sourceHandle`) go to
  the containers / external servers that get a copy of each request; their
  answers are ignored. They become a route without a host,
  `cx-<service id>-mirror`, that the service's routes mirror to.

  Each route comes out as label options (the same keys as labels and route
  files) plus its targets, so the rest of envex treats it like any other
  route. Route names are stable: `cx-<domain id>-<path id>`.
  """

  alias Envex.Diagnostic
  alias Envex.Providers.File.Parser

  @chain ~w(policy auth transform middleware)
  @endpoints ~w(container external)
  @types ~w(domain path service redirect tcp udp) ++ @chain ++ @endpoints
  # Where each block may connect to.
  @next %{
    "domain" => ~w(path service redirect) ++ @chain ++ @endpoints,
    "path" => ~w(service redirect) ++ @chain ++ @endpoints,
    "policy" => ~w(service redirect) ++ @chain ++ @endpoints,
    "auth" => ~w(service redirect) ++ @chain ++ @endpoints,
    "transform" => ~w(service redirect) ++ @chain ++ @endpoints,
    "middleware" => ~w(service redirect) ++ @chain ++ @endpoints,
    "service" => @endpoints,
    "redirect" => [],
    "tcp" => @endpoints,
    "udp" => @endpoints,
    "container" => [],
    "external" => []
  }

  @type target ::
          {:container, String.t(), pos_integer() | nil}
          | {:backend, Parser.backend()}
  @type route :: %{
          name: String.t(),
          options: %{String.t() => String.t()},
          targets: [target()],
          # Blocks this route passes through, for placing problems.
          nodes: [String.t()]
        }

  def types, do: @types
  def allowed_next, do: @next

  @doc "Routes and problems (each problem names its block in `route`)."
  @spec compile(map()) :: {[route()], [Diagnostic.t()]}
  def compile(%{} = doc) do
    nodes = Map.new(list(doc["nodes"]), &{to_string(&1["id"]), &1})

    all_edges =
      for e <- list(doc["edges"]),
          do: {to_string(e["source"]), to_string(e["target"]), e["sourceHandle"] == "mirror"}

    {mirror_edges, plain} = Enum.split_with(all_edges, &elem(&1, 2))
    edges = for {s, t, _} <- plain, do: {s, t}

    # Routing only follows connections between existing blocks; a dangling
    # one is reported on its own (check_edge).
    group = fn es ->
      es
      |> Enum.filter(fn {s, t} -> Map.has_key?(nodes, s) and Map.has_key?(nodes, t) end)
      |> Enum.uniq()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    end

    out = group.(edges)
    copies = group.(for {s, t, _} <- mirror_edges, do: {s, t})

    block_diags =
      for {id, n} <- nodes, d <- check_block(id, n), do: d

    edge_diags =
      for({s, t} <- edges, d <- check_edge(nodes, s, t), do: d) ++
        for {s, t, _} <- mirror_edges, d <- check_mirror_edge(nodes, s, t), do: d

    {routes, route_diags} =
      nodes
      |> Enum.filter(fn {_, n} -> n["type"] == "domain" end)
      |> Enum.sort()
      |> Enum.flat_map(fn {id, _} -> starts(id, nodes, out) end)
      |> Enum.map(&route(&1, nodes, out))
      |> Enum.split_with(&match?({:ok, _}, &1))

    routes = Enum.map(routes, &elem(&1, 1))
    {routes, mirror_routes} = mirrors(routes, nodes, copies)

    {tcp, tcp_diags} =
      nodes
      |> Enum.filter(fn {_, n} -> n["type"] in ["tcp", "udp"] end)
      |> Enum.sort()
      |> Enum.map(fn {id, n} -> tcp_route(id, nodes, out, String.to_existing_atom(n["type"])) end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    {routes ++ mirror_routes ++ Enum.map(tcp, &elem(&1, 1)),
     block_diags ++ edge_diags ++ Enum.flat_map(route_diags ++ tcp_diags, &elem(&1, 1))}
  end

  def compile(_), do: {[], [problem(nil, "not a Connector document")]}

  # ── wiring ─────────────────────────────────────────────────────────────────

  # A domain starts one route per path it is wired to, plus one for "/" if
  # it is wired past any path.
  defp starts(domain, nodes, out) do
    for next <- Map.get(out, domain, []), Map.has_key?(nodes, next), uniq: true do
      if nodes[next]["type"] == "path", do: {domain, next}, else: {domain, nil}
    end
    |> Enum.uniq()
  end

  defp route({domain, path}, nodes, out) do
    first =
      if path,
        do: Map.get(out, path, []),
        else: Map.get(out, domain, []) |> Enum.reject(&(nodes[&1]["type"] == "path"))

    case walk(first, nodes, out, []) do
      {:ok, chain, ends} ->
        with {:ok, service, endpoints} <- split_end(ends, nodes, out),
             {:ok, targets} <- targets(endpoints, nodes),
             {:ok, options} <- options(domain, path, chain, service, nodes) do
          options = Map.merge(options, redirect_options(ends, nodes))
          name = "cx-" <> slug(domain) <> if(path, do: "-" <> slug(path), else: "")

          {:ok,
           %{
             name: name,
             options: options,
             targets: targets,
             nodes:
               Enum.reject(
                 [domain, path | chain] ++
                   List.wrap(service) ++ endpoints ++ redirect_of(ends, nodes),
                 &is_nil/1
               )
           }}
        end

      {:error, at, msg} ->
        {:error, [problem(at, msg)]}

      {:error, diags} ->
        {:error, diags}
    end
  end

  # Policies/auth in order (one way through), then the end: a service or
  # endpoints.
  defp walk([], _nodes, _out, chain),
    do: {:error, List.last(chain), "this route ends here: connect it to a service or a container"}

  defp walk([one], nodes, out, chain) do
    case nodes[one]["type"] do
      t when t in @chain ->
        if one in chain,
          do: {:error, one, "a loop"},
          else: walk(Map.get(out, one, []), nodes, out, chain ++ [one])

      _ ->
        {:ok, chain, [one]}
    end
  end

  defp walk(many, nodes, _out, chain) do
    if Enum.all?(many, &(nodes[&1]["type"] in @endpoints)),
      do: {:ok, chain, many},
      else:
        {:error, List.last(chain) || hd(many),
         "several connections out: only containers may fan out (load balancing)"}
  end

  defp split_end([one], nodes, out) do
    case nodes[one]["type"] do
      "redirect" ->
        {:ok, nil, []}

      "service" ->
        case Map.get(out, one, []) |> Enum.filter(&(nodes[&1]["type"] in @endpoints)) do
          [] -> {:error, [problem(one, "connect this service to at least one container")]}
          eps -> {:ok, one, eps}
        end

      t when t in @endpoints ->
        {:ok, nil, [one]}
    end
  end

  defp split_end(many, _nodes, _out), do: {:ok, nil, many}

  # A block's own problem (no container chosen, bad address) holds the route.
  defp targets(endpoints, nodes) do
    ts = Enum.map(endpoints, &target(nodes[&1]))

    if Enum.any?(ts, &is_nil/1),
      do: {:error, []},
      else: {:ok, ts}
  end

  # ── mirrors ────────────────────────────────────────────────────────────────

  # Each service with "copies" connections: one host-less route to those
  # endpoints, and its routes mirror to it. A copy target with its own
  # problem (no container chosen) sends nothing; the route is served.
  defp mirrors(routes, nodes, copies) do
    by_service =
      for {svc, eps} <- copies,
          nodes[svc]["type"] == "service",
          eps = Enum.filter(eps, &(nodes[&1]["type"] in @endpoints)),
          eps != [],
          {:ok, targets} <- [targets(eps, nodes)],
          into: %{} do
        name = "cx-" <> slug(svc) <> "-mirror"
        d = data(nodes[svc])

        {svc,
         %{
           name: name,
           options: %{"service" => name} |> put("protocol", str(d["protocol"])),
           targets: targets,
           nodes: [svc | eps],
           percent: int(d["mirror_percent"])
         }}
      end

    routes =
      Enum.map(routes, fn r ->
        case Enum.find(r.nodes, &Map.has_key?(by_service, &1)) do
          nil ->
            r

          svc ->
            m = by_service[svc]
            pct = if m.percent in 1..99, do: ":#{m.percent}", else: ""
            %{r | options: Map.put(r.options, "mirror", m.name <> pct)}
        end
      end)

    used =
      for r <- routes, m = r.options["mirror"], into: MapSet.new(), do: hd(String.split(m, ":"))

    {routes,
     for(
       {_, m} <- Enum.sort(by_service),
       MapSet.member?(used, m.name),
       do: Map.delete(m, :percent)
     )}
  end

  # ── options ────────────────────────────────────────────────────────────────

  defp options(domain, path, chain, service, nodes) do
    d = data(nodes[domain])

    base =
      %{"host" => hosts(d["hosts"])}
      |> put("tls", bool(d["tls"]))
      |> put("tls.redirect", if(bool(d["tls"]) == "true", do: bool(d["redirect"])))
      |> put("servers", servers(d["servers"]))

    base = if path, do: Map.merge(base, path_options(data(nodes[path]))), else: base

    {named, inline} =
      Enum.reduce(chain, {[], %{}}, fn id, {named, acc} ->
        {more, opts} = chain_options(Map.put(nodes[id], "id", id))
        {named ++ more, Map.merge(acc, opts)}
      end)

    # Middleware blocks run in chain order, each defined under its own name.
    middlewares = for id <- chain, nodes[id]["type"] == "middleware", do: middleware_name(id)

    service_opts = if service, do: service_options(data(nodes[service])), else: %{}

    opts =
      base
      |> Map.merge(inline)
      |> Map.merge(service_opts)
      |> put("policies", if(named != [], do: Enum.join(Enum.uniq(named), ",")))
      |> put("middlewares", if(middlewares != [], do: Enum.join(middlewares, ",")))

    {:ok, opts}
  end

  defp path_options(p) do
    key =
      case p["match"] do
        "exact" -> "path.exact"
        "regex" -> "path.regex"
        _ -> "path"
      end

    %{}
    |> put(key, str(p["value"]) || "/")
    |> put("strip_prefix", bool(p["strip_prefix"]))
    |> put("backend.path", str(p["rewrite"]))
    |> put("timeout", str(p["timeout"]))
    |> put("priority", str(p["priority"]))
    |> Map.merge(match_options(p))
  end

  @doc """
  A Path block's request matches as `match.*` options: `method`, and
  `headers` / `query` rows (`name`, `value`, `regex`). Rows without a name
  are ignored; header names are lower case.
  """
  @spec match_options(map()) :: %{String.t() => String.t()}
  def match_options(p) do
    rows = fn field, prefix, norm ->
      for r <- list(p[field]),
          is_map(r),
          name = str(r["name"]),
          name != nil,
          into: %{} do
        suffix = if bool(r["regex"]) == "true", do: ".regex", else: ""
        {prefix <> norm.(name) <> suffix, to_string(r["value"] || "")}
      end
    end

    %{}
    |> put("match.method", p["method"] |> str() |> then(&(&1 && String.upcase(&1))))
    |> Map.merge(rows.("headers", "match.header.", &String.downcase/1))
    |> Map.merge(rows.("query", "match.query.", & &1))
  end

  # Two rows for one header / parameter: only one would count.
  defp match_problems(id, d) do
    twice =
      for {field, what, norm} <- [
            {"headers", "header", &String.downcase/1},
            {"query", "query parameter", & &1}
          ],
          names =
            for(r <- list(d[field]), is_map(r), n = str(r["name"]), n != nil, do: norm.(n)),
          dupe <- Enum.uniq(names -- Enum.uniq(names)),
          do: problem(id, "#{what} #{dupe} is matched twice; keep one row")

    case twice do
      [] ->
        case Envex.Labels.match_problem(match_options(d)) do
          nil -> []
          msg -> [problem(id, msg)]
        end

      _ ->
        twice
    end
  end

  defp chain_options(%{"type" => "policy"} = n) do
    d = data(n)

    opts =
      for {k, v} <- map(d["options"]), s = str(v), s != nil, into: %{}, do: {to_string(k), s}

    {Enum.map(list(d["use"]), &to_string/1), opts}
  end

  # A Middleware block: its script, defined as middleware "cx-<block>".
  defp chain_options(%{"type" => "middleware", "id" => id} = n) do
    d = data(n)
    name = middleware_name(id)
    key = fn k -> "middleware.#{name}.#{k}" end

    opts =
      case d["kind"] do
        "wasm" ->
          %{}
          |> put(key.("wasm"), str(d["module"]))
          |> put(key.("config"), str(d["config"]))

        _ ->
          put(
            %{},
            key.("lua"),
            d["lua"] |> to_string() |> then(&if(String.trim(&1) == "", do: nil, else: &1))
          )
      end
      |> put(key.("fail_open"), bool(d["fail_open"]))

    {[], opts}
  end

  # Headers and query parameters set/removed (values may use {client_ip} &c).
  defp chain_options(%{"type" => "transform"} = n) do
    d = data(n)

    set = fn prefix, m ->
      for {k, v} <- map(m), s = str(v), s != nil, into: %{}, do: {prefix <> to_string(k), s}
    end

    opts =
      set.("headers.request.set.", d["request_set"])
      |> Map.merge(set.("headers.response.set.", d["response_set"]))
      |> Map.merge(set.("query.set.", d["query_set"]))
      |> put("headers.request.remove", join(d["request_remove"]))
      |> put("headers.response.remove", join(d["response_remove"]))
      |> put("query.remove", join(d["query_remove"]))

    {[], opts}
  end

  defp chain_options(%{"type" => "auth"} = n) do
    d = data(n)

    opts =
      case d["kind"] do
        "basic" ->
          users =
            for {u, h} <- map(d["users"]), into: %{}, do: {"basicauth.users.#{u}", to_string(h)}

          put(users, "basicauth.realm", str(d["realm"]))

        "forward" ->
          %{}
          |> put("forwardauth.url", str(d["url"]))
          |> put("forwardauth.response_headers", join(d["response_headers"]))

        "signin" ->
          %{"signin" => "envex"}
          |> put("signin.groups", str(join(d["groups"])))
          |> put("signin.users", str(join(d["users"])))

        _ ->
          %{}
      end

    {[], opts}
  end

  defp service_options(s) do
    %{}
    |> put("protocol", str(s["protocol"]))
    |> put("healthcheck.path", str(s["healthcheck_path"]))
    |> put("backend.tls", bool(s["backend_tls"]))
    |> put("backend.tls.servername", str(s["servername"]))
    |> put("backend.tls.insecure", bool(s["insecure"]))
    |> put("backend.host", str(s["backend_host"]))
  end

  # A TCP port block → the containers / external servers it is wired to.
  # Options are edge.tcp.<name>.* keys (Envex.Labels.Tcp); the container
  # block's port is the target port.
  # A UDP port block is the same, with edge.udp.<name>.* keys.
  defp tcp_route(id, nodes, out, kind) do
    d = data(nodes[id])
    ends = out |> Map.get(id, []) |> Enum.filter(&(nodes[&1]["type"] in @endpoints))

    with [_ | _] <- ends || :none,
         {:ok, targets} <- targets(ends, nodes) do
      target_port =
        Enum.find_value(ends, fn e ->
          nodes[e]["type"] == "container" && int(data(nodes[e])["port"])
        end)

      options =
        %{}
        |> put("port", str(d["port"]))
        |> put("ipallow", join(d["ipallow"]))
        |> put("sni", if(kind == :tcp, do: servers(d["sni"])))
        |> put("idle_timeout", if(kind == :udp, do: str(d["idle_timeout"])))
        |> put("servers", servers(d["servers"]))
        |> put("target_port", target_port && Integer.to_string(target_port))

      {:ok,
       %{
         name: "cx-" <> slug(id),
         options: options,
         targets: targets,
         nodes: [id | ends],
         kind: kind
       }}
    else
      :none -> {:error, [problem(id, "connect this port to a container or an external server")]}
      [] -> {:error, [problem(id, "connect this port to a container or an external server")]}
      {:error, diags} -> {:error, diags}
    end
  end

  defp middleware_name(id), do: "cx-" <> slug(id)

  defp wasm_config_problems(id, config) do
    case str(config) do
      nil ->
        []

      text ->
        if match?({:ok, _}, Jason.decode(text)),
          do: [],
          else: [problem(id, "config must be JSON")]
    end
  end

  defp middleware_problems(id, lua) do
    case Envex.Middleware.check(lua) do
      :ok -> []
      {:error, msg} -> [problem(id, msg)]
    end
  end

  defp redirect_of([one], nodes), do: if(nodes[one]["type"] == "redirect", do: [one], else: [])
  defp redirect_of(_, _), do: []

  defp redirect_options([one], nodes) do
    case nodes[one] do
      %{"type" => "redirect"} = n ->
        d = data(n)
        %{} |> put("redirect", str(d["url"])) |> put("redirect.code", str(d["code"]))

      _ ->
        %{}
    end
  end

  defp redirect_options(_, _), do: %{}

  defp target(%{"type" => "container"} = n) do
    d = data(n)
    if c = str(d["container"]), do: {:container, c, int(d["port"])}
  end

  defp target(%{"type" => "external"} = n) do
    case Parser.backend(str(data(n)["backend"]) || "") do
      {:ok, b} -> {:backend, b}
      {:error, _} -> nil
    end
  end

  # ── checks ─────────────────────────────────────────────────────────────────

  defp check_block(id, %{"type" => t} = n) when t in @types do
    d = data(n)

    case t do
      "domain" ->
        if hosts(d["hosts"]) in [nil, ""], do: [problem(id, "enter a domain")], else: []

      "path" ->
        if(str(d["value"]) in [nil, ""], do: [problem(id, "enter a path")], else: []) ++
          match_problems(id, d)

      "container" ->
        if str(d["container"]) in [nil, ""], do: [problem(id, "choose a container")], else: []

      "external" ->
        case Parser.backend(str(d["backend"]) || "") do
          {:ok, _} -> []
          {:error, msg} -> [problem(id, msg)]
        end

      "redirect" ->
        if str(d["url"]) in [nil, ""],
          do: [problem(id, "enter where to redirect (a URL)")],
          else: []

      "tcp" ->
        cond do
          int(d["port"]) in 1..65_535 -> []
          str(d["port"]) == nil and servers(d["sni"]) != nil -> []
          true -> [problem(id, "enter the port Envoy listens on, or names to pass through")]
        end

      "udp" ->
        cond do
          int(d["port"]) not in 1..65_535 ->
            [problem(id, "enter the UDP port Envoy listens on")]

          str(d["idle_timeout"]) != nil and
              match?({:error, _}, Envex.Labels.duration_ms(str(d["idle_timeout"]))) ->
            [problem(id, "idle timeout: use e.g. 30s, 2m")]

          true ->
            []
        end

      "middleware" ->
        lua = String.trim(to_string(d["lua"] || ""))

        cond do
          d["kind"] == "wasm" and str(d["module"]) == nil -> [problem(id, "choose a Wasm module")]
          d["kind"] == "wasm" -> wasm_config_problems(id, d["config"])
          lua == "" -> [problem(id, "write the middleware's Lua (on_request / on_response)")]
          true -> middleware_problems(id, lua)
        end

      "auth" ->
        if d["kind"] in ~w(basic forward signin),
          do: [],
          else: [problem(id, "choose basic, forward or signin")]

      _ ->
        []
    end
  end

  defp check_block(id, n), do: [problem(id, "unknown block #{inspect(n["type"])}")]

  defp check_edge(nodes, s, t) do
    cond do
      not Map.has_key?(nodes, s) or not Map.has_key?(nodes, t) ->
        [problem(s, "a connection to a block that no longer exists")]

      nodes[t]["type"] not in Map.get(@next, nodes[s]["type"], []) ->
        [problem(s, "#{nodes[s]["type"]} can't connect to #{nodes[t]["type"]}")]

      true ->
        []
    end
  end

  defp check_mirror_edge(nodes, s, t) do
    cond do
      not Map.has_key?(nodes, s) or not Map.has_key?(nodes, t) ->
        [problem(s, "a connection to a block that no longer exists")]

      nodes[s]["type"] != "service" ->
        [problem(s, "only a service sends copies of requests")]

      nodes[t]["type"] not in @endpoints ->
        [problem(s, "copies go to a container or an external server, not #{nodes[t]["type"]}")]

      true ->
        []
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  @doc false
  def problem(node, msg),
    do: Diagnostic.error(:connector_invalid, msg, workload: "connector", route: node)

  defp data(%{"data" => %{} = d}), do: d
  defp data(_), do: %{}

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  # The inspector takes one host per line; commas and spaces work too.
  defp hosts(l) when is_list(l), do: l |> Enum.map(&to_string/1) |> Enum.join(",") |> hosts()

  defp hosts(s) when is_binary(s),
    do: s |> String.split(~r/[\s,]+/, trim: true) |> Enum.uniq() |> Enum.join(",")

  defp hosts(_), do: nil

  # Comma or space separated text, or a list.
  defp servers(v) when is_binary(v), do: v |> String.split([",", " "], trim: true) |> servers()

  defp servers(l) when is_list(l),
    do:
      l
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> then(&if(&1 == [], do: nil, else: Enum.join(&1, ",")))

  defp servers(_), do: nil

  defp join(l) when is_list(l) do
    case l |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == "")) do
      [] -> nil
      parts -> Enum.join(parts, ",")
    end
  end

  defp join(s), do: str(s)

  defp str(nil), do: nil
  defp str(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))
  defp str(n) when is_number(n), do: to_string(n)
  defp str(b) when is_boolean(b), do: to_string(b)
  defp str(_), do: nil

  defp bool(true), do: "true"
  defp bool("true"), do: "true"
  defp bool(_), do: nil

  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp put(map, _k, nil), do: map
  defp put(map, k, v), do: Map.put(map, k, v)

  defp slug(id),
    do: id |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-")
end
