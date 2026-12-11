defmodule Envex.Labels do
  @moduledoc """
  Parses `edge.*` labels into route specs. See docs/LABELS.md.

  The simple form (`edge.host`) is shorthand for `edge.routes.default.host`.
  Parsing never raises: invalid routes come back as diagnostics, and the other
  routes of the same container still work.
  """

  alias Envex.Diagnostic

  defmodule Spec do
    @moduledoc "One route requested by a workload's labels."
    @type path :: {:prefix, String.t()} | {:exact, String.t()} | {:regex, String.t()}
    @type t :: %__MODULE__{}
    defstruct name: "default",
              hosts: [],
              port: nil,
              path: {:prefix, "/"},
              strip_prefix: false,
              service: nil,
              network: nil,
              protocol: :http,
              tls: false,
              tls_redirect: nil,
              timeout_ms: nil,
              priority: 0,
              weight: 1,
              healthcheck_path: nil,
              # HTTPS to the backend: name checked in its certificate (and
              # sent as SNI), or no check at all (self-signed certificates).
              backend_tls: false,
              backend_tls_servername: nil,
              backend_tls_insecure: false,
              # Host header sent to the backends (external services)
              backend_host: nil,
              # Replaces the matched path before forwarding (/anower → /route123)
              backend_path: nil,
              # Answer with a redirect instead of forwarding:
              # %{scheme, host, port, path, prefix} and the status code; an
              # empty scheme/host/path (or port 0) keeps the request's, a
              # prefix replaces just the matched path prefix.
              redirect: nil,
              redirect_code: 308,
              # Lua middleware, by name, in order (Envex.Middleware)
              middlewares: [],
              # Servers (Envoy groups) serving this route; [] = all
              servers: [],
              # Besides host and path, requests must match all of these:
              # [%{name, value, regex}] (header names lower case), a method.
              match_headers: [],
              match_query: [],
              match_method: nil,
              # Named policies, in order, then inline options (Envex.Policy).
              policies: [],
              inline: nil,
              # Copies of each request go to these services (their answers
              # are ignored): [{service, percent | nil}]; nil = mirror_percent.
              mirror: [],
              mirror_percent: 100
  end

  @route_keys ~w(host port path path.exact path.regex strip_prefix service network protocol tls
                 tls.redirect timeout priority weight healthcheck.path policies
                 backend.tls backend.tls.servername backend.tls.insecure backend.host backend.path
                 redirect redirect.code redirect.scheme redirect.host redirect.port redirect.path
                 redirect.prefix middlewares servers mirror mirror.percent)

  @doc "Whether `k` (without the prefix) is a route option."
  def route_key?(k),
    do: k in @route_keys or match_key?(k) or Envex.Policy.option_key?(k)

  defp match_key?("match.method"), do: true
  defp match_key?("match.header." <> n), do: n != "" and n != ".regex"
  defp match_key?("match.query." <> n), do: n != "" and n != ".regex"
  defp match_key?(_), do: false

  @doc """
  The first problem with request-match options (`match.method`,
  `match.header.<name>[.regex]`, `match.query.<name>[.regex]`; keys without
  the prefix), or nil. The Connector checks its Path blocks with it.
  """
  @spec match_problem(%{String.t() => String.t()}) :: String.t() | nil
  def match_problem(kv) do
    [
      field(:match_method, kv["match.method"], &method/1, []),
      matches(:match_headers, kv, "match.header.", []),
      matches(:match_query, kv, "match.query.", [])
    ]
    |> Enum.find_value(fn
      {:error, d} -> d.message
      _ -> nil
    end)
  end

  @doc """
  Returns `{:disabled, []}` when the workload hasn't opted in, otherwise
  `{:ok, specs, diagnostics}`.
  """
  @spec parse(%{String.t() => String.t()}, String.t()) ::
          {:disabled, []} | {:ok, [Spec.t()], [Diagnostic.t()]}
  def parse(labels, prefix \\ "edge.") do
    case parse_all(labels, prefix) do
      {:ok, specs, _policies, diags} -> {:ok, specs, diags}
      other -> other
    end
  end

  @doc """
  Like `parse/2`, plus the named policies the workload defines
  (`edge.policy.<name>.<option>`): `%{name => {:ok, Policy.t()} | {:error, [msg]}}`.
  A workload may define policies without routes of its own.
  """
  def parse_all(labels, prefix \\ "edge.") do
    if truthy?(labels[prefix <> "enable"]) do
      {grouped, policy_kv, unknown} = group(labels, prefix)
      {policies, policy_diags} = named_policies(policy_kv)

      unknown_diags =
        for key <- unknown do
          Diagnostic.warning(:unknown_label, "unknown label #{inspect(key)} ignored (typo?)")
        end

      {specs, diags} =
        grouped
        |> Enum.sort_by(fn {name, _} -> name end)
        |> Enum.map(fn {name, kv} -> build(name, kv) end)
        |> Enum.reduce({[], []}, fn
          {:ok, spec, warns}, {ok, ds} -> {[spec | ok], ds ++ warns}
          {:error, errs}, {ok, ds} -> {ok, ds ++ errs}
        end)

      no_routes =
        if grouped == %{} and policies == %{} and not Envex.Labels.Tcp.any?(labels, prefix) and
             not Envex.Labels.Tcp.any?(labels, prefix, :udp) and
             not Enum.any?(labels, fn {k, _} ->
               String.starts_with?(k, prefix <> "middleware.")
             end),
           do: [
             Diagnostic.error(
               :no_routes,
               "#{prefix}enable=true but no #{prefix}host, #{prefix}routes.<name>.host, #{prefix}tcp.<name>.port or #{prefix}udp.<name>.port"
             )
           ],
           else: []

      {:ok, Enum.reverse(specs), policies, unknown_diags ++ policy_diags ++ diags ++ no_routes}
    else
      {:disabled, []}
    end
  end

  @doc """
  The raw options of each label route, `%{route => %{key => value}}`, keys
  without the prefix (`edge.host` is route "default"). Empty when the
  workload hasn't opted in.
  """
  def route_options(labels, prefix \\ "edge.") do
    if truthy?(labels[prefix <> "enable"]) do
      {grouped, _, _} = group(labels, prefix)
      grouped
    else
      %{}
    end
  end

  # route name => %{key => value}, policy name => %{option => value}, and
  # unrecognised keys.
  defp group(labels, prefix) do
    Enum.reduce(labels, {%{}, %{}, []}, fn {key, value}, {acc, pols, unknown} ->
      case String.split(key, prefix, parts: 2) do
        ["", "enable"] ->
          {acc, pols, unknown}

        ["", "routes." <> rest] ->
          case String.split(rest, ".", parts: 2) do
            [name, k] when name != "" ->
              if route_key?(k),
                do: {put(acc, name, k, value), pols, unknown},
                else: {acc, pols, [key | unknown]}

            _ ->
              {acc, pols, [key | unknown]}
          end

        # TCP and UDP routes (Envex.Labels.Tcp) and middleware definitions
        # (Envex.Middleware) are parsed on their own.
        ["", "tcp." <> _] ->
          {acc, pols, unknown}

        ["", "udp." <> _] ->
          {acc, pols, unknown}

        ["", "middleware." <> _] ->
          {acc, pols, unknown}

        ["", "policy." <> rest] ->
          case String.split(rest, ".", parts: 2) do
            [name, k] when name != "" -> {acc, put(pols, name, k, value), unknown}
            _ -> {acc, pols, [key | unknown]}
          end

        ["", k] ->
          if route_key?(k),
            do: {put(acc, "default", k, value), pols, unknown},
            else: {acc, pols, [key | unknown]}

        _ ->
          {acc, pols, unknown}
      end
    end)
    |> then(fn {acc, pols, unknown} -> {acc, pols, Enum.sort(unknown)} end)
  end

  defp named_policies(policy_kv) do
    policy_kv
    |> Enum.sort()
    |> Enum.reduce({%{}, []}, fn {name, kv}, {acc, ds} ->
      ctx = [policy: name]

      case {name(name), Envex.Policy.parse(kv)} do
        {{:error, why}, _} ->
          {acc,
           ds ++ [Diagnostic.error(:invalid_policy, "policy name #{inspect(name)}: #{why}", ctx)]}

        {{:ok, _}, {:ok, p}} ->
          {Map.put(acc, name, {:ok, p}), ds}

        {{:ok, _}, {:error, errs}} ->
          diags =
            for e <- errs, do: Diagnostic.error(:invalid_policy, "policy #{name}: #{e}", ctx)

          {Map.put(acc, name, {:error, errs}), ds ++ diags}
      end
    end)
  end

  defp put(acc, name, k, v), do: Map.update(acc, name, %{k => v}, &Map.put(&1, k, v))

  defp build(name, kv) do
    ctx = [route: name]

    results = [
      # No host but a service name: a service without a route of its own
      # (it can receive mirrored copies; the compiler checks one does).
      if(kv["host"] == nil and kv["service"] != nil,
        do: {:ok, :hosts, []},
        else: field(:hosts, kv["host"], &hosts/1, ctx, required: true)
      ),
      field(:port, kv["port"], &port/1, ctx),
      field(:path, path_value(kv), &path/1, ctx),
      field(:strip_prefix, kv["strip_prefix"], &bool/1, ctx),
      field(:service, kv["service"], &name/1, ctx),
      field(:network, kv["network"], &nonempty/1, ctx),
      field(:protocol, kv["protocol"], &protocol/1, ctx),
      field(:tls, kv["tls"], &bool/1, ctx),
      field(:tls_redirect, kv["tls.redirect"], &bool/1, ctx),
      field(:timeout_ms, kv["timeout"], &duration_ms/1, ctx),
      field(:priority, kv["priority"], &integer/1, ctx),
      field(:weight, kv["weight"], &weight/1, ctx),
      field(:healthcheck_path, kv["healthcheck.path"], &abs_path/1, ctx),
      field(:policies, kv["policies"], &policy_names/1, ctx),
      field(:backend_tls, kv["backend.tls"], &bool/1, ctx),
      field(:backend_tls_servername, kv["backend.tls.servername"], &servername/1, ctx),
      field(:backend_tls_insecure, kv["backend.tls.insecure"], &bool/1, ctx),
      field(:backend_host, kv["backend.host"], &servername/1, ctx),
      field(:backend_path, kv["backend.path"], &rewrite_path/1, ctx),
      redirect_field(kv, ctx),
      field(:redirect_code, kv["redirect.code"], &redirect_code/1, ctx),
      field(:middlewares, kv["middlewares"], &policy_names/1, ctx),
      field(:servers, kv["servers"], &server_names/1, ctx),
      field(:match_method, kv["match.method"], &method/1, ctx),
      matches(:match_headers, kv, "match.header.", ctx),
      field(:mirror, kv["mirror"], &mirrors/1, ctx),
      field(:mirror_percent, kv["mirror.percent"], &percent/1, ctx),
      matches(:match_query, kv, "match.query.", ctx),
      inline(kv, ctx)
    ]

    case Enum.filter(results, &match?({:error, _}, &1)) do
      [] ->
        spec = Enum.reduce(results, %Spec{name: name}, fn {:ok, f, v}, s -> Map.put(s, f, v) end)

        case redirect_problem(spec, kv) || backend_tls_problem(spec) || backend_path_problem(spec) ||
               hostless_problem(spec) do
          nil -> {:ok, spec, warnings(spec, kv, ctx)}
          why -> {:error, [Diagnostic.error(:invalid_label, why, ctx)]}
        end

      errors ->
        {:error, Enum.map(errors, fn {:error, d} -> d end)}
    end
  end

  # A service without a host only receives mirrored copies: nothing that
  # needs a route of its own.
  defp hostless_problem(%{hosts: []} = spec) do
    cond do
      spec.redirect -> "a redirect needs a host"
      spec.mirror != [] -> "mirror needs a host: a service without one has no requests to copy"
      spec.tls -> "tls needs a host"
      true -> nil
    end
  end

  defp hostless_problem(_), do: nil

  defp warnings(spec, kv, ctx) do
    paths = Enum.count(~w(path path.exact path.regex), &Map.has_key?(kv, &1))

    multi =
      if paths > 1,
        do: [
          Diagnostic.warning(
            :ambiguous_path,
            "several path labels set; using path.exact > path.regex > path",
            ctx
          )
        ],
        else: []

    strip =
      if spec.strip_prefix and not match?({:prefix, _}, spec.path),
        do: [
          Diagnostic.warning(
            :strip_prefix_ignored,
            "strip_prefix only applies to prefix paths",
            ctx
          )
        ],
        else: []

    multi ++ strip
  end

  # Options set directly on the route; nil when there are none.
  defp inline(kv, ctx) do
    opts = Map.filter(kv, fn {k, _} -> Envex.Policy.option_key?(k) end)

    if opts == %{} do
      {:ok, :inline, nil}
    else
      case Envex.Policy.parse(opts) do
        {:ok, p} ->
          {:ok, :inline, p}

        {:error, [first | _] = errs} ->
          more = if length(errs) > 1, do: " (and #{length(errs) - 1} more)", else: ""
          {:error, Diagnostic.error(:invalid_label, first <> more, ctx)}
      end
    end
  end

  @doc "Server names (`edge.servers=main,eu-2`): Envoy groups, i.e. node clusters."
  def server_names(v) do
    names =
      v |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    cond do
      names == [] ->
        {:error, "name at least one server"}

      bad = Enum.find(names, &(not Regex.match?(~r/^[a-z0-9][a-z0-9-]{0,39}$/, &1))) ->
        {:error, "#{inspect(bad)} is not a server name (lowercase letters, digits and -)"}

      true ->
        {:ok, Enum.uniq(names)}
    end
  end

  defp policy_names(v) do
    names =
      v |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    cond do
      names == [] ->
        {:error, "name at least one policy"}

      bad = Enum.find(names, &match?({:error, _}, name(&1))) ->
        {:error, "#{inspect(bad)} is not a policy name"}

      true ->
        {:ok, Enum.uniq(names)}
    end
  end

  defp field(f, raw, parse, ctx, opts \\ [])

  defp field(f, nil, _parse, ctx, opts) do
    if opts[:required],
      do: {:error, Diagnostic.error(:missing_label, "#{label_name(f)} is required", ctx)},
      else: {:ok, f, Map.fetch!(%Spec{}, f)}
  end

  defp field(f, raw, parse, ctx, _opts) when is_binary(raw) or is_tuple(raw) do
    case parse.(raw) do
      {:ok, v} ->
        {:ok, f, v}

      {:error, why} ->
        {:error,
         Diagnostic.error(
           :invalid_label,
           "#{label_name(f)}=#{inspect(display(raw))}: #{why}",
           ctx
         )}
    end
  end

  defp label_name(:hosts), do: "host"
  defp label_name(:timeout_ms), do: "timeout"
  defp label_name(:healthcheck_path), do: "healthcheck.path"
  defp label_name(:tls_redirect), do: "tls.redirect"
  defp label_name(:backend_tls), do: "backend.tls"
  defp label_name(:backend_tls_servername), do: "backend.tls.servername"
  defp label_name(:backend_tls_insecure), do: "backend.tls.insecure"
  defp label_name(:backend_host), do: "backend.host"
  defp label_name(:backend_path), do: "backend.path"
  defp label_name(:redirect_code), do: "redirect.code"
  defp label_name(:match_method), do: "match.method"
  defp label_name(f), do: Atom.to_string(f)

  defp display({_kind, v}), do: v
  defp display(v), do: v

  defp path_value(kv) do
    cond do
      kv["path.exact"] -> {:exact, kv["path.exact"]}
      kv["path.regex"] -> {:regex, kv["path.regex"]}
      kv["path"] -> {:prefix, kv["path"]}
      true -> nil
    end
  end

  # A redirect answers by itself: options about the backend make no sense.
  defp redirect_problem(%Spec{redirect: nil}, kv) do
    if Map.has_key?(kv, "redirect.code"), do: "redirect.code needs redirect=<url>"
  end

  defp redirect_problem(%Spec{} = s, _kv) do
    cond do
      (s.backend_tls or s.backend_host) || s.backend_path || s.strip_prefix ->
        "a redirect route doesn't forward: remove backend.* and strip_prefix"

      s.redirect.prefix != "" and not match?({:prefix, _}, s.path) ->
        "redirect.prefix replaces the matched prefix: it needs a prefix path"

      true ->
        nil
    end
  end

  @redirect_parts ~w(redirect.scheme redirect.host redirect.port redirect.path redirect.prefix)

  # redirect=<url>, or the parts to change (the rest stay the request's).
  defp redirect_field(kv, ctx) do
    parts = Map.take(kv, @redirect_parts)

    cond do
      parts == %{} ->
        field(:redirect, kv["redirect"], &redirect_url/1, ctx)

      Map.has_key?(kv, "redirect") ->
        {:error,
         Diagnostic.error(
           :invalid_label,
           "use redirect=<url> or the redirect.* parts, not both",
           ctx
         )}

      Map.has_key?(parts, "redirect.path") and Map.has_key?(parts, "redirect.prefix") ->
        {:error,
         Diagnostic.error(
           :invalid_label,
           "redirect.path and redirect.prefix exclude each other",
           ctx
         )}

      true ->
        base = %{scheme: "", host: "", port: 0, path: "", prefix: ""}

        Enum.reduce_while(Enum.sort(parts), {:ok, :redirect, base}, fn {k, v}, {:ok, _, acc} ->
          case redirect_part(k, String.trim(v)) do
            {:ok, field, value} ->
              {:cont, {:ok, :redirect, Map.put(acc, field, value)}}

            {:error, why} ->
              {:halt,
               {:error, Diagnostic.error(:invalid_label, "#{k}=#{inspect(v)}: #{why}", ctx)}}
          end
        end)
        |> then(fn
          {:ok, :redirect, r} ->
            default = %{"https" => 443, "http" => 80}[r.scheme]
            {:ok, :redirect, if(r.port == default, do: %{r | port: 0}, else: r)}

          error ->
            error
        end)
    end
  end

  defp redirect_part("redirect.scheme", v) when v in ~w(http https), do: {:ok, :scheme, v}
  defp redirect_part("redirect.scheme", _), do: {:error, "http or https"}

  defp redirect_part("redirect.host", v),
    do: with({:ok, h} <- servername(v), do: {:ok, :host, h})

  defp redirect_part("redirect.port", v) do
    case Integer.parse(v) do
      {p, ""} when p in 1..65_535 -> {:ok, :port, p}
      _ -> {:error, "a port number"}
    end
  end

  defp redirect_part("redirect.path", v),
    do: with({:ok, p} <- rewrite_path(v), do: {:ok, :path, p})

  defp redirect_part("redirect.prefix", v),
    do: with({:ok, p} <- rewrite_path(v), do: {:ok, :prefix, p})

  defp backend_path_problem(%Spec{backend_path: nil}), do: nil

  defp backend_path_problem(%Spec{path: {:regex, _}}),
    do: "backend.path needs a prefix or exact path (a regex path has no part to replace)"

  defp backend_path_problem(%Spec{strip_prefix: true}),
    do: "backend.path replaces the path already; strip_prefix=true is backend.path=/"

  defp backend_path_problem(_), do: nil

  defp backend_tls_problem(%Spec{backend_tls: false} = s) do
    if s.backend_tls_servername || s.backend_tls_insecure,
      do: "backend.tls.servername and backend.tls.insecure need backend.tls=true"
  end

  defp backend_tls_problem(%Spec{protocol: :h2c}),
    do: "protocol=h2c is cleartext HTTP/2; with backend.tls use protocol=http or grpc"

  defp backend_tls_problem(%Spec{backend_tls_servername: nil, backend_tls_insecure: false}),
    do:
      "backend.tls needs backend.tls.servername (the name in the backend's certificate) " <>
        "or backend.tls.insecure=true (no check, e.g. a self-signed certificate)"

  defp backend_tls_problem(_), do: nil

  # ── value parsers ──────────────────────────────────────────────────────────

  @host ~r/^(\*\.)?([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$/

  # http(s)://host[:port][/path]. A path ("" or "/" keeps the request's)
  # replaces the whole path; the query string is always kept.
  defp redirect_url(v) do
    with {:ok,
          %URI{
            scheme: s,
            host: h,
            port: port,
            path: path,
            query: nil,
            fragment: nil,
            userinfo: nil
          } = u}
         when s in ["http", "https"] and is_binary(h) and h != "" <- URI.new(String.trim(v)),
         true <- Regex.match?(@host, String.downcase(h)) and not String.starts_with?(h, "*") do
      default_port = if s == "https", do: 443, else: 80
      path = if path in [nil, "", "/"], do: "", else: path

      {:ok,
       %{
         scheme: s,
         host: String.downcase(u.host),
         port: if(port == default_port, do: 0, else: port),
         path: path,
         prefix: ""
       }}
    else
      _ -> {:error, "a URL like https://example.com or https://example.com/new (no query)"}
    end
  end

  defp redirect_code(v) do
    case Integer.parse(String.trim(v)) do
      {c, ""} when c in [301, 302, 303, 307, 308] -> {:ok, c}
      _ -> {:error, "301, 302, 303, 307 or 308"}
    end
  end

  # An absolute path made of URL path characters, no query or fragment.
  defp rewrite_path(v) do
    v = String.trim(v)

    if Regex.match?(~r{^/[A-Za-z0-9._~!$&'()*+,;=:@%/-]*$}, v) and not String.contains?(v, "//"),
      do: {:ok, v},
      else: {:error, "an absolute path like /route123 (no query, no //)"}
  end

  defp servername(v) do
    v = v |> String.trim() |> String.downcase()

    if Regex.match?(@host, v) and not String.starts_with?(v, "*."),
      do: {:ok, v},
      else: {:error, "not a host name"}
  end

  defp hosts(raw) do
    hosts =
      raw
      |> String.split(",", trim: true)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

    cond do
      hosts == [] ->
        {:error, "no hosts"}

      bad = Enum.find(hosts, &(&1 != "*" and not Regex.match?(@host, &1))) ->
        {:error, "#{inspect(bad)} is not a valid host"}

      true ->
        {:ok, Enum.uniq(hosts)}
    end
  end

  defp port(raw) do
    case Integer.parse(String.trim(raw)) do
      {p, ""} when p in 1..65_535 -> {:ok, p}
      _ -> {:error, "must be a port number 1-65535"}
    end
  end

  defp path({:regex, ""}), do: {:error, "must not be empty"}
  defp path({:regex, _} = p), do: {:ok, p}

  defp path({kind, v}) do
    if String.starts_with?(v, "/"), do: {:ok, {kind, v}}, else: {:error, "must start with /"}
  end

  @methods ~w(GET HEAD POST PUT DELETE CONNECT OPTIONS TRACE PATCH)

  defp method(v) do
    m = v |> String.trim() |> String.upcase()
    if m in @methods, do: {:ok, m}, else: {:error, "must be one of #{Enum.join(@methods, ", ")}"}
  end

  # match.header.<name>[.regex] / match.query.<name>[.regex] → sorted
  # [%{name, value, regex}]; header names lower case.
  defp matches(f, kv, prefix, ctx) do
    entries =
      for {k, v} <- kv, String.starts_with?(k, prefix) do
        rest = String.replace_prefix(k, prefix, "")

        {name, regex} =
          if String.ends_with?(rest, ".regex"),
            do: {String.replace_suffix(rest, ".regex", ""), true},
            else: {rest, false}

        name = if f == :match_headers, do: String.downcase(name), else: name
        {k, %{name: name, value: v, regex: regex}}
      end

    problem =
      Enum.find_value(entries, fn {k, m} ->
        cond do
          f == :match_headers and not Regex.match?(~r/\A[a-z0-9!#$%&'*+.^_`|~-]{1,100}\z/, m.name) ->
            "#{k}: not a header name"

          f == :match_query and not Regex.match?(~r/\A[^&=#? ]{1,128}\z/, m.name) ->
            "#{k}: not a query parameter name"

          m.regex and match?({:error, _}, regex_check(m.value)) ->
            "#{k}=#{inspect(m.value)}: #{elem(regex_check(m.value), 1)}"

          true ->
            nil
        end
      end)

    dupes = entries |> Enum.map(fn {_, m} -> m.name end) |> then(&(&1 -- Enum.uniq(&1)))

    cond do
      problem ->
        {:error, Diagnostic.error(:invalid_label, problem, ctx)}

      dupes != [] ->
        {:error,
         Diagnostic.error(
           :invalid_label,
           "#{prefix}#{hd(dupes)} is set both exactly and as .regex; keep one",
           ctx
         )}

      true ->
        {:ok, f, entries |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.name)}
    end
  end

  defp regex_check(""), do: {:error, "must not be empty"}

  defp regex_check(re) do
    case Regex.compile(re) do
      {:ok, _} -> :ok
      {:error, {why, _}} -> {:error, "not a regular expression (#{why})"}
    end
  end

  defp abs_path(v),
    do: if(String.starts_with?(v, "/"), do: {:ok, v}, else: {:error, "must start with /"})

  defp bool(v) do
    case String.downcase(String.trim(v)) do
      t when t in ~w(true 1 yes on) -> {:ok, true}
      f when f in ~w(false 0 no off) -> {:ok, false}
      _ -> {:error, "must be true or false"}
    end
  end

  defp truthy?(nil), do: false
  defp truthy?(v), do: bool(v) == {:ok, true}

  defp name(v) do
    if Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$/, v),
      do: {:ok, v},
      else: {:error, "use letters, digits, '.', '_' or '-' (max 63)"}
  end

  defp nonempty(v),
    do: if(String.trim(v) == "", do: {:error, "must not be empty"}, else: {:ok, String.trim(v)})

  defp protocol(v) do
    case String.downcase(v) do
      "http" -> {:ok, :http}
      "h2c" -> {:ok, :h2c}
      "grpc" -> {:ok, :grpc}
      _ -> {:error, "must be http, h2c or grpc"}
    end
  end

  defp integer(v) do
    case Integer.parse(String.trim(v)) do
      {i, ""} -> {:ok, i}
      _ -> {:error, "must be an integer"}
    end
  end

  # "app-next, recorder:10": services, each with its own share or nil.
  defp mirrors(v) do
    entries =
      v |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      {n, pct} =
        case String.split(e, ":", parts: 2) do
          [n, p] -> {String.trim(n), percent(p)}
          [n] -> {n, {:ok, nil}}
        end

      cond do
        match?({:error, _}, name(n)) ->
          {:halt, {:error, "#{inspect(n)} is not a service name"}}

        match?({:error, _}, pct) ->
          {:halt, {:error, "#{e}: the share must be a percentage 1-100"}}

        List.keymember?(acc, n, 0) ->
          {:halt, {:error, "#{n} is named twice"}}

        true ->
          {:cont, {:ok, acc ++ [{n, elem(pct, 1)}]}}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "name at least one service"}
      other -> other
    end
  end

  defp percent(v) do
    case integer(String.trim_trailing(String.trim(v), "%")) do
      {:ok, p} when p in 1..100 -> {:ok, p}
      _ -> {:error, "must be a percentage 1-100"}
    end
  end

  defp weight(v) do
    case integer(v) do
      {:ok, w} when w in 1..128 -> {:ok, w}
      _ -> {:error, "must be an integer 1-128"}
    end
  end

  @doc false
  def duration_ms(v) do
    case Regex.run(~r/^\s*(\d+)\s*(ms|s|m|h)?\s*$/, v) do
      [_, n] -> {:ok, String.to_integer(n)}
      [_, n, "ms"] -> {:ok, String.to_integer(n)}
      [_, n, "s"] -> {:ok, String.to_integer(n) * 1_000}
      [_, n, "m"] -> {:ok, String.to_integer(n) * 60_000}
      [_, n, "h"] -> {:ok, String.to_integer(n) * 3_600_000}
      _ -> {:error, "use e.g. 500ms, 15s, 2m"}
    end
    |> case do
      {:ok, ms} when ms > 0 and ms <= 86_400_000 -> {:ok, ms}
      {:ok, _} -> {:error, "must be between 1ms and 24h"}
      err -> err
    end
  end
end
