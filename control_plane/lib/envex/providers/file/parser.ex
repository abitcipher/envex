defmodule Envex.Providers.File.Parser do
  @moduledoc """
  Route files → workloads, for `Envex.Providers.File`. Pure.

      routes:
        nas:                          # route name = service name
          host: nas.example.com
          backends:                   # where requests go: [http://]host:port
            - 192.168.1.10:5000
            - nas-2.lan:5000          # names are resolved (Envex.Providers.File)
          tls: true
          policies: [baseline]
          basicauth:
            users:
              me: "$argon2id$..."
      policies:
        baseline:
          headers.response.set.x-frame-options: DENY

  Every key is a label name without the prefix (`docs/LABELS.md`); nested
  maps are joined with dots, lists with commas. So the compiler treats a file
  route exactly like a container: each backend becomes one workload on the
  pseudo-network `"file"`, like replicas of one service.

  Problems are diagnostics: a file that doesn't parse adds nothing, a broken
  route is left out, everything else still works.
  """

  alias Envex.{Diagnostic, Workload}

  @network "file"
  @name ~r/^[a-z0-9][a-z0-9-]{0,62}$/
  @host ~r/^[A-Za-z0-9]([A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$/
  # Set from `backends`, or meaningless outside Docker.
  @reserved ~w(enable port network)
  # With container:, port is the container's port (like edge.port).
  @reserved_with_container ~w(enable network)

  @type backend :: %{host: String.t(), port: pos_integer(), tls: boolean()}
  @type route :: %{
          name: String.t(),
          file: String.t(),
          options: %{String.t() => String.t()},
          backends: [backend()]
        }
  @type policy :: %{name: String.t(), file: String.t(), options: %{String.t() => String.t()}}

  def network, do: @network

  @doc """
  Parses every file (`[{name, content}]`, in order). Route names are unique
  across files: a later duplicate is an error and left out.
  """
  @spec parse([{String.t(), String.t() | {:error, String.t()}}]) ::
          {[route()], [policy()], [Diagnostic.t()]}
  def parse(files) do
    {routes, policies, diags} =
      Enum.reduce(files, {[], [], []}, fn {file, content}, {rs, ps, ds} ->
        {r, p, d} = parse_file(file, content)
        {rs ++ r, ps ++ p, ds ++ d}
      end)

    {routes, dup_diags} = drop_duplicates(routes)
    {routes, policies, diags ++ dup_diags}
  end

  @doc "One file's routes, policies and problems."
  def parse_file(file, {:error, msg}), do: {[], [], [diag(file, nil, msg)]}

  def parse_file(file, content) do
    case YamlElixir.read_from_string(content) do
      {:ok, nil} ->
        {[], [], []}

      {:ok, %{} = doc} ->
        unknown =
          for k <- Map.keys(doc),
              to_string(k) not in ["routes", "policies", "tcp", "udp", "middlewares"] do
            diag(
              file,
              nil,
              "unknown top-level key #{inspect(to_string(k))} (use routes:, policies:, tcp:, udp: and middlewares:)"
            )
          end

        {routes, rds} = section(doc["routes"], file, "routes", &route/3)
        {tcp, tds} = section(doc["tcp"], file, "tcp", &tcp_route/3)
        {udp, uds} = section(doc["udp"], file, "udp", &udp_route/3)
        {policies, pds} = section(doc["policies"], file, "policies", &policy/3)
        {mws, mds} = section(doc["middlewares"], file, "middlewares", &middleware/3)
        {routes ++ tcp ++ udp, policies ++ mws, unknown ++ rds ++ tds ++ uds ++ pds ++ mds}

      {:ok, _} ->
        {[], [], [diag(file, nil, "expected a map with routes: and policies:")]}

      {:error, e} ->
        {[], [], [diag(file, nil, "not valid YAML: " <> yaml_error(e))]}
    end
  end

  defp section(nil, _file, _what, _fun), do: {[], []}

  defp section(%{} = entries, file, what, fun) do
    entries
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.reduce({[], []}, fn {name, body}, {ok, ds} ->
      name = to_string(name)

      cond do
        not Regex.match?(@name, name) ->
          {ok, ds ++ [diag(file, name, "name must be lowercase letters, digits and -")]}

        not is_map(body) ->
          {ok, ds ++ [diag(file, name, "expected a map of options")]}

        # `enable: false` switches a route off without deleting it.
        what in ["routes", "tcp", "udp"] and Map.get(body, "enable") in [false, "false"] ->
          {ok, ds}

        true ->
          body = if what in ["routes", "tcp", "udp"], do: Map.delete(body, "enable"), else: body

          case fun.(name, body, file) do
            {:ok, item} -> {ok ++ [item], ds}
            {:error, msgs} -> {ok, ds ++ Enum.map(msgs, &diag(file, name, &1))}
          end
      end
    end)
  end

  defp section(_, file, what, _fun), do: {[], [diag(file, nil, "#{what}: expected a map")]}

  defp route(name, body, file) do
    {backends, body} = Map.pop(body, "backends")
    {containers, body} = Map.pop(body, "container")

    with {:ok, containers} <- containers(containers),
         {:ok, options} <- flatten(body),
         :ok <- no_reserved(options, containers != []),
         # A redirect answers by itself: no backends needed.
         {:ok, backends} <-
           backends(backends, containers != [] or Map.has_key?(options, "redirect")),
         {:ok, options} <- backend_tls(options, backends) do
      # No host: a service that only receives mirrored copies, named as
      # the route (what `mirror:` elsewhere refers to).
      options =
        if Map.has_key?(options, "host"), do: options, else: Map.put_new(options, "service", name)

      {:ok,
       %{name: name, file: file, options: options, backends: backends, containers: containers}}
    end
  end

  # `container:` names a container or a compose service (all replicas), like
  # a Connector block; followed live (Envex.Targets). One name or a list.
  defp containers(nil), do: {:ok, []}
  defp containers(c) when is_binary(c), do: containers([c])

  defp containers(list) when is_list(list) do
    names = for c <- list, is_binary(c), c = String.trim(c), c != "", uniq: true, do: c

    if names != [] and length(names) == length(list),
      do: {:ok, names},
      else: {:error, ["container: a container name, or a list of them"]}
  end

  defp containers(_), do: {:error, ["container: a container name, or a list of them"]}

  # https:// backends turn on backend.tls, verified against the backend's
  # host name unless the route says otherwise.
  defp backend_tls(options, backends) do
    case Enum.uniq_by(backends, & &1.tls) do
      [] ->
        {:ok, options}

      [%{tls: false}] ->
        {:ok, options}

      [%{tls: true}] ->
        names = for b <- backends, not ip?(b.host), uniq: true, do: b.host

        defaults =
          case names do
            [one] -> %{"backend.tls" => "true", "backend.tls.servername" => one}
            _ -> %{"backend.tls" => "true"}
          end

        {:ok, Map.merge(defaults, options)}

      _ ->
        {:error, ["backends: all http:// or all https://, not both"]}
    end
  end

  # A TCP route: the same keys as edge.tcp.<name>.* labels, plus backends:
  # or container: (Envex.Labels.Tcp). `kind: :tcp` routes make tcp labels.
  @tcp_keys ~w(port target_port ipallow network backend.tls backend.tls.servername backend.tls.insecure sni)

  defp tcp_route(name, body, file) do
    {backends, body} = Map.pop(body, "backends")
    {containers, body} = Map.pop(body, "container")

    with {:ok, containers} <- containers(containers),
         {:ok, options} <- flatten(body),
         :ok <- only_tcp_keys(options, containers != []),
         {:ok, backends} <- backends(backends, containers != []),
         {:ok, options} <- tcp_backend_tls(options, backends) do
      {:ok,
       %{
         name: name,
         file: file,
         options: options,
         backends: backends,
         containers: containers,
         kind: :tcp
       }}
    end
  end

  defp only_tcp_keys(options, containers?) do
    allowed = if containers?, do: @tcp_keys, else: @tcp_keys -- ["target_port", "network"]

    case Map.keys(options) -- allowed do
      [] ->
        if Map.has_key?(options, "port") or Map.has_key?(options, "sni"),
          do: :ok,
          else: {:error, ["port: required (the port Envoy listens on), unless sni is set"]}

      ks ->
        {:error, Enum.map(ks, &"#{&1}: not a tcp option (use #{Enum.join(allowed, ", ")})")}
    end
  end

  # https:// backends mean TLS to them, verified against their name.
  defp tcp_backend_tls(options, backends), do: backend_tls(options, backends)

  # A UDP route: the same keys as edge.udp.<name>.* labels, plus backends:
  # (host:port) or container:. `kind: :udp` routes make udp labels.
  @udp_keys ~w(port target_port ipallow network idle_timeout)

  defp udp_route(name, body, file) do
    {backends, body} = Map.pop(body, "backends")
    {containers, body} = Map.pop(body, "container")

    with {:ok, containers} <- containers(containers),
         {:ok, options} <- flatten(body),
         :ok <- only_udp_keys(options, containers != []),
         {:ok, backends} <- backends(backends, containers != []),
         :ok <- plain_backends(backends) do
      {:ok,
       %{
         name: name,
         file: file,
         options: options,
         backends: backends,
         containers: containers,
         kind: :udp
       }}
    end
  end

  defp only_udp_keys(options, containers?) do
    allowed = if containers?, do: @udp_keys, else: @udp_keys -- ["target_port", "network"]

    case Map.keys(options) -- allowed do
      [] ->
        if Map.has_key?(options, "port"),
          do: :ok,
          else: {:error, ["port: required (the UDP port Envoy listens on)"]}

      ks ->
        {:error, Enum.map(ks, &"#{&1}: not a udp option (use #{Enum.join(allowed, ", ")})")}
    end
  end

  defp plain_backends(backends) do
    if Enum.any?(backends, & &1.tls),
      do: {:error, ["backends: UDP backends are host:port (no https://)"]},
      else: :ok
  end

  # Lua middleware (Envex.Middleware): lua: the script, fail_open: true|false.
  defp middleware(name, body, file) do
    # A Wasm plugin's config is one JSON document, not dotted options.
    {config, body} = Map.pop(body, "config")

    body =
      case config do
        nil -> body
        c when is_binary(c) -> Map.put(body, "config", c)
        c -> Map.put(body, "config", Jason.encode!(c))
      end

    with {:ok, options} <- flatten(body) do
      case Map.keys(options) -- ~w(lua wasm config fail_open) do
        [] ->
          {:ok, %{name: name, file: file, options: options, kind: :middleware}}

        ks ->
          {:error,
           Enum.map(
             ks,
             &"#{&1}: not a middleware option (use lua, or wasm with config; fail_open)"
           )}
      end
    end
  end

  defp policy(name, body, file) do
    with {:ok, options} <- flatten(body) do
      {:ok, %{name: name, file: file, options: options}}
    end
  end

  defp no_reserved(options, containers?) do
    reserved = if containers?, do: @reserved_with_container, else: @reserved

    case Enum.filter(reserved, &Map.has_key?(options, &1)) do
      [] ->
        :ok

      ks ->
        {:error,
         Enum.map(ks, &"#{&1}: not used in files (backends: or container: say where requests go)")}
    end
  end

  # ── values ─────────────────────────────────────────────────────────────────

  @doc "Nested maps → dotted keys; scalars and lists → label strings."
  def flatten(map, prefix \\ "") do
    Enum.reduce(map, {:ok, %{}}, fn
      {k, v}, {:ok, acc} ->
        key = prefix <> to_string(k)

        case value(v) do
          {:ok, s} -> {:ok, Map.put(acc, key, s)}
          :map -> with {:ok, sub} <- flatten(v, key <> "."), do: {:ok, Map.merge(acc, sub)}
          :error -> {:error, ["#{key}: expected text, a number, true/false or a list of them"]}
        end

      _, err ->
        err
    end)
  end

  defp value(v) when is_binary(v), do: {:ok, v}
  defp value(v) when is_boolean(v), do: {:ok, to_string(v)}
  defp value(v) when is_integer(v), do: {:ok, Integer.to_string(v)}
  defp value(v) when is_float(v), do: {:ok, Float.to_string(v)}
  defp value(%{}), do: :map

  defp value(list) when is_list(list) and list != [] do
    if Enum.all?(list, &(is_binary(&1) or is_number(&1) or is_boolean(&1))),
      do: {:ok, Enum.map_join(list, ",", &to_string/1)},
      else: :error
  end

  defp value(_), do: :error

  # ── backends ───────────────────────────────────────────────────────────────

  defp backends(nil, true), do: {:ok, []}
  defp backends(b, _containers?), do: backends(b)

  defp backends(nil),
    do:
      {:error,
       ["backends: required (a list of [http://]host:port), or container: a container name"]}

  defp backends(b) when is_binary(b), do: backends([b])

  defp backends(list) when is_list(list) and list != [] do
    {oks, errs} =
      list
      |> Enum.map(&backend/1)
      |> Enum.split_with(&match?({:ok, _}, &1))

    case errs do
      [] -> {:ok, oks |> Enum.map(&elem(&1, 1)) |> Enum.uniq()}
      _ -> {:error, Enum.map(errs, &elem(&1, 1))}
    end
  end

  defp backends(_), do: {:error, ["backends: expected a list of [http://]host:port"]}

  @doc "`[http://|https://]host[:port]` → `%{host, port, tls}`; https defaults to 443."
  def backend(s) when is_binary(s) do
    s = String.trim(s)

    {tls, rest} =
      case s do
        "https://" <> r -> {true, r}
        "http://" <> r -> {false, r}
        r -> {false, r}
      end

    with [host | port] when length(port) <= 1 <-
           String.split(String.trim_trailing(rest, "/"), ":"),
         true <- Regex.match?(@host, host),
         {:ok, p} <- backend_port(port, tls) do
      {:ok, %{host: String.downcase(host), port: p, tls: tls}}
    else
      _ -> {:error, "backend #{inspect(s)}: expected [http://]host:port or https://host[:port]"}
    end
  end

  def backend(other), do: {:error, "backend #{inspect(other)}: expected [http://]host:port"}

  defp backend_port([], true), do: {:ok, 443}

  defp backend_port([port], _tls) do
    case Integer.parse(port) do
      {p, ""} when p in 1..65_535 -> {:ok, p}
      _ -> :error
    end
  end

  defp backend_port(_, _), do: :error

  @doc "Is this backend host an IPv4 literal (no DNS needed)?"
  def ip?(host), do: match?({:ok, _}, :inet.parse_ipv4strict_address(String.to_charlist(host)))

  @doc "Backend host names that need DNS."
  def hostnames(routes),
    do: for(r <- routes, b <- r.backends, not ip?(b.host), uniq: true, do: b.host) |> Enum.sort()

  # ── workloads ──────────────────────────────────────────────────────────────

  @doc """
  Routes and policies → workloads. `addresses` maps a host name to its IPv4
  addresses; a name with none adds no backend (the caller reports why).
  """
  @spec workloads([route()], [policy()], %{String.t() => [String.t()]}, String.t(), (String.t() ->
                                                                                       boolean())) ::
          [Workload.t()]
  def workloads(routes, policies, addresses, prefix \\ "edge.", denied? \\ fn _ -> false end) do
    {tcp, routes} = Enum.split_with(routes, &(Map.get(&1, :kind) in [:tcp, :udp]))
    tcp_ws = tcp_workloads(tcp, addresses, prefix, denied?)

    route_ws =
      routes
      |> Enum.with_index()
      |> Enum.flat_map(fn {r, i} ->
        labels =
          Map.new(r.options, fn {k, v} -> {prefix <> k, v} end)
          |> Map.merge(%{(prefix <> "enable") => "true", (prefix <> "network") => @network})

        # A redirect route: one workload that only carries its options.
        redirect =
          if Map.has_key?(r.options, "redirect") and r.backends == [] and
               Map.get(r, :containers, []) == [] do
            [
              %Workload{
                provider: :file,
                id: "#{r.name}:redirect",
                name: "#{r.name}@redirect",
                labels: labels,
                created_at: DateTime.from_unix!(i, :microsecond),
                group_hint: r.name,
                source: r.file
              }
            ]
          else
            []
          end

        targets =
          redirect ++
            for c <- Map.get(r, :containers, []) do
              %Workload{
                provider: :file,
                id: "#{r.name}:#{c}",
                name: "#{r.name}@#{c}",
                labels: Map.delete(labels, prefix <> "network"),
                created_at: DateTime.from_unix!(i, :microsecond),
                group_hint: r.name,
                source: r.file,
                target: c
              }
            end

        targets ++
          for b <- r.backends, ip <- ips(b.host, addresses), not denied?(denied?, r, ip) do
            %Workload{
              provider: :file,
              id: "#{r.name}@#{ip}:#{b.port}",
              name: "#{r.name}@#{ip}:#{b.port}",
              labels: Map.put(labels, prefix <> "port", Integer.to_string(b.port)),
              networks: %{@network => ip},
              exposed_ports: [b.port],
              # File order: the first route of a service decides its settings.
              created_at: DateTime.from_unix!(i, :microsecond),
              group_hint: r.name,
              source: r.file
            }
          end
      end)

    policy_ws =
      for p <- policies do
        kind = if Map.get(p, :kind) == :middleware, do: "middleware", else: "policy"

        labels =
          Map.new(p.options, fn {k, v} -> {prefix <> "#{kind}.#{p.name}." <> k, v} end)

        %Workload{
          provider: :file,
          id: "#{kind}:#{p.name}",
          name: "#{kind} #{p.name} (#{p.file})",
          source: p.file,
          labels: Map.put(labels, prefix <> "enable", "true")
        }
      end

    route_ws ++ tcp_ws ++ policy_ws
  end

  # envex's own networks and loopback are off limits for backends served
  # here; a route served only by other servers points into *their*
  # networks, which this server's addresses say nothing about.
  defp denied?(denied?, r, ip),
    do: denied?.(ip) and not Envex.Servers.elsewhere_only?(servers_of(r))

  defp servers_of(%{options: %{"servers" => s}}) when is_binary(s),
    do: s |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  defp servers_of(_), do: []

  @doc "Diagnostics for backends that resolve to a denied (internal) address."
  def denied(routes, addresses, denied?) do
    for r <- routes,
        b <- r.backends,
        ip <- ips(b.host, addresses),
        denied?(denied?, r, ip),
        uniq: true do
      diag(
        r.file,
        r.name,
        "backend #{b.host}:#{b.port} (#{ip}) is on envex's own network or loopback; not allowed"
      )
    end
  end

  # TCP and UDP routes: workloads with edge.tcp|udp.<name>.* labels. External backends
  # sit on the pseudo-network "file" with their port as target_port.
  defp tcp_workloads(routes, addresses, prefix, denied?) do
    routes
    |> Enum.with_index(10_000)
    |> Enum.flat_map(fn {r, i} ->
      kind = Atom.to_string(r.kind)
      key = fn k -> "#{prefix}#{kind}.#{r.name}.#{k}" end

      base =
        Map.new(r.options, fn {k, v} -> {key.(k), v} end)
        |> Map.put(prefix <> "enable", "true")

      at = DateTime.from_unix!(i, :microsecond)

      containers =
        for c <- r.containers do
          %Workload{
            provider: :file,
            id: "#{kind}:#{r.name}:#{c}",
            name: "#{kind}.#{r.name}@#{c}",
            labels: base,
            created_at: at,
            group_hint: r.name,
            source: r.file,
            target: c
          }
        end

      external =
        for b <- r.backends, ip <- ips(b.host, addresses), not denied?(denied?, r, ip) do
          %Workload{
            provider: :file,
            id: "#{kind}:#{r.name}@#{ip}:#{b.port}",
            name: "#{kind}.#{r.name}@#{ip}:#{b.port}",
            labels:
              base
              |> Map.put(key.("network"), @network)
              |> Map.put(key.("target_port"), Integer.to_string(b.port)),
            networks: %{@network => ip},
            exposed_ports: [b.port],
            created_at: at,
            group_hint: r.name,
            source: r.file
          }
        end

      containers ++ external
    end)
  end

  defp ips(host, addresses), do: if(ip?(host), do: [host], else: Map.get(addresses, host, []))

  # ── helpers ────────────────────────────────────────────────────────────────

  defp drop_duplicates(routes) do
    {kept, ds, _} =
      Enum.reduce(routes, {[], [], %{}}, fn r, {kept, ds, seen} ->
        case Map.fetch(seen, r.name) do
          {:ok, first} ->
            d = diag(r.file, r.name, "route #{r.name} is already defined in #{first}")
            {kept, ds ++ [d], seen}

          :error ->
            {kept ++ [r], ds, Map.put(seen, r.name, r.file)}
        end
      end)

    {kept, ds}
  end

  @doc false
  def diag(file, nil, msg), do: Diagnostic.error(:file_invalid, msg, workload: "file #{file}")

  def diag(file, name, msg),
    do: Diagnostic.error(:file_invalid, "#{name}: #{msg}", workload: "file #{file}", route: name)

  defp yaml_error(%{message: m}) when is_binary(m), do: m
  defp yaml_error(e), do: inspect(e)
end
