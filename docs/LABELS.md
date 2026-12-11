# Envex Docker label spec (v1, draft)

The prefix is `edge.` and can be configured (`ENVEX_LABEL_PREFIX`). Labels are
immutable once a container is created, so changing labels means recreating
the container. `docker compose up` does this for you.

## Simple form: one route per container

```yaml
labels:
  edge.enable: "true"              # required opt-in
  edge.host: "app.localhost"       # required; comma-separated for several hosts
  edge.port: "4000"                # container port; optional if exactly one port is EXPOSEd
  edge.path: "/api"                # path prefix, default "/"
```

| Label | Default | Meaning |
|---|---|---|
| `edge.enable` | `false` | Opt-in. Nothing happens without it. |
| `edge.host` | — | Host(s) for the Envoy VirtualHost. Wildcards `*.example.com` are allowed; `*` alone catches every host no other route names. |
| `edge.port` | single exposed port | Upstream port inside the container |
| `edge.path` | `/` | Prefix match. `edge.path.exact` and `edge.path.regex` exist as alternatives. |
| `edge.match.method` | any | Only requests with this method (`GET`, `POST`, ...) |
| `edge.match.header.<name>` | — | Only requests with this header value, e.g. `edge.match.header.x-env=canary`. `edge.match.header.<name>.regex` matches the whole value against an RE2 |
| `edge.match.query.<name>` | — | Only requests with this query parameter value; `.regex` as for headers. In the Connector all three are on the Path block |
| `edge.strip_prefix` | `false` | Rewrite `/api/x` → `/x` before forwarding |
| `edge.service` | compose `project-service`, else container name | Groups replicas into one Envoy cluster |
| `edge.network` | the network shared with Envoy | Which container IP to use when the container is on several networks |
| `edge.protocol` | `http` | Upstream protocol: `http`, `h2c`, `grpc` |
| `edge.tls` | `false` | Get a certificate for each host (ACME HTTP-01) and serve it on :443, chosen by SNI (SDS). See "HTTPS" below. |
| `edge.tls.redirect` | `true` if `edge.tls` | Redirect HTTP → HTTPS, once every host of the route has a certificate |
| `edge.timeout` | `15s` | Route timeout |
| `edge.priority` | `0` | Tie-breaker when two routes overlap. Higher wins. |
| `edge.weight` | `1` | This replica's weight in the cluster |
| `edge.healthcheck.path` | — | Turns on Envoy active HTTP health checks |
| `edge.backend.tls` | `false` | Talk HTTPS to the backend (e.g. Portainer on 9443). Needs one of the two below. |
| `edge.backend.tls.servername` | — | Name sent as SNI and checked in the backend's certificate, which must chain to a public CA |
| `edge.backend.tls.insecure` | `false` | Accept any certificate (self-signed backends). The console marks such routes. |
| `edge.backend.host` | the client's | `Host` header sent to the backend; external services usually need their own name |
| `edge.redirect` | — | Answer with a redirect instead of forwarding: `https://example.com` keeps the visitor's path and query; `https://example.com/new` replaces the path. Needs no backend (any container, or a route file / Connector block without one). Not with `backend.*` or `strip_prefix` |
| `edge.redirect.scheme`, `.host`, `.port`, `.path`, `.prefix` | — | A redirect that changes only these parts and keeps the rest of the request's URL (instead of `edge.redirect`, not with it). `.path` replaces the whole path; `.prefix` only the matched prefix (`edge.path=/old`, `.prefix=/new`: `/old/a` → `/new/a`). Example: `edge.redirect.scheme=https` |
| `edge.redirect.code` | `308` | `301`, `302`, `303`, `307` or `308`. 308 and 307 keep the request method (a POST stays a POST) |
| `edge.backend.path` | — | Path sent to the backend instead of the matched one: with `edge.path=/anower`, `/route123` sends `/anower/x` as `/route123/x`. For an exact path, the whole path. `strip_prefix=true` is `backend.path=/`; not with regex paths |
| `edge.mirror` | — | Send a copy of each request to these services (comma-separated), e.g. a new version tested with real traffic. Visitors only get this route's answers; the copies' answers are ignored. `name:10` copies 10 % of requests to that one. See "Request mirroring" below |
| `edge.mirror.percent` | `100` | Share of requests copied, for the names in `edge.mirror` without their own |

