defmodule Envex.Policy do
  @moduledoc """
  Per-route options ("policies"), see docs/LABELS.md.

  The same option keys work in a named policy
  (`edge.policy.<name>.<option>`) and inline on a route
  (`edge.<option>`, `edge.routes.<route>.<option>`).

  A field left `nil` is "not set", so `merge/2` only overrides what the
  later policy sets. Header rules combine (a later value for the same
  header wins).

  Pure: parsing and merging never touch the outside world.
  """

  @type cors :: %{
          origins: [String.t()],
          methods: [String.t()],
          headers: [String.t()],
          expose: [String.t()],
          credentials: boolean(),
          max_age_s: non_neg_integer() | nil
        }

  @type t :: %__MODULE__{
          request_set: %{String.t() => String.t()},
          request_add: %{String.t() => String.t()},
          request_remove: [String.t()],
          query_set: %{String.t() => String.t()},
          query_remove: [String.t()],
          response_set: %{String.t() => String.t()},
          response_add: %{String.t() => String.t()},
          response_remove: [String.t()],
          ip_allow: [String.t()] | nil,
          cors: cors() | nil,
          rate_limit:
            %{requests: pos_integer(), per_s: pos_integer(), burst: pos_integer()} | nil,
          compress: boolean() | nil,
          retries: non_neg_integer() | nil,
          timeout_ms: pos_integer() | nil,
          basic_auth: %{users: %{String.t() => String.t()}, realm: String.t() | nil} | nil,
          forward_auth:
            %{url: String.t(), response_headers: [String.t()], timeout_ms: pos_integer() | nil}
            | nil,
          signin: :envex | nil,
          signin_groups: [String.t()] | nil,
          signin_users: [String.t()] | nil
        }

  defstruct request_set: %{},
            # Added after any value the request already has (not replacing it).
            request_add: %{},
            request_remove: [],
            # Query parameters set/removed before forwarding (values may use
            # request variables, Envex.Transform).
            query_set: %{},
            query_remove: [],
            response_set: %{},
            response_add: %{},
            response_remove: [],
            ip_allow: nil,
            cors: nil,
            rate_limit: nil,
            compress: nil,
            retries: nil,
            timeout_ms: nil,
            basic_auth: nil,
            forward_auth: nil,
            signin: nil,
            # envex sign-in only for these IdP groups / user names (either).
            signin_groups: nil,
            signin_users: nil

  # JSON (the API): everything but password hashes, which never leave the
  # labels, the IR and xds_server.
  defimpl Jason.Encoder do
    def encode(p, opts) do
      auth = p.basic_auth && %{users: Map.keys(p.basic_auth.users), realm: p.basic_auth.realm}

      p
      |> Map.from_struct()
      |> Map.put(:basic_auth, auth)
      |> Jason.Encode.map(opts)
    end
  end

  @simple ~w(ipallow cors.origins cors.methods cors.headers cors.expose cors.credentials cors.maxage
             ratelimit ratelimit.burst compress retries timeout headers.request.remove
             headers.response.remove basicauth.realm forwardauth.url forwardauth.response_headers
             forwardauth.timeout signin signin.groups signin.users query.remove)
  # Options whose key ends in a name: header to set, user name.
  @header_set ~w(headers.request.set. headers.response.set. headers.request.add.
                 headers.response.add. basicauth.users. query.set.)

  @doc "Is `key` (after the route prefix) a policy option?"
  def option_key?(key) when key in @simple, do: true

  def option_key?(key) do
    Enum.any?(@header_set, fn p ->
      String.starts_with?(key, p) and byte_size(key) > byte_size(p)
    end)
  end

  @doc "Every option key, for docs and suggestions."
  def option_keys,
    do:
      @simple ++
        ["headers.request.set.<Header-Name>", "headers.response.set.<Header-Name>"] ++
        ["headers.request.add.<Header-Name>", "headers.response.add.<Header-Name>"] ++
        ["query.set.<name>"] ++
        ["basicauth.users.<user>"]

  @doc "Empty policy: nothing set."
  def empty, do: %__MODULE__{}

  def empty?(%__MODULE__{} = p), do: p == %__MODULE__{}

  @doc """
  Parses option labels (`%{"ratelimit" => "100/s", ...}`, keys without
  prefix). `{:ok, policy}` or `{:error, [message]}`, every problem listed.
  """
  def parse(kv) when is_map(kv) do
    {policy, errors} =
      kv
      |> Enum.sort()
      |> Enum.reduce({%__MODULE__{}, []}, fn {k, v}, {p, errs} ->
        case apply_option(p, k, v) do
          {:ok, p} -> {p, errs}
          {:error, why} -> {p, ["#{k}=#{inspect(v)}: #{why}" | errs]}
        end
      end)

    errors = Enum.reverse(errors) ++ cross_checks(policy, kv)
    if errors == [], do: {:ok, policy}, else: {:error, errors}
  end

  defp cross_checks(p, kv) do
    cors =
      if p.cors && p.cors.origins == [] do
        ["cors.* needs cors.origins (e.g. https://app.example.com or *)"]
      else
        []
      end

    creds =
      if p.cors && p.cors.credentials && "*" in p.cors.origins do
        ["cors.credentials=true can't be combined with cors.origins=* (browsers refuse it)"]
      else
        []
      end

    burst =
      if Map.has_key?(kv, "ratelimit.burst") and not Map.has_key?(kv, "ratelimit") do
        ["ratelimit.burst needs ratelimit (e.g. ratelimit=100/s)"]
      else
        []
      end

    realm =
      if Map.has_key?(kv, "basicauth.realm") and p.basic_auth.users == %{} do
        ["basicauth.realm needs at least one basicauth.users.<user>"]
      else
        []
      end

    forward =
      if p.forward_auth && p.forward_auth.url == nil do
        ["forwardauth.* needs forwardauth.url (e.g. http://authelia:9091/api/authz/forward-auth)"]
      else
        []
      end

    cors ++ creds ++ burst ++ realm ++ forward
  end

  # ── options ────────────────────────────────────────────────────────────────

  defp apply_option(p, "ipallow", v) do
    with {:ok, cidrs} <- cidrs(v), do: {:ok, %{p | ip_allow: cidrs}}
  end

  defp apply_option(p, "cors." <> k, v), do: cors(p, k, v)

  defp apply_option(p, "ratelimit", v) do
    with {:ok, {n, per}} <- rate(v) do
      burst = if p.rate_limit, do: p.rate_limit.burst, else: n
      {:ok, %{p | rate_limit: %{requests: n, per_s: per, burst: max(burst, n)}}}
    end
  end

  # Sorted keys: "ratelimit" comes before "ratelimit.burst".
  defp apply_option(p, "ratelimit.burst", v) do
    case int(v, 1, 1_000_000) do
      {:ok, b} when p.rate_limit != nil and b >= p.rate_limit.requests ->
        {:ok, %{p | rate_limit: %{p.rate_limit | burst: b}}}

      {:ok, _} when p.rate_limit != nil ->
        {:error, "must be at least the rate (#{p.rate_limit.requests})"}

      {:ok, _} ->
        {:ok, p}

      err ->
        err
    end
  end

  defp apply_option(p, "compress", v),
    do: with({:ok, b} <- bool(v), do: {:ok, %{p | compress: b}})

  defp apply_option(p, "retries", v),
    do: with({:ok, n} <- int(v, 0, 10), do: {:ok, %{p | retries: n}})

  defp apply_option(p, "timeout", v),
    do: with({:ok, ms} <- Envex.Labels.duration_ms(v), do: {:ok, %{p | timeout_ms: ms}})

  defp apply_option(p, "headers.request.remove", v),
    do: with({:ok, hs} <- header_names(v), do: {:ok, %{p | request_remove: hs}})

  defp apply_option(p, "headers.response.remove", v),
    do: with({:ok, hs} <- header_names(v), do: {:ok, %{p | response_remove: hs}})

  defp apply_option(p, "query.set." <> name, v) do
    with {:ok, n} <- query_name(name),
         {:ok, val} <- header_value(v),
         do: {:ok, %{p | query_set: Map.put(p.query_set, n, val)}}
  end

  defp apply_option(p, "query.remove", v) do
    names =
      v |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    case Enum.find(names, &(query_name(&1) != {:ok, &1})) do
      nil when names != [] -> {:ok, %{p | query_remove: Enum.uniq(names)}}
      nil -> {:error, "list the query parameters to remove"}
      bad -> {:error, "#{inspect(bad)} is not a query parameter name"}
    end
  end

  defp apply_option(p, "headers.request.set." <> name, v) do
    with {:ok, n} <- header_name(name),
         {:ok, val} <- header_value(v),
         do: {:ok, %{p | request_set: Map.put(p.request_set, n, val)}}
  end

  defp apply_option(p, "headers.request.add." <> name, v) do
    with {:ok, n} <- header_name(name),
         {:ok, val} <- header_value(v),
         do: {:ok, %{p | request_add: Map.put(p.request_add, n, val)}}
  end

  defp apply_option(p, "headers.response.add." <> name, v) do
    with {:ok, n} <- header_name(name),
         {:ok, val} <- header_value(v),
         do: {:ok, %{p | response_add: Map.put(p.response_add, n, val)}}
  end

  defp apply_option(p, "headers.response.set." <> name, v) do
    with {:ok, n} <- header_name(name),
         {:ok, val} <- header_value(v),
         do: {:ok, %{p | response_set: Map.put(p.response_set, n, val)}}
  end

  defp apply_option(p, "basicauth.users." <> user, v) do
    with {:ok, user} <- auth_user(user),
         {:ok, hash} <- password_hash(v) do
      auth = p.basic_auth || %{users: %{}, realm: nil}
      {:ok, %{p | basic_auth: %{auth | users: Map.put(auth.users, user, hash)}}}
    end
  end

  defp apply_option(p, "basicauth.realm", v) do
    v = String.trim(v)

    if v != "" and String.length(v) <= 100 and String.match?(v, ~r/^[\x20-\x7e]+$/) and
         not String.contains?(v, ["\"", "\\"]) do
      auth = p.basic_auth || %{users: %{}, realm: nil}
      {:ok, %{p | basic_auth: %{auth | realm: v}}}
    else
      {:error, "use up to 100 printable ASCII characters, without quotes or backslashes"}
    end
  end

  defp apply_option(p, "forwardauth." <> k, v) do
    fa = p.forward_auth || %{url: nil, response_headers: [], timeout_ms: nil}

    result =
      case k do
        "url" ->
          with {:ok, url} <- auth_url(v), do: {:ok, %{fa | url: url}}

        "response_headers" ->
          with {:ok, hs} <- header_names(v), do: {:ok, %{fa | response_headers: hs}}

        "timeout" ->
          with {:ok, ms} <- Envex.Labels.duration_ms(v), do: {:ok, %{fa | timeout_ms: ms}}

        _ ->
          {:error, "unknown option"}
      end

    with {:ok, fa} <- result, do: {:ok, %{p | forward_auth: fa}}
  end

  defp apply_option(p, "signin", v) do
    case String.downcase(String.trim(v)) do
      "envex" -> {:ok, %{p | signin: :envex}}
      _ -> {:error, "the only sign-in is envex (edge.signin=envex); see forwardauth.* for others"}
    end
  end

  defp apply_option(p, "signin.groups", v) do
    with {:ok, list} <- signin_list(v, "group"), do: {:ok, %{p | signin_groups: list}}
  end

  defp apply_option(p, "signin.users", v) do
    with {:ok, list} <- signin_list(v, "user"), do: {:ok, %{p | signin_users: list}}
  end

  defp apply_option(_p, k, _v), do: {:error, "unknown option #{inspect(k)}"}

  @max_signin_names 32

  # Comma-separated names: groups as the IdP names them, user names.
  defp signin_list(v, what) do
    names =
      v
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      names == [] ->
        {:error, "list at least one #{what}"}

      length(names) > @max_signin_names ->
        {:error, "at most #{@max_signin_names} names"}

      Enum.any?(names, &(byte_size(&1) > 128 or String.match?(&1, ~r/[[:cntrl:]]/u))) ->
        {:error, "names are at most 128 characters, without control characters"}

      true ->
        {:ok, names}
    end
  end

  @doc false
  # http(s)://host[:port]/path[?query], no credentials, no fragment.
  def auth_url(v) do
    v = String.trim(v)

    case URI.new(v) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if String.match?(host, ~r/^[A-Za-z0-9._-]{1,253}$/) and
             (uri.path || "/") |> String.starts_with?("/") do
          {:ok, URI.to_string(%{uri | path: uri.path || "/"})}
        else
          {:error, "use a URL like http://authelia:9091/api/authz/forward-auth"}
        end

      _ ->
        {:error,
         "use an http(s) URL without user:password, e.g. http://authelia:9091/api/authz/forward-auth"}
    end
  end

  defp auth_user(name) do
    if String.match?(name, ~r/^[A-Za-z0-9._@-]{1,64}$/),
      do: {:ok, name},
      else: {:error, "user names are 1-64 letters, digits, . _ @ -"}
  end

  @doc false
  # Only salted, slow hashes: bcrypt or argon2id (PHC). The plain or SHA-1
  # forms htpasswd also writes are refused: labels are readable by anyone
  # who can run `docker inspect`.
  def password_hash(v) do
    v = String.trim(v)

    cond do
      String.match?(v, ~r/^\$2[aby]\$(0[4-9]|[12]\d|3[01])\$[.\/A-Za-z0-9]{53}$/) ->
        {:ok, v}

      String.match?(
        v,
        ~r/^\$argon2id\$v=19\$m=\d{1,7},t=\d{1,3},p=\d{1,3}\$[A-Za-z0-9+\/]{11,}\$[A-Za-z0-9+\/]{16,}$/
      ) ->
        {:ok, v}

      String.starts_with?(v, ["{SHA}", "$apr1$", "$1$", "$5$", "$6$"]) ->
        {:error,
         "this hash type is too weak; use bcrypt (htpasswd -nB) or argon2id (just basicauth-hash)"}

      true ->
        {:error,
         "must be a bcrypt or argon2id hash, never the password (make one with: just basicauth-hash <user>)"}
    end
  end

  defp cors(p, k, v) do
    c =
      p.cors ||
        %{origins: [], methods: [], headers: [], expose: [], credentials: false, max_age_s: nil}

    result =
      case k do
        "origins" ->
          with {:ok, os} <- origins(v), do: {:ok, %{c | origins: os}}

        "methods" ->
          with {:ok, ms} <- methods(v), do: {:ok, %{c | methods: ms}}

        "headers" ->
          with {:ok, hs} <- header_names(v), do: {:ok, %{c | headers: hs}}

        "expose" ->
          with {:ok, hs} <- header_names(v), do: {:ok, %{c | expose: hs}}

        "credentials" ->
          with {:ok, b} <- bool(v), do: {:ok, %{c | credentials: b}}

        "maxage" ->
          with {:ok, ms} <- Envex.Labels.duration_ms(v),
               do: {:ok, %{c | max_age_s: div(ms, 1000)}}

        _ ->
          {:error, "unknown option"}
      end

    with {:ok, c} <- result, do: {:ok, %{p | cors: c}}
  end

  # ── merge ──────────────────────────────────────────────────────────────────

  @doc "`b` over `a`: fields `b` sets win; header rules combine."
  def merge(%__MODULE__{} = a, %__MODULE__{} = b) do
    %__MODULE__{
      request_set: Map.merge(a.request_set, b.request_set),
      request_add: Map.merge(a.request_add, b.request_add),
      request_remove: Enum.uniq(a.request_remove ++ b.request_remove),
      query_set: Map.merge(a.query_set, b.query_set),
      query_remove: Enum.uniq(a.query_remove ++ b.query_remove),
      response_set: Map.merge(a.response_set, b.response_set),
      response_add: Map.merge(a.response_add, b.response_add),
      response_remove: Enum.uniq(a.response_remove ++ b.response_remove),
      ip_allow: b.ip_allow || a.ip_allow,
      cors: b.cors || a.cors,
      rate_limit: b.rate_limit || a.rate_limit,
      compress: if(is_nil(b.compress), do: a.compress, else: b.compress),
      retries: b.retries || a.retries,
      timeout_ms: b.timeout_ms || a.timeout_ms,
      basic_auth: merge_auth(a.basic_auth, b.basic_auth),
      # One auth service per route: a later one replaces it whole.
      forward_auth: b.forward_auth || a.forward_auth,
      signin: b.signin || a.signin,
      signin_groups: b.signin_groups || a.signin_groups,
      signin_users: b.signin_users || a.signin_users
    }
  end

  defp signin_text(p) do
    Enum.join(
      [
        "envex console account",
        p.signin_groups && "groups " <> Enum.join(p.signin_groups, ", "),
        p.signin_users && "users " <> Enum.join(p.signin_users, ", ")
      ]
      |> Enum.filter(& &1),
      "\n"
    )
  end

  # Users add up (a later hash for the same name wins); a later realm wins.
  defp merge_auth(nil, b), do: b
  defp merge_auth(a, nil), do: a

  defp merge_auth(a, b),
    do: %{users: Map.merge(a.users, b.users), realm: b.realm || a.realm}

  @doc "Merges in order (later wins)."
  def merge_all(policies), do: Enum.reduce(policies, empty(), &merge(&2, &1))

  @doc "Short human list of what a policy does, for the console."
  def summary(%__MODULE__{} = p) do
    [
      p.ip_allow && "IP allow-list (#{length(p.ip_allow)})",
      p.cors && "CORS #{Enum.join(p.cors.origins, ", ")}",
      p.rate_limit && "rate limit #{rate_text(p.rate_limit)}",
      p.basic_auth && "basic auth (#{plural(map_size(p.basic_auth.users), "user")})",
      p.signin == :envex && "envex sign-in",
      p.forward_auth && "forward auth (#{URI.parse(p.forward_auth.url).authority})",
      p.compress == true && "compression",
      p.retries && "#{p.retries} retries",
      p.timeout_ms && "timeout #{p.timeout_ms} ms",
      header_count(p.request_set, p.request_add, p.request_remove) > 0 &&
        "request headers (#{header_count(p.request_set, p.request_add, p.request_remove)})",
      header_count(p.response_set, p.response_add, p.response_remove) > 0 &&
        "response headers (#{header_count(p.response_set, p.response_add, p.response_remove)})",
      map_size(p.query_set) + length(p.query_remove) > 0 &&
        "query (#{map_size(p.query_set) + length(p.query_remove)})"
    ]
    |> Enum.filter(& &1)
  end

  defp header_count(set, add, remove), do: map_size(set) + map_size(add) + length(remove)

  @doc """
  Every option with its value, in the order requests meet them in Envoy:
  `[{label, value}]`, for display.
  """
  def details(%__MODULE__{} = p) do
    headers = fn set, add, remove ->
      Enum.map(Enum.sort(set), fn {k, v} -> "set #{k}: #{v}" end) ++
        Enum.map(Enum.sort(add), fn {k, v} -> "add #{k}: #{v}" end) ++
        Enum.map(remove, &"remove #{&1}")
    end

    [
      p.cors &&
        {"CORS",
         Enum.join(
           [
             "origins " <> Enum.join(p.cors.origins, ", "),
             p.cors.methods != [] && "methods " <> Enum.join(p.cors.methods, ", "),
             p.cors.headers != [] && "headers " <> Enum.join(p.cors.headers, ", "),
             p.cors.expose != [] && "expose " <> Enum.join(p.cors.expose, ", "),
             p.cors.credentials && "with credentials",
             p.cors.max_age_s && "max age #{p.cors.max_age_s} s"
           ]
           |> Enum.filter(& &1),
           "; "
         )},
      p.ip_allow && {"IP allow-list", Enum.join(p.ip_allow, ", ")},
      p.rate_limit && {"Rate limit", rate_text(p.rate_limit)},
      p.basic_auth &&
        {"Basic auth",
         "users " <>
           Enum.join(Enum.sort(Map.keys(p.basic_auth.users)), ", ") <>
           if(p.basic_auth.realm, do: "\nrealm #{p.basic_auth.realm}", else: "")},
      header_count(p.request_set, p.request_add, p.request_remove) > 0 &&
        {"Request headers",
         Enum.join(headers.(p.request_set, p.request_add, p.request_remove), "\n")},
      header_count(p.response_set, p.response_add, p.response_remove) > 0 &&
        {"Response headers",
         Enum.join(headers.(p.response_set, p.response_add, p.response_remove), "\n")},
      map_size(p.query_set) + length(p.query_remove) > 0 &&
        {"Query parameters", Enum.join(headers.(p.query_set, %{}, p.query_remove), "\n")},
      p.signin == :envex && {"Sign-in", signin_text(p)},
      p.forward_auth &&
        {"Forward auth",
         Enum.join(
           [
             p.forward_auth.url,
             p.forward_auth.response_headers != [] &&
               "copies " <> Enum.join(p.forward_auth.response_headers, ", "),
             p.forward_auth.timeout_ms && "timeout #{p.forward_auth.timeout_ms} ms"
           ]
           |> Enum.filter(& &1),
           "\n"
         )},
      p.compress != nil && {"Compression", if(p.compress, do: "on", else: "off")},
      p.retries && {"Retries", "#{p.retries}"},
      p.timeout_ms && {"Timeout", "#{p.timeout_ms} ms"}
    ]
    |> Enum.filter(& &1)
  end

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  def rate_text(%{requests: n, per_s: per, burst: b}) do
    unit = %{1 => "s", 60 => "min", 3600 => "h"}[per] || "#{per}s"
    if b > n, do: "#{n}/#{unit}, burst #{b}", else: "#{n}/#{unit}"
  end

  # ── value parsers ──────────────────────────────────────────────────────────

  defp list(v),
    do: v |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp cidrs(v) do
    case list(v) do
      [] ->
        {:error, "give at least one address or network, e.g. 203.0.113.0/24"}

      items ->
        Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
          case cidr(item) do
            {:ok, c} -> {:cont, {:ok, acc ++ [c]}}
            :error -> {:halt, {:error, "#{inspect(item)} is not an IP address or CIDR network"}}
          end
        end)
    end
  end

  @doc false
  # "203.0.113.7" -> "203.0.113.7/32"; "2001:db8::/32" stays. Returns the
  # canonical "address/prefix" or :error.
  def cidr(item) do
    {addr, len} =
      case String.split(item, "/", parts: 2) do
        [a, l] -> {a, l}
        [a] -> {a, nil}
      end

    with {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(addr)),
         max = if(tuple_size(ip) == 4, do: 32, else: 128),
         {:ok, prefix} <- prefix(len, max) do
      {:ok, "#{:inet.ntoa(ip)}/#{prefix}"}
    else
      _ -> :error
    end
  end

  defp prefix(nil, max), do: {:ok, max}

  defp prefix(len, max) do
    case Integer.parse(len) do
      {n, ""} when n >= 0 and n <= max -> {:ok, n}
      _ -> :error
    end
  end

  defp rate(v) do
    case Regex.run(
           ~r/^\s*(\d+)\s*\/\s*(s|sec|second|m|min|minute|h|hour)\s*$/,
           String.downcase(v)
         ) do
      [_, n, unit] ->
        per =
          if(String.starts_with?(unit, "s"),
            do: 1,
            else: if(String.starts_with?(unit, "m"), do: 60, else: 3600)
          )

        case int(n, 1, 1_000_000) do
          {:ok, n} -> {:ok, {n, per}}
          err -> err
        end

      _ ->
        {:error, "use requests per time, e.g. 100/s, 600/min or 10000/h"}
    end
  end

  defp origins(v) do
    case list(v) do
      [] ->
        {:error, "give at least one origin"}

      ["*"] ->
        {:ok, ["*"]}

      os ->
        case Enum.find(os, &(not origin?(&1))) do
          nil ->
            {:ok, os}

          bad ->
            {:error, "#{inspect(bad)} is not an origin like https://app.example.com (or use *)"}
        end
    end
  end

  defp origin?(o) do
    case URI.parse(o) do
      %URI{scheme: s, host: h, path: p, query: nil, fragment: nil}
      when s in ["http", "https"] and is_binary(h) and h != "" and p in [nil, ""] ->
        true

      _ ->
        false
    end
  end

  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  defp methods(v) do
    ms = v |> list() |> Enum.map(&String.upcase/1)

    case Enum.find(ms, &(&1 not in @methods)) do
      nil when ms != [] -> {:ok, Enum.uniq(ms)}
      nil -> {:error, "give at least one method"}
      bad -> {:error, "#{inspect(bad)} is not one of #{Enum.join(@methods, ", ")}"}
    end
  end

  @reserved ~w(host content-length transfer-encoding connection upgrade te trailer keep-alive)
  defp header_name(n) do
    n = String.downcase(String.trim(n))

    cond do
      not Regex.match?(~r/^[a-z0-9!#$%&'*+.^_`|~-]{1,100}$/, n) ->
        {:error, "#{inspect(n)} is not a header name"}

      n in @reserved ->
        {:error, "#{n} is managed by Envoy and can't be changed here"}

      true ->
        {:ok, n}
    end
  end

  defp header_names(v) do
    Enum.reduce_while(list(v), {:ok, []}, fn n, {:ok, acc} ->
      case header_name(n) do
        {:ok, n} -> {:cont, {:ok, acc ++ [n]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "give at least one header name"}
      other -> other
    end
  end

  # One line; variables like {client_ip} allowed (Envex.Transform).
  defp header_value(v) do
    cond do
      String.length(v) > 1000 or String.contains?(v, ["\r", "\n", <<0>>]) ->
        {:error, "values must be one line, at most 1000 characters"}

      true ->
        with :ok <- Envex.Transform.check(v), do: {:ok, v}
    end
  end

  defp query_name(n) do
    if Regex.match?(~r/^[A-Za-z0-9._~-]{1,128}$/, n),
      do: {:ok, n},
      else: {:error, "query parameter names are letters, digits and . _ ~ -"}
  end

  defp bool(v) do
    case String.downcase(String.trim(v)) do
      t when t in ~w(true 1 yes on) -> {:ok, true}
      f when f in ~w(false 0 no off) -> {:ok, false}
      _ -> {:error, "must be true or false"}
    end
  end

  defp int(v, min, max) do
    case Integer.parse(String.trim(v)) do
      {n, ""} when n >= min and n <= max -> {:ok, n}
      _ -> {:error, "must be a whole number #{min}-#{max}"}
    end
  end
end
