defmodule EnvexWeb.DomainText do
  @moduledoc """
  Translates text made by the domain (diagnostics, policy summaries, timeline
  titles, health, certificate states, validation errors) when the console
  shows it.

  The domain keeps writing plain English: logs, `/api/v1` and tests read it
  as is. Each message shape is listed here once as a template in the Gettext
  domain `"domain"` (`priv/gettext/*/LC_MESSAGES/domain.po`). At render time
  `dt/1` matches the English text against the templates, translates the values
  it captured (they are often messages themselves), and fills in the
  translated template. Composite text is split on lines, `"; "`, `" · "` and
  the first `": "`, and the parts are translated one by one. Text that matches
  nothing is shown as it is, in English.

  When a domain message changes, change its template here too; the
  `DomainTextTest` round-trips every template.
  """
  use Gettext, backend: EnvexWeb.Gettext

  @max_depth 4

  @doc "The text in the current locale (or as is when nothing matches)."
  def dt(text) when is_binary(text) do
    if Gettext.get_locale(EnvexWeb.Gettext) == "en", do: text, else: translate(text, 0)
  end

  def dt(other), do: other

  @doc "Every English pattern with its msgid (for tests)."
  def patterns, do: Enum.map(entries(), &{&1.msgid, &1.pattern})

  # ── matching ───────────────────────────────────────────────────────────────

  defp translate(text, depth) when depth > @max_depth, do: text

  defp translate(text, depth) do
    case match(text, depth) do
      {:ok, out} -> out
      :error -> split(text, depth)
    end
  end

  defp match(text, depth) do
    Enum.find_value(compiled(), :error, fn e ->
      with true <- String.contains?(text, e.anchor),
           %{} = caps <- Regex.named_captures(e.regex, text) do
        render(e, caps, text, depth)
      else
        _ -> nil
      end
    end)
  end

  defp render(%{msgid: {one, many}} = e, caps, _text, depth) do
    case Integer.parse(caps["count"] || "") do
      {count, ""} ->
        {:ok,
         Gettext.dngettext(EnvexWeb.Gettext, "domain", one, many, count, bindings(e, caps, depth))}

      _ ->
        nil
    end
  end

  defp render(%{msgid: msgid} = e, caps, _text, depth),
    do: {:ok, Gettext.dgettext(EnvexWeb.Gettext, "domain", msgid, bindings(e, caps, depth))}

  defp bindings(e, caps, depth) do
    # Keys come from the fixed templates above, never from input.
    rtl? = Envex.Locales.dir(Gettext.get_locale(EnvexWeb.Gettext)) == :rtl

    for key <- e.keys, key != "count", into: %{} do
      raw = caps[key]
      {String.to_atom(key), isolate(translate(raw, depth + 1), raw, rtl?)}
    end
  end

  # In right-to-left text a value that stays as it is ("10/s", a host, a
  # path) keeps its own left-to-right order: wrapped in invisible Unicode
  # isolates (FSI … PDI), "10/s" never shows as "s/10".
  defp isolate(same, same, true), do: "\u2068" <> same <> "\u2069"
  defp isolate(value, _raw, _rtl?), do: value

  # A routing change summary (`Envex.SnapshotDiff.summary/1`): "+2 routes, −1 service".
  @change_summary ~r/\A[+−~]\d+ [a-z]+(, [+−~]\d+ [a-z]+)+\z/u

  # Lines, then "; ", then " · ", then a change summary, then "prefix: rest".
  defp split(text, depth) do
    cond do
      String.contains?(text, "\n") -> join(text, "\n", depth)
      String.contains?(text, "; ") -> join(text, "; ", depth)
      String.contains?(text, " · ") -> join(text, " · ", depth)
      Regex.match?(@change_summary, text) -> join(text, ", ", depth)
      true -> prefixed(text, depth)
    end
  end

  defp join(text, sep, depth),
    do: text |> String.split(sep) |> Enum.map_join(sep, &translate(&1, depth + 1))

  defp prefixed(text, depth) do
    case String.split(text, ": ", parts: 2) do
      [head, rest] when head != "" and rest != "" ->
        translate(head, depth + 1) <> ": " <> translate(rest, depth + 1)

      _ ->
        text
    end
  end

  # ── compiled templates (built once per code version) ──────────────────────

  defp compiled do
    key = {__MODULE__, __MODULE__.module_info(:md5)}

    case :persistent_term.get(key, nil) do
      nil ->
        list = entries() |> Enum.map(&compile/1) |> Enum.sort_by(& &1.weight, :desc)
        :persistent_term.put(key, list)
        list

      list ->
        list
    end
  end

  defp entries do
    Enum.flat_map(catalog(), fn
      {{one, many}, patterns} -> Enum.map(patterns, &%{msgid: {one, many}, pattern: &1})
      {one, many} -> [%{msgid: {one, many}, pattern: one}, %{msgid: {one, many}, pattern: many}]
      msgid -> [%{msgid: msgid, pattern: msgid}]
    end)
    |> Enum.uniq_by(& &1.pattern)
  end

  defp compile(%{pattern: pattern} = e) do
    parts = Regex.split(~r/%\{(\w+)\}/, pattern, include_captures: true)

    {source, keys} =
      Enum.reduce(parts, {"", []}, fn part, {src, keys} ->
        case Regex.run(~r/\A%\{(\w+)\}\z/, part) do
          [_, key] ->
            if key in keys,
              do: {src <> "\\k<#{key}>", keys},
              else: {src <> "(?<#{key}>.+?)", keys ++ [key]}

          nil ->
            {src <> Regex.escape(part), keys}
        end
      end)

    literals = Enum.reject(parts, &String.starts_with?(&1, "%{"))
    anchor = Enum.max_by(literals, &String.length/1, fn -> "" end)

    Map.merge(e, %{
      regex: Regex.compile!("\\A" <> source <> "\\z", "su"),
      keys: keys,
      anchor: anchor,
      weight: literals |> Enum.map(&String.length/1) |> Enum.sum()
    })
  end

  # ── the catalog: one entry per message shape the domain writes ────────────
  # A plain msgid, `dngettext_noop(...)` (English singular and plural both
  # match), or `{dngettext_noop(...), [English patterns]}` when the English
  # text has its own form, like "problem(s)".

  defp catalog do
    [
      # Health (status bar) and the bridge
      dgettext_noop("domain", "xds_server unreachable"),
      dgettext_noop("domain", "no Envoy connected"),
      dgettext_noop("domain", "Envoy rejected a config"),
      dgettext_noop("domain", "waiting for %{nodes} to sync"),
      dgettext_noop("domain", "Envoy is applying a config"),
      dngettext_noop("domain", "+%{count} route", "+%{count} routes"),
      dngettext_noop("domain", "−%{count} route", "−%{count} routes"),
      dngettext_noop("domain", "~%{count} route", "~%{count} routes"),
      dngettext_noop("domain", "+%{count} service", "+%{count} services"),
      dngettext_noop("domain", "−%{count} service", "−%{count} services"),
      dngettext_noop("domain", "~%{count} service", "~%{count} services"),
      dngettext_noop("domain", "+%{count} endpoint", "+%{count} endpoints"),
      dngettext_noop("domain", "−%{count} endpoint", "−%{count} endpoints"),
      dngettext_noop("domain", "~%{count} endpoint", "~%{count} endpoints"),
      {dngettext_noop("domain", "%{count} routing problem", "%{count} routing problems"),
       ["%{count} routing problem(s)"]},
      dgettext_noop("domain", "All Envoys in sync"),
      dgettext_noop("domain", "bridge not running"),

      # Certificate states
      dgettext_noop("domain", "valid"),
      dgettext_noop("domain", "renewal due"),
      dgettext_noop("domain", "from another CA; replacing"),
      dgettext_noop("domain", "issuing…"),
      dgettext_noop("domain", "renewing…"),
      dgettext_noop("domain", "queued"),
      dgettext_noop("domain", "failed, will retry"),
      dgettext_noop("domain", "no certificate (ACME off)"),
      dgettext_noop("domain", "not used by any route"),

      # Timeline
      dgettext_noop("domain", "Generation %{n} planned"),
      {dngettext_noop("domain", "%{count} diagnostic error", "%{count} diagnostic errors"),
       ["%{count} diagnostic error(s)"]},
      dgettext_noop("domain", "no routing change"),
      dgettext_noop("domain", "xds_server connected"),
      dgettext_noop("domain", "instance %{id}"),
      dgettext_noop("domain", "applied generation %{n}"),
      dgettext_noop("domain", "%{node} connected"),
      dgettext_noop("domain", "%{node} disconnected"),
      dgettext_noop("domain", "%{envoy_version} from %{address}"),
      dgettext_noop("domain", "Pushed %{type} to %{node}"),
      dgettext_noop("domain", "version %{version}"),
      {dngettext_noop("domain", "%{count} resource", "%{count} resources"),
       ["%{count} resource(s)"]},
      dgettext_noop("domain", "generation %{n}"),
      dgettext_noop("domain", "%{node} accepted %{type}"),
      dgettext_noop("domain", "%{node} REJECTED %{type}"),
      dgettext_noop("domain", "Wasm middleware %{name} quarantined"),
      dgettext_noop("domain", "Started %{name}"),
      dgettext_noop("domain", "Stopped %{name}"),
      dgettext_noop("domain", "Restarted %{name}"),
      dgettext_noop("domain", "from the console"),
      dgettext_noop("domain", "Could not start %{name}"),
      dgettext_noop("domain", "Could not stop %{name}"),
      dgettext_noop("domain", "Could not restart %{name}"),

      # Policy summary and details
      dgettext_noop("domain", "IP allow-list (%{n})"),
      dgettext_noop("domain", "CORS %{origins}"),
      dgettext_noop("domain", "rate limit %{rate}"),
      {dngettext_noop("domain", "basic auth (%{count} user)", "basic auth (%{count} users)"),
       ["basic auth (%{count} user)", "basic auth (%{count} users)"]},
      dgettext_noop("domain", "envex sign-in"),
      dgettext_noop("domain", "forward auth (%{authority})"),
      dgettext_noop("domain", "compression"),
      {dngettext_noop("domain", "%{count} retry", "%{count} retries"), ["%{count} retries"]},
      dgettext_noop("domain", "timeout %{ms} ms"),
      dgettext_noop("domain", "request headers (%{n})"),
      dgettext_noop("domain", "response headers (%{n})"),
      dgettext_noop("domain", "query (%{n})"),
      dgettext_noop("domain", "IP allow-list"),
      dgettext_noop("domain", "Rate limit"),
      dgettext_noop("domain", "Basic auth"),
      dgettext_noop("domain", "Request headers"),
      dgettext_noop("domain", "Response headers"),
      dgettext_noop("domain", "Query parameters"),
      dgettext_noop("domain", "Sign-in"),
      dgettext_noop("domain", "envex console account"),
      dgettext_noop("domain", "Forward auth"),
      dgettext_noop("domain", "Compression"),
      dgettext_noop("domain", "on"),
      dgettext_noop("domain", "off"),
      dgettext_noop("domain", "Retries"),
      dgettext_noop("domain", "Timeout"),
      dgettext_noop("domain", "%{ms} ms"),
      dgettext_noop("domain", "set %{header}: %{value}"),
      dgettext_noop("domain", "remove %{name}"),
      dgettext_noop("domain", "origins %{list}"),
      dgettext_noop("domain", "methods %{list}"),
      dgettext_noop("domain", "headers %{list}"),
      dgettext_noop("domain", "expose %{list}"),
      dgettext_noop("domain", "with credentials"),
      dgettext_noop("domain", "max age %{n} s"),
      dgettext_noop("domain", "users %{list}"),
      dgettext_noop("domain", "realm %{realm}"),
      dgettext_noop("domain", "copies %{list}"),
      dgettext_noop("domain", "%{rate}, burst %{burst}"),

      # Labels
      dgettext_noop("domain", "unknown label %{key} ignored (typo?)"),
      dgettext_noop(
        "domain",
        "%{prefix}enable=true but no %{prefix}host, %{prefix}routes.<name>.host or %{prefix}tcp.<name>.port"
      ),
      dgettext_noop("domain", "policy name %{name}"),
      dgettext_noop("domain", "policy %{name}"),
      dgettext_noop("domain", "middleware %{name}"),
      {dngettext_noop("domain", "%{first} (and %{count} more)", "%{first} (and %{count} more)"),
       ["%{first} (and %{count} more)"]},
      dgettext_noop("domain", "several path labels set; using path.exact > path.regex > path"),
      dgettext_noop("domain", "strip_prefix only applies to prefix paths"),
      dgettext_noop("domain", "name at least one server"),
      dgettext_noop("domain", "%{name} is not a server name (lowercase letters, digits and -)"),
      dgettext_noop("domain", "name at least one policy"),
      dgettext_noop("domain", "%{name} is not a policy name"),
      dgettext_noop("domain", "%{label} is required"),
      dgettext_noop("domain", "redirect.code needs redirect=<url>"),
      dgettext_noop(
        "domain",
        "a redirect route doesn't forward: remove backend.* and strip_prefix"
      ),
      dgettext_noop(
        "domain",
        "backend.path needs a prefix or exact path (a regex path has no part to replace)"
      ),
      dgettext_noop(
        "domain",
        "backend.path replaces the path already; strip_prefix=true is backend.path=/"
      ),
      dgettext_noop(
        "domain",
        "backend.tls.servername and backend.tls.insecure need backend.tls=true"
      ),
      dgettext_noop(
        "domain",
        "protocol=h2c is cleartext HTTP/2; with backend.tls use protocol=http or grpc"
      ),
      dgettext_noop(
        "domain",
        "backend.tls needs backend.tls.servername (the name in the backend's certificate) or backend.tls.insecure=true (no check, e.g. a self-signed certificate)"
      ),
      dgettext_noop(
        "domain",
        "a URL like https://example.com or https://example.com/new (no query)"
      ),
      dgettext_noop("domain", "an absolute path like /route123 (no query, no //)"),
      dgettext_noop("domain", "not a host name"),
      dgettext_noop("domain", "no hosts"),
      dgettext_noop("domain", "%{host} is not a valid host"),
      dgettext_noop("domain", "must be a port number 1-65535"),
      dgettext_noop("domain", "must not be empty"),
      dgettext_noop("domain", "must be true or false"),
      dgettext_noop("domain", "use letters, digits, '.', '_' or '-' (max 63)"),
      dgettext_noop("domain", "must be http, h2c or grpc"),
      dgettext_noop("domain", "must be an integer"),
      dgettext_noop("domain", "must be an integer 1-128"),
      dgettext_noop("domain", "use e.g. 500ms, 15s, 2m"),
      dgettext_noop("domain", "must be between 1ms and 24h"),
      dgettext_noop("domain", "tcp route names are lowercase letters, digits and -"),
      dgettext_noop("domain", "%{key} must be a port (1-65535)"),
      dgettext_noop("domain", "%{key} must be true or false"),
      dgettext_noop(
        "domain",
        "backend.tls needs backend.tls.servername or backend.tls.insecure=true"
      ),

      # Policy options
      dgettext_noop("domain", "cors.* needs cors.origins (e.g. https://app.example.com or *)"),
      dgettext_noop(
        "domain",
        "cors.credentials=true can't be combined with cors.origins=* (browsers refuse it)"
      ),
      dgettext_noop("domain", "ratelimit.burst needs ratelimit (e.g. ratelimit=100/s)"),
      dgettext_noop("domain", "basicauth.realm needs at least one basicauth.users.<user>"),
      dgettext_noop(
        "domain",
        "forwardauth.* needs forwardauth.url (e.g. http://authelia:9091/api/authz/forward-auth)"
      ),
      dgettext_noop("domain", "must be at least the rate (%{rate})"),
      dgettext_noop("domain", "list the query parameters to remove"),
      dgettext_noop("domain", "%{name} is not a query parameter name"),
      dgettext_noop(
        "domain",
        "use up to 100 printable ASCII characters, without quotes or backslashes"
      ),
      dgettext_noop("domain", "unknown option"),
      dgettext_noop(
        "domain",
        "the only sign-in is envex (edge.signin=envex); see forwardauth.* for others"
      ),
      dgettext_noop("domain", "list at least one group"),
      dgettext_noop("domain", "list at least one user"),
      dgettext_noop("domain", "at most %{n} names"),
      dgettext_noop(
        "domain",
        "names are at most 128 characters, without control characters"
      ),
      dgettext_noop("domain", "signin.groups and signin.users need signin=envex"),
      dgettext_noop("domain", "unknown option %{key}"),
      dgettext_noop("domain", "use a URL like http://authelia:9091/api/authz/forward-auth"),
      dgettext_noop(
        "domain",
        "use an http(s) URL without user:password, e.g. http://authelia:9091/api/authz/forward-auth"
      ),
      dgettext_noop("domain", "user names are 1-64 letters, digits, . _ @ -"),
      dgettext_noop(
        "domain",
        "this hash type is too weak; use bcrypt (htpasswd -nB) or argon2id (just basicauth-hash)"
      ),
      dgettext_noop(
        "domain",
        "must be a bcrypt or argon2id hash, never the password (make one with: just basicauth-hash <user>)"
      ),
      dgettext_noop("domain", "give at least one address or network, e.g. 203.0.113.0/24"),
      dgettext_noop("domain", "%{item} is not an IP address or CIDR network"),
      dgettext_noop("domain", "use requests per time, e.g. 100/s, 600/min or 10000/h"),
      dgettext_noop("domain", "give at least one origin"),
      dgettext_noop(
        "domain",
        "%{origin} is not an origin like https://app.example.com (or use *)"
      ),
      dgettext_noop("domain", "give at least one method"),
      dgettext_noop("domain", "%{method} is not one of %{methods}"),
      dgettext_noop("domain", "%{name} is not a header name"),
      dgettext_noop("domain", "%{name} is managed by Envoy and can't be changed here"),
      dgettext_noop("domain", "give at least one header name"),
      dgettext_noop("domain", "values must be one line, at most 1000 characters"),
      dgettext_noop("domain", "query parameter names are letters, digits and . _ ~ -"),
      dgettext_noop("domain", "must be a whole number %{min}-%{max}"),

      # Compiler
      dgettext_noop(
        "domain",
        "%{host}: wildcard certificates need DNS validation, which envex doesn't do; this host is served over HTTP only"
      ),
      dgettext_noop(
        "domain",
        "%{host}: no certificate yet; HTTPS (and the redirect to it) starts once it is issued"
      ),
      dgettext_noop(
        "domain",
        "%{host}: no certificate, and ACME is off (set ENVEX_ACME_DIRECTORY); served over HTTP only"
      ),
      dgettext_noop(
        "domain",
        "policy %{name} is defined differently by %{by}; make the definitions identical or rename one"
      ),
      dgettext_noop(
        "domain",
        "policy %{name} is not defined by any container (edge.policy.%{name}.*)"
      ),
      dgettext_noop("domain", "policy %{name} has invalid options"),
      dgettext_noop("domain", "policy %{name} has conflicting definitions"),
      dgettext_noop(
        "domain",
        "signin=envex and forwardauth.* both apply; a route asks one auth service"
      ),
      dgettext_noop("domain", "not defined by any container"),
      dgettext_noop(
        "domain",
        "not attached to network %{network}, so Envoy cannot reach it (attached: %{attached}); join %{network} or set edge.network"
      ),
      dgettext_noop("domain", "the image exposes no port"),
      dgettext_noop("domain", "the image exposes several (%{ports})"),
      dgettext_noop("domain", "set edge.port: %{why}"),
      dgettext_noop(
        "domain",
        "labels differ from the oldest replica %{name}; using its route settings"
      ),
      dgettext_noop("domain", "%{problems}; route held back so it is never served without it"),
      dgettext_noop("domain", "middleware %{name} is defined differently by %{by}"),
      dgettext_noop("domain", "middleware %{name} can't be used (%{why})"),
      dgettext_noop("domain", "middleware %{name} is not defined"),
      dgettext_noop(
        "domain",
        "middleware %{name}: Envoy couldn't load this plugin with this config (see Timeline); change it to retry"
      ),
      dgettext_noop("domain", "at most %{n} Wasm middlewares per route"),
      dgettext_noop("domain", "middleware %{name}: module %{module} is not in deploy/wasm"),
      dgettext_noop("domain", "the Wasm modules aren't all on any one server"),
      dgettext_noop("domain", "health is %{health}; withheld from traffic"),
      dgettext_noop(
        "domain",
        "%{host} %{kind} %{value} is also claimed by %{winner}, which wins (priority/age)"
      ),
      dgettext_noop("domain", "every host lost a conflict; route not served"),
      dgettext_noop(
        "domain",
        "port %{port} is already in use (envex itself or another TCP route); route held back"
      ),
      dgettext_noop(
        "domain",
        "port %{port} is published (ENVEX_TCP_PORTS): set tcp.%{name}.ipallow; route held back"
      ),
      dgettext_noop("domain", "not attached to network %{network}, so Envoy cannot reach it"),
      dgettext_noop("domain", "set tcp.%{name}.target_port (the container's port)"),
      dgettext_noop("domain", "no running container %{name}"),

      # Middlewares
      dgettext_noop("domain", "names are lowercase letters, digits and -"),
      dgettext_noop("domain", "unknown key(s) %{keys} (use lua, or wasm with config; fail_open)"),
      dgettext_noop("domain", "either lua or wasm, not both"),
      dgettext_noop("domain", "lua (a script) or wasm (a module in deploy/wasm) is required"),
      dgettext_noop("domain", "the script is too large (64 KB at most)"),
      dgettext_noop("domain", "wasm is a file name in deploy/wasm, like add_header.wasm"),
      dgettext_noop("domain", "config must be JSON, like {\"header\": \"x-a\"}"),
      dgettext_noop("domain", "Lua syntax error on line %{line}: %{message}"),
      dgettext_noop("domain", "Lua syntax error: %{errors}"),
      dgettext_noop("domain", "Lua syntax error"),

      # Route files
      dgettext_noop(
        "domain",
        "backend host %{host} does not resolve (%{why}); its routes have no backend from it"
      ),
      dgettext_noop(
        "domain",
        "backend host %{host} does not resolve (%{why}); keeping its last addresses %{addresses}"
      ),
      dgettext_noop("domain", "no route directory configured"),
      dgettext_noop("domain", "cannot read the route directory: %{reason}"),
      dgettext_noop("domain", "cannot read: %{reason}"),
      dgettext_noop(
        "domain",
        "unknown top-level key %{key} (use routes:, policies:, tcp: and middlewares:)"
      ),
      dgettext_noop("domain", "expected a map with routes: and policies:"),
      dgettext_noop("domain", "not valid YAML: %{error}"),
      dgettext_noop("domain", "name must be lowercase letters, digits and -"),
      dgettext_noop("domain", "expected a map of options"),
      dgettext_noop("domain", "expected a map"),
      dgettext_noop("domain", "container: a container name, or a list of them"),
      dgettext_noop("domain", "backends: all http:// or all https://, not both"),
      dgettext_noop("domain", "port: required (the port Envoy listens on)"),
      dgettext_noop("domain", "%{key}: not a tcp option (use %{allowed})"),
      dgettext_noop(
        "domain",
        "%{key}: not a middleware option (use lua, or wasm with config; fail_open)"
      ),
      dgettext_noop(
        "domain",
        "%{key}: not used in files (backends: or container: say where requests go)"
      ),
      dgettext_noop("domain", "%{key}: expected text, a number, true/false or a list of them"),
      dgettext_noop(
        "domain",
        "backends: required (a list of [http://]host:port), or container: a container name"
      ),
      dgettext_noop("domain", "backends: expected a list of [http://]host:port"),
      dgettext_noop(
        "domain",
        "backend %{value}: expected [http://]host:port or https://host[:port]"
      ),
      dgettext_noop("domain", "backend %{value}: expected [http://]host:port"),
      dgettext_noop(
        "domain",
        "backend %{backend} (%{ip}) is on envex's own network or loopback; not allowed"
      ),
      dgettext_noop("domain", "route %{name} is already defined in %{file}"),

      # Connector document
      dgettext_noop("domain", "not a Connector document"),
      dgettext_noop("domain", "this route ends here: connect it to a service or a container"),
      dgettext_noop(
        "domain",
        "several connections out: only containers may fan out (load balancing)"
      ),
      dgettext_noop("domain", "connect this service to at least one container"),
      dgettext_noop("domain", "connect this port to a container or an external server"),
      dgettext_noop("domain", "config must be JSON"),
      dgettext_noop("domain", "enter a domain"),
      dgettext_noop("domain", "enter a path"),
      dgettext_noop("domain", "choose a container"),
      dgettext_noop("domain", "enter where to redirect (a URL)"),
      dgettext_noop("domain", "enter the port Envoy listens on"),
      dgettext_noop("domain", "choose a Wasm module"),
      dgettext_noop("domain", "write the middleware's Lua (on_request / on_response)"),
      dgettext_noop("domain", "choose basic, forward or signin"),
      dgettext_noop("domain", "unknown block %{type}"),
      dgettext_noop("domain", "a connection to a block that no longer exists"),
      dgettext_noop("domain", "%{from} can't connect to %{to}"),
      dgettext_noop("domain", "no version %{version}"),
      dgettext_noop("domain", "the document is too large"),

      # Route tester, servers, tokens, Docker, domains
      dgettext_noop("domain", "no virtual host for %{host}; Envoy answers with the envex 404"),
      dgettext_noop("domain", "virtual host %{domain} has no route for %{path}"),
      dgettext_noop("domain", "server names are lowercase letters, digits and - (not \"main\")"),
      dgettext_noop("domain", "Give the token a name (up to 60 characters)."),
      dgettext_noop("domain", "Too many tokens (%{n}). Revoke unused ones first."),
      dgettext_noop("domain", "Docker changes are not enabled (ENVEX_DOCKER_WRITE_HOST)"),
      dgettext_noop("domain", "%{host} has no DNS record yet; point an A record at %{addresses}"),
      dgettext_noop("domain", "%{host} points at %{addresses}, not this server (%{public})"),
      dgettext_noop("domain", "certificate service unavailable"),
      dgettext_noop("domain", "another server answered (a different proxy or CDN in front?)"),
      dgettext_noop("domain", "HTTP %{status} instead of the check answer")
    ]
  end
end