### Request mirroring

A container that should only receive copies names its service and no host:

```yaml
services:
  app:
    labels:
      edge.enable: "true"
      edge.host: app.example.com
      edge.mirror: app-next          # every request is also sent to app-next
  app-next:
    labels:
      edge.enable: "true"
      edge.service: app-next         # no edge.host: copies only
```

* The copies' `Host` header gets `-shadow` added (`app.example.com-shadow`),
  so the copy can tell it's one; Envoy doesn't wait for their answers.
* A service without a host that nothing mirrors to is an error, as a
  missing host always was. A mirror naming an unknown service is a
  warning: the route is served, without copies.
* Copies go only to backends on the same server. A mirror to a service on
  another server (through the tunnel) is left out, so a copy can never
  reach the route's own service there.
* Mirroring changes nothing for visitors, but the copy gets real requests,
  sign-ins and personal data included. Only mirror to an app you would
  trust with the live traffic, and keep it from writing to the production
  database.

## Named form: several routes per container

```yaml
labels:
  edge.enable: "true"
  edge.routes.web.host: "app.localhost"
  edge.routes.web.port: "4000"
  edge.routes.admin.host: "admin.localhost"
  edge.routes.admin.port: "4001"
  edge.routes.admin.path: "/"
```

The simple form is shorthand for `edge.routes.default.*`. Every simple-form
key works under `edge.routes.<name>.`.

## HTTPS

