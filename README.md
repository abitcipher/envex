## EnvEx

**Label a container, get a route.** A self-hosted Envoy xDS control plane with a
Traefik-like Docker experience and a real-time operator console.

```yaml
services:
  whoami:
    image: traefik/whoami
    networks: [envex_edge]
    labels:
      edge.enable: "true"
      edge.host: "whoami.localhost"
      edge.port: "80"
```

**User guide** (installation, routes, the console, access control, several
servers): [English](docs/en/README.md), [українською](docs/uk/README.md).

- **control_plane/** (Elixir/Phoenix): watches Docker, compiles labels into a routing model, and serves the LiveView console
- **xds_server/** (Rust/tonic): turns that model into Envoy resources and serves them over ADS
- **Envoy**: the data plane. Its static bootstrap only knows where the xDS server is.

Route options (IP allow-list, CORS, rate limit, headers, compression,
retries) are labels too, set once as a named policy or per route:

```yaml
      edge.policy.office.ipallow: "203.0.113.0/24"
      edge.policies: "office"
      edge.ratelimit: "100/s"
```

Apps can require a sign-in: basic auth, an auth service such as Authelia (`edge.forwardauth.url`), or your envex console account (`edge.signin=envex`).
Backends outside Docker (a NAS, a VM, a service on the host, an external HTTPS site) are declared in YAML files in `deploy/routes/`, with the same options:

```yaml
routes:
  nas:
    host: nas.example.com
    tls: true
    backends: [192.168.1.10:5000]
    signin: envex
```

### Install on Debian or Ubuntu

The package runs envex as a Docker Compose stack of the release images
(needs Docker and the Compose plugin, version 2.17 or newer):

```sh
sudo apt install ./envex_0.18.2_all.deb   # from GitHub Releases
sudo envex setup                          # domain, certificates, console, password; starts envex
envex help                                # status, logs, doctor, admin-password, edit, ...
```

Debian 13 and Ubuntu 22.04/24.04 have everything in their own
repositories. Debian 12's own `docker-compose` is version 1, so install
Docker from Docker's repository first
([docs.docker.com/engine/install/debian](https://docs.docker.com/engine/install/debian/)):
`sudo apt install docker-ce docker-ce-cli containerd.io docker-compose-plugin`.

Settings live in `/etc/envex/envex.env` and are kept on upgrades and on
removal; `apt purge envex` deletes them. Route files go in
`/etc/envex/routes/`. `scripts/build-deb.sh` builds the package, and
`scripts/deb-test.sh` tests install, setup, upgrade, removal and purge on a
clean distribution in containers (run it on a server, not your desktop:
it starts a privileged Docker engine); `scripts/deb-vm-test.sh` does the
same with systemd and a reboot in an emulated VM.

### Kubernetes

envex is also an ingress controller. Install it with Helm, then give an Ingress the class `envex`; route options are `edge.*` annotations:

```sh
helm install envex deploy/helm/envex -n envex --create-namespace --set domain=example.com
```

```yaml
kind: Ingress
metadata:
  annotations:
    edge.ratelimit: "100/s"
spec:
  ingressClassName: envex
  rules:
    - host: shop.example.com
      http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: shop, port: {number: 80}}}}]}
```

With the Gateway API CRDs installed, it also serves HTTPRoutes, GRPCRoutes, TCPRoutes, TLSRoutes and UDPRoutes attached to Gateways of the GatewayClass `envex` (matches, weights, filters, ReferenceGrants), and writes their status so `kubectl describe httproute` says why one isn't served.

envex reads the cluster and writes only status. Two options need more
access: `tls.secrets` (serve the certificates in TLS Secrets) and
`ingressAddress` (write the Ingress status). Open the console with
`kubectl -n envex port-forward deployment/envex 4000`. `just k8s-e2e` tests
it all in a kind cluster. Example: `deploy/kubernetes/example-whoami.yaml`.
The full guide: [docs/KUBERNETES.md](docs/KUBERNETES.md).

### Users and single sign-on

The console has three roles: a **viewer** sees everything and changes
nothing, an **operator** also changes routing (Connector, disabling routes,
Docker actions), and an **admin** also manages users, API tokens and servers.

- **Local users**: admins add them on Settings → Users. Changing a user's
  password, role or status signs them out everywhere.
- **The `.env` admin** (`just admin-password`) is the break-glass account:
  always an admin, and changed only on the server.
- **Single sign-on** (OpenID Connect: Authelia, Authentik, Keycloak, …):
  register a client with redirect URI
  `https://console.<domain>/auth/oidc/callback` and set:

  ```sh
  ENVEX_OIDC_ISSUER=https://auth.example.com
  ENVEX_OIDC_CLIENT_ID=envex
  ENVEX_OIDC_CLIENT_SECRET=...
  ENVEX_OIDC_ROLES=envex-admins=admin,ops=operator,staff=viewer
  ENVEX_OIDC_NAME=Authelia        # "Sign in with Authelia"
  ```

  The role comes from the provider's groups each time it's checked; users
  in none of the listed groups are refused. SSO sessions last 12 hours.
  `just sso-demo` runs Authelia with an `envex` client already set up.

Every console account can open apps labeled `edge.signin=envex`. To allow
only some of them, list groups or users:

```yaml
      edge.signin: envex
      edge.signin.groups: "ops,staff"
      edge.signin.users: "alice"
```

The app receives `Remote-User`, and `Remote-Groups` for SSO users; Envoy
removes both headers if a visitor sends them.

### Repository layout

```
envex/
├── README.md
├── justfile                         # dev entrypoints (proto, up, e2e, …)
├── docs/
│   ├── ARCHITECTURE.md              # design, xDS rules, decision log, roadmap
│   └── LABELS.md                    # edge.* label spec
├── proto/
│   └── envex/control/v1alpha1/
│       └── control.proto            # Elixir ⇄ Rust contract (the IR)
├── examples/
│   └── whoami.ir.json               # hand-written IR snapshot (walking skeleton)
├── xds_server/                      # Rust crate
│   ├── Cargo.toml
│   ├── build.rs                     # tonic-build for ../proto
│   ├── src/{main.rs, control/, ir/, translate/, xds/, events.rs, metrics.rs}
│   └── tests/golden/                # *.ir.json → *.envoy.json
├── control_plane/                   # Phoenix app (no Ecto in v1)
│   ├── lib/envex/                   # core: providers/, store, planner, compiler, labels, ir, bridge/
│   ├── lib/envex_web/               # LiveView console + /api/v1
│   ├── assets/ts/                   # TS/React islands: React Flow topology (+ classic SVG fallback), shadcn/ui, JSON diff
│   └── test/
└── deploy/                          # 
    ├── compose.yaml                 # envoy, xds_server, control_plane, socket-proxy, demo apps
    ├── envoy/envoy.yaml             # static bootstrap: node id + ADS cluster + admin
    └── certs/                       # local dev certs (gitignored)
```

### Status

Label a container and it's routed in under half a second. Scaling and restarts drop no requests (`just test`, `just e2e`). The operator console shows routes, services (Docker and Envoy views side by side), per-Envoy xDS sync, a timeline, an intended-vs-running config inspector and a route tester. Every option (views, theme, deployment settings with their source) is on one Settings page. A read-only JSON API lives at `/api/v1`. 
The topology is interactive (React Flow + shadcn/ui), with a dependency-free classic view as fallback. Tag `v0.5.0-lite` is the whole console without npm/React. 
So far: `edge.tls=true` gets a host an automatic certificate (ACME HTTP-01 through Envoy, delivered by SDS, renewed without dropping connections), and scale-down no longer drops idempotent requests. The console has a sign-in (`just admin-password`) and can be published at `https://console.<domain>` (`ENVEX_CONSOLE_PUBLIC=true`); without a password it refuses anything that comes through Envoy. Scripts use read-only API tokens (Settings → API tokens): `curl -H "Authorization: Bearer $TOKEN" https://console.<domain>/api/v1/routes`. Uptime monitors can poll `/healthz` without one.

Added per-route policies (IP allow-list, CORS, rate limit, headers, compression, retries) and app sign-in: 
basic auth, forward auth to Authelia/Authentik/oauth2-proxy, and envex sign-in (`deploy/sso-demo` runs Authelia next to it). 
+ Route files for backends outside Docker, HTTPS to backends (verified, or explicitly not for self-signed ones) and `backend.host` for external services.  + Connector, a visual route editor (domains, paths, policies, sign-in, services wired to containers, with domain checks, automatic certificates and Docker actions). 
+ Path rewrites, redirects, request transforms, TCP routes (databases on other servers) and Lua and Wasm middleware. 
+ Manages several servers from one console (a WireGuard/mTLS link and an agent on each remote server). 

+ Translates the console into 22 languages. 
+ Users with roles, single sign-on through OpenID Connect, and per-route group limits for app sign-in. 
+ Makes envex an ingress controller for Kubernetes: a Helm chart, Ingresses with `edge.*` annotations, read-only access ([docs/KUBERNETES.md](docs/KUBERNETES.md)). 
+ Gateway API: HTTPRoutes with header, query and method matches, weighted backends, filters and status; GRPCRoutes, TCPRoutes, TLSRoutes and UDPRoutes; Gateway API CRDs installed while envex runs are picked up without a restart. 
+ Header, query parameter and method matches everywhere: labels (`edge.match.*`), route files, Kubernetes and the Connector's Path block. 
+ TLS passthrough by SNI: apps holding their own certificate are reached on 443 next to envex's HTTPS sites (`edge.tcp.<name>.sni`, route files, the Connector, TLSRoutes).
+ UDP routes: DNS, WireGuard, game servers (`edge.udp.<name>.*`, route files `udp:`, the Connector's UDP port block, `ENVEX_UDP_PORTS`, UDPRoutes); an allow-list drops other clients' datagrams.

Live traffic: Envoy pushes its access logs and stats to envex (no polling). The console shows requests per second, 5xx share and p95 latency per route and service, a live request log (`/requests`), and busy or failing links on the topology; scripts read `/api/v1/traffic`.

```sh
cp .env.example .env   # set SECRET_KEY_BASE
just up demo           # envoy, xds_server, control_plane, socket proxy + demo apps
just e2e               # end-to-end checks
open http://localhost:4000   # console (loopback only; on a server: ssh -L 4000:127.0.0.1:4000 host)
```

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/LABELS.md](docs/LABELS.md).

## Acknowledgments


## LICENSE
Under the MIT license. See [LICENSE](https://github.com/abitcipher/envex/blob/master/LICENSE) file for details.