`edge.tls=true` asks for one certificate per host, issued by the ACME CA set
in `ENVEX_ACME_DIRECTORY` (e.g. Let's Encrypt). What happens, in order:

1. The host is served over plain HTTP, as before. The route shows a
   `certificate_pending` warning.
2. envex orders a certificate. Envoy answers the CA's HTTP-01 challenge on
   port 80 (`/.well-known/acme-challenge/…`) for that host, ahead of every
   other route. envex first fetches the answer through Envoy itself, so a
   routing problem is reported instead of wasting one of Let's Encrypt's
   five failed validations per host per hour.
3. Once issued: the host is served on :443, and HTTP redirects to HTTPS
   (unless `edge.tls.redirect=false`). Apps receive `X-Forwarded-Proto: https`.
4. Renewal starts when a third of the lifetime is left (30 days for
   Let's Encrypt). Only the SDS secret changes, so no connection is dropped.
   Changing `ENVEX_ACME_DIRECTORY` (staging → production) replaces existing
   certificates the same way.

Failures retry after 5 min, 15 min, 45 min, 2¼ h, then every 6 h. The
Certificates page shows the CA's reason. Limits:

* Wildcard hosts (`*.example.com`) need DNS validation, which envex doesn't
  do; they are served over HTTP only, with a `tls_wildcard` warning.
* The host's DNS must point at this Envoy, and port 80 must be reachable from
  the internet, for HTTP-01 to work.
* Keys never leave the shared certificates volume: the IR and Envoy's config
  hold file paths only.

**Before asking the CA**, envex checks that the host's DNS points at this
server: `ENVEX_PUBLIC_IPS` (comma-separated), or else whatever the console's
host name resolves to. A host that points elsewhere, or has no record yet,
is retried with backoff instead of failing at the CA (failed validations
count against its rate limits). The Certificates page and the Connector show
why.

## Policies: route options

Options such as an IP allow-list, CORS or a rate limit can be set two ways:

- **Named**: defined once with `edge.policy.<name>.<option>` on any container
  (often a small one that only carries policies, or the app itself), then
  attached by name with `edge.policies=<name>,<name>`.
- **Inline**: the same `<option>` keys on a route's own labels
  (`edge.<option>`, or `edge.routes.<route>.<option>`). They apply to that
  route only.

```yaml
labels:
  edge.policy.office.ipallow: "203.0.113.0/24, 2001:db8::/32"
  edge.policy.api-limit.ratelimit: "100/s"
  edge.policies: "office,api-limit"
  edge.cors.origins: "https://app.example.com"    # this route only
```

| Option | Example | Meaning |
|---|---|---|
| `ipallow` | `203.0.113.0/24, 198.51.100.7` | Only these clients (address or CIDR, IPv4/IPv6); others get **403** |
| `cors.origins` | `https://app.example.com` or `*` | Origins allowed to call the route from a browser; required for any `cors.*` |
| `cors.methods` | `GET, POST, DELETE` | Allowed methods (default: browsers allow GET, HEAD, POST) |
| `cors.headers` | `authorization, content-type` | Allowed request headers |
| `cors.expose` | `x-request-id` | Response headers the page may read |
| `cors.credentials` | `true` | Allow cookies/credentials (not with origin `*`) |
| `cors.maxage` | `600` | Seconds a browser may cache the preflight |
| `ratelimit` | `100/s`, `600/min`, `10000/h` | Requests per period; above it **429** with `retry-after`. Every request counts, scripts and images too: a page that loads 40 files at once needs a burst of at least that |
| `ratelimit.burst` | `200` | Bucket size (≥ the rate; default the rate) |
| `basicauth.users.<user>` | `edge.basicauth.users.alice: "$$argon2id$$v=19$$…"` | HTTP basic auth: one label per user, value a bcrypt or argon2id hash (see below) |
| `basicauth.realm` | `Staff area` | Realm name browsers show (default `envex`) |
| `signin` | `envex` | Visitors must be signed in to the envex console (see below) |
| `signin.groups` | `ops,devs` | With `signin=envex`: only users in one of these groups (single sign-on groups, as the identity provider names them) |
| `signin.users` | `alice,bob` | With `signin=envex`: only these user names (either list is enough) |
| `forwardauth.url` | `http://authelia:9091/api/authz/forward-auth` | Ask this auth service about every request (see below) |
| `forwardauth.response_headers` | `Remote-User, Remote-Groups` | Headers copied from its answer into the request to the app |
| `forwardauth.timeout` | `5s` (default) | How long to wait for the auth service |
| `compress` | `true` | gzip responses when the client accepts it |
| `retries` | `3` | Retries (0–10) for failures that are safe to retry (see rule 5 below) |
| `timeout` | `30s` | Route timeout, if the route sets none (`edge.timeout`) |
| `headers.request.set.<name>` | `edge.headers.request.set.x-env: prod` | Set (overwrite) a header sent to the app |
| `headers.request.remove` | `x-debug, cookie` | Remove headers sent to the app |
| `headers.response.set.<name>` | `edge.headers.response.set.x-frame-options: DENY` | Set a header on the response |
| `headers.request.add.<name>`, `headers.response.add.<name>` | `edge.headers.response.add.vary: accept` | Add a value, keeping any the header already has |
| `headers.response.remove` | `x-powered-by` | Remove response headers |

Header names are case-insensitive; `host`, `content-length`, `transfer-encoding`,
`connection`, `upgrade`, `te`, `trailer` and `keep-alive` can't be changed.
Envoy sets its own `server: envex` header after the policy runs.

**Basic auth.** Make a hash with `just basicauth-hash alice`, which asks for
the password without showing it and prints the label ready to paste. In a
compose file every `$` of the hash is written `$$`; with `docker run -l` keep
it in single quotes. Only bcrypt (`htpasswd -nB`) and argon2id hashes are
accepted. Plain passwords and the weak `{SHA}`/MD5 htpasswd forms are refused,
because labels are readable by anyone who can run `docker inspect`. Then:

- without valid credentials the answer is **401** with a `www-authenticate`
  challenge;
- the app receives the user name in `x-forwarded-user` (anything the client
  sent in that header is replaced) and never sees the `Authorization` header;
- users from several policies add up; the console lists user names, never hashes.

xds_server checks the passwords (Envoy asks it through ext_authz): Envoy's own
basic-auth filter only takes unsalted SHA-1. A successful check is remembered
for 5 minutes, so only the first request of a client pays for the slow hash.
At most 4 checks run at once; more get **503** rather than queueing, so give
such routes a `ratelimit` too. While xds_server restarts (about a second) the
route answers 503: it is never served unchecked.

**Forward auth** (Traefik ForwardAuth semantics). For each request Envoy
sends a `GET` to `forwardauth.url` with the client's headers (cookies
included) plus `X-Forwarded-Method`, `-Proto`, `-Host`, `-Uri`, `-For`,
`X-Original-URL` and `X-Original-Method`.

- Any **2xx** answer lets the request through. The headers named in
  `forwardauth.response_headers` are copied from the answer into the request;
  if the answer lacks one, the client's own is removed, so it can't be faked.
  `Set-Cookie` from the answer (a refreshed session) is added to the response.
- **Anything else** goes back to the client exactly as the auth service sent
  it: status, `Location`, every `Set-Cookie`, body. That is how the login redirect works.
- If the auth service can't be reached or doesn't answer in time: **503**.
  The request is never let through unchecked.

Envoy itself calls the auth service, so it must be reachable from Envoy: a
container on `envex_edge` by name, or an `https://` URL (verified against
public CAs). Common settings:

| Auth service | `forwardauth.url` | `forwardauth.response_headers` |
|---|---|---|
| Authelia (4.38+) | `http://authelia:9091/api/authz/forward-auth` | `Remote-User, Remote-Groups, Remote-Email, Remote-Name` |
| Authentik (embedded outpost) | `http://authentik-server:9000/outpost.goauthentik.io/auth/traefik` | `X-authentik-username, X-authentik-groups, X-authentik-email` |
| oauth2-proxy | `http://oauth2-proxy:4180/oauth2/auth` (401 when signed out) | `X-Auth-Request-User, X-Auth-Request-Email` (with `--set-xauthrequest`) |

The login portal itself is an ordinary envex route (e.g. `auth.example.com`
on the Authelia container). Authentik also needs `/outpost.goauthentik.io` on
each protected host routed to it: give the Authentik container a named route
with that path, which wins over the app's `/` (longer prefix).

**envex sign-in** (`signin=envex`): the simplest way to keep an app to
yourself, with no auth service to run. A visitor who isn't signed in to the
envex console goes to its login page and comes back afterwards (`POST` and
other methods get `401`). Any console account works: the `.env` admin, local
users and single sign-on users (whatever their console role). The app
receives `Remote-User` (the user name) and, for single sign-on users,
`Remote-Groups` (their groups, comma-separated). Envoy removes both from
the visitor's request first, so they can't be faked.

- `signin.groups` and `signin.users` keep an app to some people: a signed-in
  visitor in none of the groups and not named gets `403`. Only single
  sign-on users have groups; local users and the `.env` admin match by name.

- Signing in to the console sets a cookie for the whole `ENVEX_DOMAIN`, so the
  app's host must be that domain or below it (otherwise `403`). Sign-out, or a
  change to the user (password, role, disabled), ends it everywhere. It lasts
  as long as the console session: 7 days, 12 hours for single sign-on.
- Envoy removes that cookie from **every** request, so no app ever sees it,
  whether or not it uses sign-in.
- It needs someone who can sign in (the admin password, a user or single
  sign-on); with nobody the route answers `503`. The console must be reachable for visitors:
  `ENVEX_CONSOLE_PUBLIC=true`, or set `ENVEX_SIGNIN_CONSOLE_URL`.
- Apps should be on HTTPS (`tls=true`). When the console is on HTTPS the cookie
  is only sent over HTTPS.
- `signin` and `forwardauth.*` can't both apply to a route.

`deploy/sso-demo` runs both side by side: `sso.<domain>` behind Authelia and
`signin.<domain>` behind envex sign-in (`just sso-demo`), plus
`signin.<domain>/staff`, envex sign-in limited to the `demo` group.

**Request transforms.** Header values (`headers.request.set.*`,
`headers.response.set.*`, `headers.*.add.*`) and query parameters (`query.set.<name>`,
`query.remove=a,b`) may use request variables; everything else is literal
text (a `%` is just a `%`):

| Variable | Value |
|---|---|
| `{client_ip}` | the visitor's address |
| `{host}` | the Host the visitor asked for |
| `{path}` | the path, with the query string |
| `{method}` | `GET`, `POST`, ... |
| `{header:x-name}` | a request header |
| `{query:name}` | a query parameter |

```yaml
edge.headers.request.set.x-client: "{client_ip}"
edge.query.set.db: "{header:x-tenant}"     # PHP reads ?db=… and picks the database
edge.query.remove: "debug"
```

An unknown `{variable}` is an error on the route. Transforms apply after
sign-in and auth, so only allowed requests are changed.

**How they combine.** Named policies apply in the order listed, then the
route's inline options. For one option a later value wins; header rules add
up. A request meets them in this order: CORS (preflights are answered here),
IP allow-list, rate limit, basic auth, forward auth or envex sign-in,
headers, the app,
compression.

**Fail-closed.** A route that names a policy that is not defined, has invalid
options, or is defined differently by two containers is **held back** (not
served at all) with an error, so it is never served without protection it asked
for. Replicas defining the same policy identically is fine. Invalid inline
options make the route invalid in the same way.

**Rate limits are local.** Each Envoy counts on its own, per route, and counts
GET/HEAD/OPTIONS apart from other methods (Envoy serves them through separate
routes, see rule 5). With one Envoy and mostly-GET traffic this is the limit you
set; the worst case is twice it.

The console shows every named policy, where it is defined and which routes use
it (**Policies**), policy pills on **Routes**, and what a request would pass
through in the **Route tester**. Policies are edited only through labels.

## Route files: backends outside Docker

For services that aren't containers on `envex_edge` (a NAS, a VM, a service
on the Docker host itself), put YAML files in `deploy/routes/` on the server
(`*.yaml` or `*.yml`; mounted read-only into the control plane as
`ENVEX_FILE_DIR`). envex reads them within 2 seconds, with no restart needed.

A route without `host` is a service that only receives copies: another
route's `mirror: [its name]` sends them (see "Request mirroring").

```yaml
routes:
  nas:                          # route name = service name
    host: nas.example.com
    tls: true
    backends:                   # [http://]host:port or https://host[:port]
      - 192.168.1.10:5000
      - nas-2.lan:5000
    policies: [office]
    basicauth:
      users:
        me: "$argon2id$..."
  grafana:
    host: grafana.example.com
    tls: true
    backends: host.docker.internal:3000   # a service on the Docker host
    signin: envex
  status:
    host: status.example.com
    backends: https://status.vendor.io    # verified against status.vendor.io
    backend.host: status.vendor.io        # the Host header it expects

policies:
  office:
    ipallow: 203.0.113.0/24
```

- **Switched off**: `enable: false` on a route (or a `tcp:` entry) leaves it
  out without deleting it. Any route can also be disabled from the Routes
  page; envex keeps that, whatever the labels or the file say.
- **Containers by name**: `container: shop-web` (or a list) routes to that
  running container, or to every replica of a compose service
  (`project-service`), followed live as it restarts or scales, like a label
  would. `port:` picks the container's port when it exposes several. The
  container must be on `envex_edge` (the Connector's Connect button does it).
- **Keys are the label names without `edge.`**: everything above (paths,
  TLS, policies, auth) works the same. Nested maps join with dots
  (`basicauth: {users: {me: …}}` is `basicauth.users.me`), lists with commas.
  `network` and `enable` are not used; `backends` or `container` say where
  requests go (`port` only with `container`).
- **Backends**: several backends are load-balanced like replicas. Host names
  are resolved by the control plane and again every 30 s. If a lookup fails,
  the last known addresses stay, with a warning. `host.docker.internal` is the
  Docker host; the service must listen on an address the containers can reach,
  and a host firewall may need to allow it.
- **Problems** (YAML errors, missing backends, unknown keys, a route name used
  twice) show up in the console next to the file name. The rest of the file
  still works, and so does every other file. Policies defined in a file can be
  used by containers and the other way round; route names share one namespace
  with Docker services.
- **`https://` backends** turn on `backend.tls`. The certificate is checked
  against the backend's host name; set `backend.tls.servername` for an IP
  backend, or `backend.tls.insecure: true` for a self-signed certificate. All
  backends of a route use the same scheme.
- `deploy/routes/example.yaml.sample` is a starting point. `*.yaml` files in
  that directory are gitignored, and `just deploy` leaves them alone.

## Lua middleware

Small scripts that run on a route's requests and responses, in order:

```yaml
middlewares:                         # route files (or a Middleware block in the Connector)
  tenant:
    lua: |
      function on_request(handle)
        local t = handle:headers():get("x-tenant") or "default"
        handle:headers():replace("x-db", "db_" .. t)
      end
routes:
  shop:
    host: shop.example.com
    container: shop-web
    middlewares: [tenant]
```

On a container: `edge.middlewares: "tenant"` (by name; definitions may also
be labels, `edge.middleware.<name>.lua`).

- Define `on_request(handle)` and/or `on_response(handle)` with Envoy's Lua
  API (`handle:headers()`, `handle:respond(...)`, `handle:httpCall(...)`,
  `handle:logInfo(...)`). After `handle:respond(...)`, `return true` to stop
  the chain.
- An error answers **503** (fail-closed), unless the middleware has
  `fail_open: true`.
- The syntax is checked before anything reaches Envoy: a broken script, an
  unknown name or two different definitions of one name hold back only the
  routes that use it, and the console says why.
- Middleware runs after sign-in, auth and transforms, so it sees the request
  as the app will.

### Wasm middleware

Compiled proxy-wasm plugins (Rust, Go, C++...) work the same way: put the
`.wasm` file in `deploy/wasm/` and define the middleware with `wasm:` and its
`config:` (JSON) instead of `lua:`:

```yaml
middlewares:
  greet:
    wasm: add_header.wasm          # a file in deploy/wasm
    config: { header: x-greeting, value: hello }
```

- A route may use up to 4 Wasm middlewares; Lua ones run first, then Wasm
  ones in the order listed.
- A missing module holds back the routes that use it.
- If Envoy can't start a plugin with its config (the plugin rejects it),
  envex **quarantines** that middleware: its routes are held back, routing
  for everything else continues, and the Timeline says why. Changing the
  middleware's config or module tries it again.
- Fail-closed by default (`fail_open: true` lets requests through when the
  plugin fails).
- `examples/wasm/add-header` is a small plugin to start from (it adds a
  request header from its config, or answers 403 with `{"deny": true}`):
  `cargo build --release --target wasm32-unknown-unknown`.

## Servers: which Envoys serve a route

Each Envoy belongs to a **server** (its group: `ENVEX_SERVER`, `main` by
default). A route is served by every server unless it names some:

```yaml
labels:
  edge.host: shop.example.com
  edge.servers: main,eu-2          # only these servers
```

Route files take `servers: [main, eu-2]`, TCP routes `edge.tcp.<name>.servers`,
and the Connector's Domain and TCP blocks have a "Servers" field.

**One site on several servers.** The same host (and path) may be claimed
by routes on different servers. A route naming servers is more specific
than one for every server: on those servers it wins, and the route for
every server keeps serving everywhere else. So running the same app on
each server (a remote server's containers are scoped to it automatically)
serves the site on each server from its own copy; point DNS at all of
them. Two routes for every server, or two naming a common server, still
conflict (priority, then age, decides).

**Backends on other servers (tunnel).** With `ENVEX_TUNNEL_PORT` set,
servers are linked by WireGuard. Each server always uses its own copy of
a site first; when it has none, or its copy is down, requests go through
the tunnel to the server that has one. A remote server's containers are
served only there by default; name more servers to serve them elsewhere
too, e.g. `edge.servers=eu-2,main`. TCP routes don't use the tunnel.

## TCP routes: databases and other plain TCP

Envoy can forward a port as plain TCP, for a database on another server, a
cache, anything that isn't HTTP:

```yaml
labels:                                  # on the container that serves it
  edge.enable: "true"
  edge.tcp.pg.port: "15432"              # Envoy listens here
  edge.tcp.pg.target_port: "5432"        # the container's port (default: its one exposed port)
  edge.tcp.pg.ipallow: "10.0.0.0/8"      # who may connect
  edge.tcp.pg.weight: "2"                # this replica's share (1-128, default 1)
```

```yaml
tcp:                                     # route files (deploy/routes/*.yaml)
  mysql2:
    port: 3307
    backends: ["vps3.example.com:3306"]  # another server; https:// = TLS to it
    ipallow: 10.0.0.0/8
```

In the Connector: a **TCP port** block wired to a container or an External
block. Other keys: `network`, `backend.tls`, `backend.tls.servername`,
`backend.tls.insecure` (as for HTTP).

- **Internal by default.** Other containers on `envex_edge` connect to
  `envoy:<port>` (for example, PHP connects to `envoy:3307`, and Envoy
  forwards to MySQL on VPS3). Nothing is opened on the server itself.
- **Public only on published ports.** `ENVEX_TCP_PORTS` (in `.env`) lists
  the host ports Envoy publishes: ports and ranges, `15432-15440,3307`.
  `just up` / `just deploy` publish them, recreating Envoy once when the list
  changes. A TCP route on one of these ports is public and **must** have
  `ipallow`, or it stays off. Note that ports published by Docker bypass
  `ufw`: the allow-list is what protects them.
- A port is used by one TCP route only, unless the routes pass TLS through
  by name (below); envex's own ports (80, 443, 8080, 8443, 9901, 4000,
  18000, 18001) can't be used. The Routes page lists TCP routes with their
  reach (public or internal) and allowed clients.

### TLS passthrough (by SNI)

For an app that must hold its own certificate (a mail server, a database
with TLS, an app checking client certificates), Envoy can forward TLS
connections **without decrypting them**, chosen by the name the client asks
for (SNI):

```yaml
labels:
  edge.enable: "true"
  edge.tcp.mail.sni: "mail.example.com,*.mail.example.com"
  edge.tcp.mail.target_port: "443"
```

- **Without `port`** the route sits on envex's HTTPS port (443), next to
  envex's own HTTPS sites: nothing new to publish or open. Connections for
  `mail.example.com` go to the app still encrypted; every other name is
  served by envex as before.
- A name is either served by envex (`edge.tls=true` on some route) or
  passed through, never both: the passthrough route is held back.
- **With `port`** routes on that port share it, one name each (plus at
  most one route without `sni` for every other connection). On a published
  port (`ENVEX_TCP_PORTS`) `ipallow` is still required.
- Route files take `sni:` the same way (then `port:` is optional); in the
  Connector it is the TCP port block's **TLS passthrough for** field.
- The app sees Envoy's address, not the client's, and envex has no access
  log of these connections (it never sees the requests).

## UDP routes: DNS, WireGuard, game servers

Envoy forwards UDP datagrams the same way, for DNS, a WireGuard or other
VPN endpoint, a game server, syslog or metrics (StatsD):

```yaml
labels:
  edge.enable: "true"
  edge.udp.dns.port: "5353"              # Envoy listens here (UDP)
  edge.udp.dns.target_port: "53"         # the container's port (default: the same as port)
  edge.udp.dns.ipallow: "10.0.0.0/8"     # whose datagrams are forwarded
  edge.udp.dns.idle_timeout: "30s"       # a client's session ends after this long without datagrams (default 60s)
```

```yaml
udp:                                     # route files
  dns:
    port: 5353
    backends: ["ns1.example.com:53"]     # host:port (no https://)
    idle_timeout: 10s
```

In the Connector: a **UDP port** block wired to a container or an External
block. Other keys: `network`, `servers`, `weight`.

- **Sessions.** Each client address and port gets its own upstream
  session (and so its own backend, when there are replicas), which ends
  after `idle_timeout` without datagrams. Raise it for long, quiet sessions
  such as VPN tunnels.
- **Internal by default**, like TCP: containers on `envex_edge` send to
  `envoy:<port>` (UDP). **Public only on published ports:**
  `ENVEX_UDP_PORTS` (in `.env`, `5353,27015-27020`) lists the UDP host ports
  Envoy publishes, and a UDP route on one of them **must** have `ipallow`.
- **Allow-list:** datagrams from other clients are dropped (UDP has no
  connection to refuse).
- UDP ports are separate from TCP ones: `edge.tcp.dns.port: "5353"` and
  `edge.udp.dns.port: "5353"` can both be set. One UDP route per port;
  51820 is the WireGuard tunnel's. The Routes page lists UDP routes.
- The app sees Envoy's address, not the client's.

## Resolution rules (deterministic)

1. **Replicas**: containers with the same `edge.service` become one cluster with N endpoints. If replicas disagree on route labels, the oldest container's labels win, and a diagnostic is raised.
2. **Route order inside a vhost**: exact path → regex → longest prefix first → a method match → more header matches → more query matches → higher `priority` → older service. So `edge.match.header.x-env=canary` on a second service sends only the marked requests there, whatever the priorities.
3. **Conflict**: two different services claim the same host, the same path match and the same `edge.match.*`. Higher `priority` wins, then the service whose oldest container is older. The loser gives up only the contested host (its other hosts keep working) and gets a **conflict** diagnostic. A route left with no hosts is dropped.
4. **Unreachable**: the container shares no network with Envoy and has no `edge.network`. It's excluded, with a diagnostic.
5. **Lifecycle → traffic**:
   - Running with no Docker healthcheck, or `healthy` → serves traffic.
   - `health: starting` or `unhealthy` → **withheld** from the endpoint list, with a diagnostic. They are left out, not marked UNHEALTHY: Envoy treats UNKNOWN as healthy, and its panic mode would send traffic to UNHEALTHY hosts anyway.
   - `kill` (SIGTERM/SIGINT/SIGQUIT/SIGKILL) → DRAINING. `die`, `stop`, `pause` and `destroy` → removed. Both are pushed **immediately**, bypassing the debounce.
   - Requests that hit a just-stopped replica are retried on another replica. For any method: failures where the request never reached the app (connect failure, refused stream, reset before request). For GET, HEAD and OPTIONS also: the connection dying with the request in flight (`reset`), because replaying those is harmless. POST/PUT/DELETE are never replayed after they may have reached the app.
6. **Invalid labels** (bad port, empty host): the container is skipped with a diagnostic. Invalid labels never crash or block other routes.

## Adding a server

In the console: **Servers → Add a server** creates the kit to download
(one download), with the commands to run on the new server. Or on the main
server, with `ENVEX_REMOTE_PORT=18443` in `.env` (and
`ENVEX_REMOTE_HOST` if remote servers reach it under another name than
`ENVEX_DOMAIN`):

```sh
scripts/remote-kit.sh eu-2          # writes remote-kits/eu-2
scp -r remote-kits/eu-2 root@eu-2.example.com:/opt/envex-remote
ssh root@eu-2.example.com /opt/envex-remote/install.sh
```

The new server's Envoy connects over mutual TLS and serves every route
without `servers`, plus those naming `eu-2`. Its agent reports eu-2's own
containers: label them as on the main server (`edge.enable`, `edge.host`,
...) and attach them to eu-2's `envex_edge` network; they are served by
eu-2 only. The kit runs the same image versions as the main server: release
images are pulled from their registry; a local build must be loaded there
first (`docker save envex/xds_server:dev | ssh root@eu-2.example.com docker load`).
Revoke it with the **Revoke** button on its card on the Servers page.
