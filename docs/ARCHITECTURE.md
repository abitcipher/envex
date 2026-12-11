# Envex — Architecture (Phase 1)

> A self-hosted Envoy control plane with a Traefik-like developer experience:
> label a Docker container, and Envoy routes to it within a second. Kuma-grade
> visibility into what the data plane is actually doing.

Status: **draft v0.1** — Phase 1 deliverable. Decisions are recorded in §9.

---

## 1. What changed vs. the original brief

The original brief is sound. These are the changes, most important first:

| # | Change | Why |
|---|--------|-----|
| 1 | **Elixir sends a small domain model (the IR), not Envoy JSON.** Rust compiles the IR into Envoy protobufs. | Envoy's proto surface is huge. Rust has typed, generated Envoy crates. Elixir does not, and hand-building Envoy JSON in Elixir is where bugs would hide. Envoy Gateway uses the same layering: Provider → Translator → **IR** → xDS Translator. |
| 2 | **The bridge contract is a versioned `.proto`** (`proto/envex/control/v1alpha1`), served by Rust over gRPC on loopback or a UDS. | One schema with codegen on both sides. It can be debugged with `grpcurl`. Validation errors come back synchronously. Not untyped JSON. |
| 3 | **Versions are content hashes, computed per xDS type.** | "Bump only on real change" comes for free. Restarts give the same version for the same state, so Envoy sees no churn. A change to endpoints doesn't resend listeners. |
| 4 | **Warm-up gates on both sides.** | Without them, a restarted Rust server serves an *empty* snapshot and wipes every route, and so does an Elixir start that pushes before the first Docker list finishes. This is the most dangerous failure mode in the original design. |
| 5 | **Push order: make-before-break** (CDS → EDS → LDS → RDS, removals last). | Avoids 503s while a route points at a cluster Envoy doesn't know yet. |
| 6 | **Debounce + periodic reconcile**, alongside the event stream. | `docker compose up` sends dozens of events, so batch them into one push. A full re-list every 30 s heals missed events. |
| 7 | **Network events + an `edge.network` label.** | IPs change on `network connect/disconnect`, not only on start/die. Containers on several networks need an explicit choice. A container that shares no network with Envoy is flagged "unreachable" in the UI instead of silently failing. |
| 8 | **Docker health + draining → EDS health status.** | `kill` marks an endpoint DRAINING before `die` removes it, which gives graceful shutdown. `health_status: unhealthy` maps to UNHEALTHY. |
| 9 | **TLS through SDS**, not inline certs. | Certificates rotate without draining listeners. It's also the hook for ACME later. |
| 10 | **Pluggable providers** (Docker first, then file/API, later Kubernetes or Consul). | The UI's "manual routes" become just another provider. This is what makes it Traefik-like. |
| 11 | **UI = LiveView shell + TypeScript islands** and a public JSON/WebSocket API. | See §7. You get LiveView's real-time state for free, rich TS components where they pay off, and an API that a TS SPA, Flutter app or CLI can use later. |
| 12 | **Docker socket behind a read-only socket proxy.** | `docker.sock` is equivalent to root. The control plane only needs `containers`, `events` and `networks` (GET). |
| 13 | **`control_plane_ui/` → `control_plane/`** | It's the brain *and* the UI. |

What did **not** change: Elixir is the brain and UI, Rust is the xDS server, and
**Option A (separate processes)** is the bridge.

---

## 2. Bridge decision: Option A (separate processes) over Option B (NIF)

| Criterion | A: Rust sidecar over gRPC | B: Rustler NIF + Tokio in BEAM |
|---|---|---|
| Fault isolation | Rust panic = process restart. Envoy keeps its last config. | A panic or segfault in the NIF can kill the **whole BEAM**, including the UI. |
| Debugging | `grpcurl`, separate logs, `tokio-console`, attach a debugger to one process | Mixed stacks, and scheduler interaction is hard to profile |
| Protobuf handling | Envoy protos live only in Rust | Same, but NIF term ↔ struct conversion adds a third model |
| Deploy | Two binaries (one compose file, or one container with a supervisor) | One release, but a Rust toolchain is needed in every Elixir build |
| Hot upgrades | Independent | NIF reload with live Tokio threads is fragile |
| Test in isolation | Rust can run without Elixir (feed IR via `grpcurl`) | No |

**Decision: A.** The single-binary convenience of B isn't worth tying the UI's
availability to the xDS server, or the reverse.

---

## 3. System overview

```
                         ┌──────────────────────── envex host ────────────────────────┐
                         │                                                             │
 docker.sock ──► socket-proxy (RO) ──► ┌──────────── control_plane (Elixir) ─────────┐  │
                         │             │ Provider.Docker ─┐                          │  │
                         │             │ Provider.File  ──┼─► Store ─► Planner ──────┼──┼─┐
                         │             │ Provider.Api   ──┘  (ETS)   (debounce,     │  │ │ ApplySnapshot(IR)
                         │             │                              pure Compiler)│  │ │ gRPC, loopback/UDS
                         │             │ Phoenix LiveView UI + JSON API ◄── PubSub ◄─┼──┼─┤
                         │             └─────────────────────────────────────────────┘  │ │ WatchDataPlane (stream)
                         │                                                             │ ▼
                         │             ┌──────────── xds_server (Rust) ──────────────┐  │
                         │             │ control API (tonic) ─► Translator (IR→Envoy)│  │
                         │             │                         │                   │  │
                         │             │                  SnapshotCache (per-type     │  │
                         │             │                   hash versions)            │  │
                         │             │                         │                   │  │
                         │             │ ADS server (tonic, SotW) ◄─ per-stream state │  │
                         │             └────────────────────────▲────────────────────┘  │
                         └──────────────────────────────────────┼──────────────────────┘
                                                    gRPC :18000 │ ADS (LDS/RDS/CDS/EDS/SDS)
                                      ┌─────────────────────────┴───┐
         clients ── :80/:443 ────────►│ Envoy (1..N nodes)          │──► app containers
                                      │ admin :9901 (internal only) │    (edge.* labels)
                                      └─────────────────────────────┘
```

### Data flow for one change

1. `docker run -l edge.enable=true -l edge.host=app.localhost …`
2. `Provider.Docker` receives `start`, inspects the container, and emits a normalized `%Workload{}`.
3. `Store` upserts it into ETS. `Planner` (re)arms a **150 ms debounce** timer.
4. When the timer fires, `Envex.Compiler.compile(workloads)` runs. It's a **pure function** that returns `{ir_snapshot, diagnostics}`. Diagnostics are warnings and conflicts, shown in the UI.
5. If `hash(ir)` is unchanged, stop. Otherwise call `generation += 1` and `ApplySnapshot`.
6. Rust validates the IR, translates it to Envoy resources, and hashes each type. Only types whose hash changed get a new version.
7. The ADS server pushes the changed types to each connected Envoy, in make-before-break order.
8. Envoy sends ACK or NACK. Rust emits `Acked`/`Nacked` events on `WatchDataPlane`. Elixir broadcasts them on PubSub, and the UI updates.

Target: under 1 s from `docker run` to routable, and under 10 ms of that in our code.

---

## 4. Responsibilities

### 4.1 Elixir — `control_plane/` (the brain)

Owns **intent**: what should be routed, and why.

```
Envex.Application
├── Phoenix.PubSub
├── Envex.Providers.Supervisor            (one_for_one)
│   └── Envex.Providers.Docker.Supervisor (rest_for_one)
│       ├── Docker.EventStream   — Req over unix socket, GET /events (streaming),
│       │                          reconnect with backoff + `since=` replay
│       └── Docker.Reconciler    — full list on boot and every 30 s → Store.replace_all/2
├── Envex.Store                  — GenServer owning ETS :envex_workloads (source → workloads)
├── Envex.Planner                — debounce, calls the pure Compiler, holds current IR + hash + generation
├── Envex.Bridge.Client          — gRPC ApplySnapshot, retries until Rust has the latest generation
├── Envex.Bridge.Watcher         — WatchDataPlane stream → ETS :envex_nodes + PubSub
└── EnvexWeb.Endpoint            — LiveView UI, JSON API, admin proxy
```

Pure modules (no processes, unit and property tested):

- `Envex.Labels`: parses `edge.*` labels into route specs, and returns errors as data.
- `Envex.Compiler`: workloads → IR. Groups replicas, resolves conflicts, orders routes, emits diagnostics.
- `Envex.IR`: structs that mirror the proto. Encoding happens at the boundary only.

**Startup gate:** `Planner` doesn't push anything until every enabled provider
reports `:synced` (Docker: the first full list has finished).

### 4.2 Rust — `xds_server/` (the compiler + server)

Owns **Envoy correctness**: valid resources, versions, nonces, ordering.

```
xds_server/src/
├── main.rs            — config, tracing, start both tonic servers
├── control/           — envex.control.v1alpha1 service (ApplySnapshot, WatchDataPlane, ListNodes, Render)
├── ir/                — prost-generated IR + semantic validation
├── translate/         — PURE: IR → {Listener, RouteConfiguration, Cluster, ClusterLoadAssignment, Secret}
│   ├── listener.rs, route.rs, cluster.rs, endpoint.rs, secret.rs
│   └── golden tests: tests/golden/*.ir.json → *.envoy.json
├── xds/
│   ├── cache.rs       — immutable Snapshot { per type: version (hash) + resources }, ArcSwap
│   ├── ads.rs         — AggregatedDiscoveryService impl
│   ├── stream.rs      — per-stream state machine: last sent version/nonce per type, ACK/NACK detection
│   └── order.rs       — make-before-break push sequencing
├── events.rs          — broadcast channel → WatchDataPlane subscribers
└── metrics.rs         — Prometheus: pushes, acks, nacks, connected nodes, push latency
```

Crates (versions pinned in Phase 3): `tonic`, `prost`, `envoy-types` (Envoy
protos for tonic/prost), `tokio`, `arc-swap`, `tracing`, `blake3` (hashing),
`tonic-reflection` (for grpcurl), `tonic-health`.

**Startup gate:** until the first `ApplySnapshot`, ADS streams are accepted and
requests are **held without a response**. Envoy keeps its previous config, or
stays in "initializing" on first boot. Rust never serves an empty snapshot it
didn't receive. Optional later: persist the last IR to disk so a Rust restart
can serve right away.

### 4.3 Envoy — `deploy/envoy/envoy.yaml`

Static bootstrap only:
- `node.id` and `node.cluster`, from env or the hostname
- `dynamic_resources.ads_config` → `xds_cluster` (HTTP/2, `xds_server:18000`)
- `lds_config` / `cds_config` with `ads: {}`
- admin on `0.0.0.0:9901`, **reachable only on the internal network**

Everything else arrives over xDS.

---

## 5. xDS correctness rules (the Rust server must follow these)

1. **SotW ADS** on one stream per Envoy. Delta xDS comes later. The cache stores whole per-type resource sets, so adding delta later is additive.
2. **Versions** are `blake3` of the deterministically encoded, name-sorted resources of that type, truncated to 16 hex chars.
3. **Nonces** are unique per response. A request with a stale `response_nonce` is ignored, as the xDS protocol requires.
4. **ACK** = request carries the version we sent and no `error_detail`. **NACK** = it carries `error_detail`. Record per node and type: the last accepted version, and the rejected version + message. **Never resend the NACKed version.** Wait for a new snapshot. The stream stays up.
5. **Ordering** for one snapshot change: send new or changed CDS → EDS for those clusters → LDS → RDS → then removals. For SotW, removals come with the CDS/LDS set that no longer contains the resource. Envoy is the one requesting EDS/RDS by name, so we send only after Envoy subscribes.
6. **Warming**: a new cluster can't be used until its EDS arrives. Push EDS immediately when Envoy subscribes to a cluster that has endpoints.
7. **Default vhost**: unmatched Host → `direct_response 404` with a short body naming envex, so a missing route is obvious.

---

## 6. Ports and networks

| Component | Port | Exposure |
|---|---|---|
| Envoy HTTP / HTTPS | 8080 / 8443 in the container → host 80 / 443 | public |
| Envoy admin | 9901 | internal network only (UI proxies a GET allowlist) |
| xds_server ADS | 18000 | internal network (`envex_mesh`) |
| xds_server control API | 18001 or UDS `/run/envex/control.sock` | loopback / shared volume only |
| control_plane UI | 4000 on 127.0.0.1 (SSH tunnel); `console.<domain>` over HTTPS through Envoy when `ENVEX_CONSOLE_PUBLIC=true` | sign-in required once a password is set; without one, proxied requests are refused |
| docker-socket-proxy | 2375 | internal only, RO: `CONTAINERS=1 EVENTS=1 NETWORKS=1` |

Networks: `envex_edge` is shared by Envoy and the app containers. App
containers must join it, or name a shared network in `edge.network`.

---

## 7. UI strategy: LiveView shell + TypeScript islands

**Recommendation:** Phoenix LiveView for the app shell, tables, forms and every
real-time list. Reconnects, diffing and pub/sub need no extra code. Where
LiveView is weak, mount **TypeScript components through `phx-hook`**:

- **Topology graph**, two renderers behind one hook (`assets/ts/topology/`):
  - *Interactive* (default): **React Flow (xyflow)** with **shadcn/ui** nodes and tooltips. Pan and zoom, path tracing on hover or keyboard focus, animated edges for live traffic paths, dashed amber for draining. Each node links to the Routes or Services page that explains it.
  - *Classic*: the dependency-free layered SVG from v0.5.0-lite.
  - The server default is `ENVEX_UI_TOPOLOGY=interactive|classic`; each browser can override it on **/settings**. If the React chunk fails to load, the hook falls back to Classic and says so.
- **Diff viewer** (`assets/ts/json_diff.ts`): Myers line diff with folded context, used for generation N−1 vs N and for intended vs running config.

Build: Phoenix's esbuild compiles TS/TSX and splits code (`--format=esm --splitting`).
React, React Flow and Radix live in one lazy chunk (~190 KB gzipped) that is
fetched only when the interactive topology mounts. Every other page loads
only `app.js` (~50 KB gzipped). JS dependencies come from
`assets/package.json` (`npm ci` in the Docker build). `just typecheck` runs `tsc --strict`.

**shadcn/ui and daisyUI share one theme.** shadcn components are copied into
`assets/ts/components/ui/` (Badge, Card, Tooltip). Their tokens (`bg-card`,
`text-muted-foreground`, `border-border`, …) are mapped in `app.css` onto the
daisyUI variables the HEEx pages use, so islands and server-rendered pages
follow the same light/dark/system theme. React Flow's `--xy-*` variables are
mapped the same way.

**Spare (downgrade) version:** git tag `v0.5.0-lite` is the console with no
npm, React or node_modules: `git checkout v0.5.0-lite -- control_plane`, or
deploy that tag. At runtime, `ENVEX_UI_TOPOLOGY=classic` gives the same
topology without downloading React.

**Why not a full TS SPA or Flutter now:** it doubles the API surface before
the domain is stable, and Flutter web is a poor fit for dense, text-heavy admin
tables (SEO and a11y don't matter here, but text selection, find-in-page and
copy/paste do). **Future-proofing:** every screen reads from the same
`Envex.*` context functions that back a versioned `/api/v1` with a Phoenix
Channel event feed. A standalone TS SPA, a Flutter desktop app or `envexctl`
can be added later without touching the core.

**Principle: all settings live on one page (`/settings`).** View switches,
the theme, feature toggles, parameters and, later, language are never put
inline in widgets or the header. One schema, `Envex.Settings`, defines every
option (key, scope, group, label, allowed values, default). The page is
generated from it, so a new option needs only a schema entry. Two scopes:

| Scope | Where it's stored | How screens get it | Editable |
|---|---|---|---|
| Browser preference | localStorage `envex:prefs` (theme: `phx:theme`, read before first paint) | sent as LiveView connect params on every join, validated by `Envex.Settings.cast/1` | yes |
| Server setting | environment variables | read at runtime, shown with its source (env var or default) | read-only until persisted config exists |

Reset removes stored preferences instead of writing today's defaults, so the
browser keeps following server defaults. Language will need the preference
at first render too (a cookie), because pages are server-rendered.

**Principle: the UI is event-linked to the subsystems, in both directions.**
UI state follows server events, never timers, wherever a subsystem can emit
them. User actions become commands, and their outcome comes back as events.

| Path | Mechanism | Status |
|---|---|---|
| Docker → UI | Docker `/events` stream → Store → PubSub `{:workloads_changed}` → LiveView | ✅ push |
| Planner → UI | new plan → PubSub `{:plan}` → LiveView (+ Timeline with diff) | ✅ push |
| Rust xds_server → UI | `WatchDataPlane` gRPC stream (hello, connect, pushed, ACK, NACK) → Bridge → PubSub | ✅ push |
| Envoy → UI (xDS state) | carried by the Rust stream above | ✅ push |
| Envoy → UI (endpoint health, stats) | admin API polled every 5 s | ⚠️ poll. Planned: Envoy pushes over gRPC (`metrics_service` stats sink, outlier/health event log) to xds_server, which forwards them on `WatchDataPlane` |
| LiveView → browser | coalesced refresh (150 ms) + `push_event("topology")` to the React island | ✅ push |
| Browser → server | LiveView events (filters, route tester, inspector reload) | ✅ read-only commands |
| UI command → Envoy → UI | e.g. drain endpoint / disable route: LiveView → core → `ApplySnapshot` → Rust → Envoy, outcome back as ACK/NACK events | planned (Phase 7, UI-managed routes) |

Screens (built in Phase 5), inspired by the Kuma GUI and the Envoy Gateway admin console:

| Screen | Content |
|---|---|
| Overview | node count, ACK status per type, last push latency, diagnostics badge, topology graph |
| Routes | host / path → service, source container(s), TLS, conflicts highlighted |
| Services | replicas, endpoint health (Docker + Envoy view), reachability warnings |
| Proxies | per Envoy node: version + ACK/NACK per type, last NACK error, connected-since, envoy version |
| Timeline | Docker events, snapshot generations, pushes, ACK/NACK in one ordered log |
| Inspector | IR (JSON), rendered Envoy resources, diff between generations, diff intended vs `config_dump` |
| Route tester | "Which route would `GET app.localhost/api/x` hit?", computed from the IR (`Envex.RouteMatcher` mirrors Envoy's matching order) and confirmed with a real request through Envoy |
| *(later)* Envoy admin | per node, read-only `/stats` browser. `/clusters`, `/server_info` and `/config_dump` already feed Services, Proxies and Inspector. |

**Core UI design conventions** (named, so they can be asked for by name):

- **Help behind (i) icons.** Explanations sit behind a small (i) icon at the
  start of the line (`ConsoleComponents.info/1`, React `InfoTip`), never as
  permanent text.
- **Abris** (`.abris` + `.abris-title`, `assets/css/app.css`): a framed short
  explanation with a thin, slightly rounded outline. The text starts at the
  normal padding. The title (no colon) sits in the bottom-end corner (bottom-left
  in RTL) on a backing with 75% transparency, painted above the text if they
  overlap. First used for the block list in the Connector's "Nothing selected"
  panel.
- **Rainbow glowy hover effect for abris** (`assets/js/abris.js`): as the
  pointer moves near a frame, its outline lights up in a rainbow around the
  pointer, with a faint halo just outside the outline. Nothing glows inside the
  frame. Any `.abris` gets it automatically; `.abris-glow` gives the effect
  alone to an existing card with a 1px border (the Settings panels use it). It is off in forced-colors mode and
  for touch. The idea comes from Google's current UI ("glowy hover" cards),
  limited to the outline.

---

## 8. Phased roadmap (revised)

The phases now produce a **walking skeleton early**: Rust is useful and
testable before any Elixir exists.

| Phase | Deliverable | Exit criterion |
|---|---|---|
| **1** ✅ | Architecture, label spec, IR proto, repo layout (this doc) | Decisions agreed. `protoc` compiles the IR. |
| **2** ✅ | `deploy/`: envoy.yaml (ADS), compose with Envoy, xds_server, socket proxy, 2× whoami | `envoy --mode validate` passes. Stack comes up. |
| **3** ✅ | Rust: translator (golden tests) + ADS server + control API | `grpcurl … ApplySnapshot < examples/whoami.ir.json` → `curl -H 'Host: whoami.localhost' :80` round-robins across both replicas. NACK shows up in `WatchDataPlane`. |
| **4** ✅ | Elixir: Docker provider, Store, Compiler, Planner, Bridge | `docker compose up` / `scale` / `stop` changes routes within 1 s. No push when nothing changed. Survives restarts of Rust and Docker. |
| **5** ✅ | LiveView UI + TS islands: Overview, Routes, Services, Proxies, Timeline, Inspector, Route tester, `/api/v1` | NACKs, conflicts and unreachable containers are visible without reading logs. |
| **6** | ✅ scale-down 503 fixed · ✅ HTTPS: ACME HTTP-01 + SDS · ✅ console sign-in + public route · ✅ API tokens + /healthz · ✅ Envoy pushes traffic and stats instead of admin polling | Cert rotation without dropped connections. `docker stop` gives zero 5xx under load. |
| **7** ✅ | Per-route policies: IP allow-list, CORS, rate limit, headers, compression, retries/timeout · basic auth (ext_authz → xds_server) · forward auth (Lua, Traefik semantics) · envex sign-in for apps | Fail-closed on any policy problem. Auth verified from the internet and in a real browser (Authelia demo). |
| **8** ✅ | Route files for backends outside Docker (8.1) · HTTPS to backends, `backend.host` (8.2) · demo and docs (8.3) | A file edit changes routing within seconds; a broken file never affects anything else. |
| **9** ✅ | **Connector**: a visual route editor page (React Flow): domains, paths, policies, services wired to Docker containers; the saved flow document is compiled into Envoy config; domain checks and automatic certificates. See "Phase 9: Connector" below | A domain pointed at the VPS gets HTTPS and reaches a running container without writing a label or a file by hand. |
| **10** ✅ | **Composable routes**: path rewrite (`backend.path`), redirects (www → apex, a Redirect block), request transforms, middleware (Wasm, Lua), TCP routes. See "Phase 10: many sites on one VPS" below | — |
| **11** ✅ | **Multiple servers**: server groups and persisted IR (11.1 ✅) · secured remote link (mTLS, join tokens) · agent on remote servers (their Docker) · Servers page · one site on several servers. See "Phase 11" below | A second VPS serves its own containers and shared sites, managed from one console. |
| **12** | **Console in 22 languages**: setup and language choice (12.1 ✅) · pages (12.2 ✅) · help texts and diagnostics (12.3 ✅) · React islands · right-to-left and fonts · all translations. See "Phase 12" below | Every screen reads naturally in the operator's language, including Arabic, Urdu and Yiddish right to left. |
| **13** ✅ | **Users & OIDC**: local users and roles (13.1 ✅) · role checks everywhere (13.2 ✅) · OIDC sign-in, role from the IdP's groups (13.3 ✅) · app sign-in for users, per-route groups (13.4 ✅) · docs and e2e (13.5 ✅). See "Phase 13" below | A viewer can't change anything; an IdP user gets the role their groups give, and loses it when the IdP drops them. |
| **14** | **Kubernetes**: provider reading Ingresses, Services and EndpointSlices (14.1 ✅) · Ingress details: default backend, host-less rules, Prefix paths, TLS Secrets, status (14.2 ✅) · Helm chart, read-only RBAC, kind e2e (14.3 ✅) · console (14.4 ✅) · guide docs/KUBERNETES.md (14.5 ✅; the k3s live test was skipped, the kind e2e covers the chart) — PHASE 14 COMPLETE. See "Phase 14" below | An Ingress with `ingressClassName: envex` is routed to its pods with the same `edge.*` options as a container. |
| **15** ✅ | **Gateway API**: header, query and method matches for every route (15.1 ✅) · HTTPRoutes of envex's Gateways, filters, weights, ReferenceGrants (15.2 ✅) · status writes and listener certificates (15.3 ✅) · Helm RBAC, GatewayClass, kind e2e (15.4 ✅) · console and docs (15.5 ✅) — PHASE 15 COMPLETE. See "Phase 15" below | An HTTPRoute attached to an envex Gateway is served with its matches and filters, and `kubectl describe` shows why one isn't. |
| **16** ✅ | **Gateway API, part 2**: CRDs installed or removed while envex runs (16.1 ✅) · GRPCRoute (16.2 ✅) · TCPRoute (16.3 ✅) · header, query and method matches in the Connector (16.4 ✅) · chart, kind e2e, console and docs (16.5 ✅). See "Phase 16" below | A GRPCRoute or TCPRoute attached to an envex Gateway is served; CRDs installed later are picked up without a restart. |
| **17** | **Edge protocols**: TLS passthrough by SNI (17.1 ✅) · TLSRoute (17.2 ✅) · UDP routes and UDPRoute (17.3 ✅) · request mirroring and RequestMirror (17.4 ✅) · chart, kind e2e and docs (17.5, IN PLAN). See "Phase 17" below | An app holding its own certificate is reached on 443 next to envex's sites; UDP services and mirrored traffic work from labels, route files, the Connector and Kubernetes. |
| **18** ✅ | **Install and user docs**: release images on ghcr.io (18.1) · Debian/Ubuntu package (18.2) · package tests and GitHub Release (18.3) · user guide in English with screenshots (18.4) · Ukrainian guide (18.5). See "Phase 18" below | `apt install ./envex_*.deb`, a setup wizard, and a guide in English and Ukrainian covering the main features. |

---

### Phase 9: Connector, the visual route editor (2026-12-05)

**Connector** is its own menu item and page: a React Flow editor (the
Topology page only views). From a palette you drag blocks onto a canvas and
wire them: domains and paths on the left, Docker containers on the right.
The canvas is saved as a React Flow document (`toObject()`:
nodes, edges, viewport); envex validates it, compiles it into the same
routing model labels and route files produce, and Envoy is configured from
that. Ideas borrowed from otelbin (graph + config side by side, validation
on nodes), Langflow (searchable palette by category, typed handles,
inspector panel), Flowsint/Renart (live status on nodes).

**Blocks** (each a node type with typed handles; a connection is only
accepted where it makes sense, `isValidConnection`):

| Block | Settings (inspector) | Connects to |
|---|---|---|
| **Domain** | host name(s), HTTPS (auto certificate), HTTP → HTTPS redirect; live: DNS points here?, reaches this Envoy?, certificate state | Path, Policy, Service, Endpoint |
| **Path** | prefix / exact / regex, strip prefix, timeout, priority | Policy, Service, Endpoint |
| **Policy** | any policy option (IP allow, CORS, rate limit, headers, compression, retries) or a named policy | Policy (a chain), Service, Endpoint |
| **Auth** | basic auth, forward auth (Authelia…), envex sign-in | Policy, Service, Endpoint |
| **Service** | protocol (HTTP/1.1, h2c, gRPC), load balancing, health check, HTTPS to backend, Host header | Endpoint |
| **Container** (from the palette's Docker list) | port (from its exposed ports), network; live: running, health, reachable by Envoy | — |
| **External / host** | `host:port`, `https://…`, `host.docker.internal:port` | — |

Shortcuts: Domain → Container directly means "path `/`, default service".
Several containers into one Service are load-balanced; a compose service
can be dropped as one block (all its replicas).

**What else is on the canvas**: routes defined by labels and route files
appear as **locked** blocks (with their source), so the canvas shows the
whole picture; they can be wired *to* (e.g. a new path on an existing
domain), but not edited.

**Import** (`Envex.Connector.Import`): a locked block's **Import** button
(or "Import all") draws that route as ordinary blocks in the draft:
domain → path → transform → auth → policy → service/redirect → containers or
externals. The domain block carries `adopts: <route>`. Once applied, the
Connector manages the route: the compiler holds back its label / route-file
version (`adopted:`), the Routes page lists it under **Held back**, and
envex never edits the containers or files. Removing the blocks (and
applying) hands the route back. Options with no block (`service`, `weight`)
are named in a note; routes from other servers and TCP routes are not
imported yet. Never imported (2026-12-11 outage: "Import all" took the
console route over, its copy couldn't reach the control plane on
envex_mesh, and the label version was held back): envex's own console route
(`envex-console`; `adoptions/1` also ignores it in older documents) and
routes with `edge.network` (Connector containers are reached over
envex_edge only); their locked blocks have no Import button.

**Apply warns before taking addresses offline** (after the same outage):
the preview also returns `lost` (`Envex.SnapshotDiff.lost/2`): HTTP host +
path, TCP port (+ SNI names) and UDP port that serve now (a redirect, or a
service with endpoints) and wouldn't after. The dialog lists them in red;
Apply needs a ticked confirmation, and the LiveView checks again at apply
time that every lost address was confirmed (the routing may have changed
since the preview).

**Disabling**: every route (Connector, labels, files) has **Disable** on the
Routes page. The list is kept in the Connector's directory
(`disabled.json`); the compiler leaves those routes out (`disabled:`) and
the Routes page lists them under **Held back** with **Enable**. Labels
(`edge.enable=false`) and route files (`enable: false`) can still switch a
route off at its source.

**Saving**: edits are a draft (kept on the server, so a reload or another
browser continues it). **Apply** validates and compiles the draft, shows
what changes in Envoy (the existing snapshot diff: routes, services,
endpoints added/removed/changed), then makes it live. Each applied version
is kept for undo; every apply is on the timeline. Problems are shown on the
block they concern, never as a failed save of the whole canvas: a broken
block is held back (fail-closed), the rest applies.

**Domain check** before a certificate: A/AAAA records must include one of
this server's public addresses (`ENVEX_PUBLIC_IPS`), and a token served by
Envoy must come back through `http://<domain>/` (proves it reaches this
Envoy, CDNs and NAT included). Then the existing ACME flow runs.

**Data**: the Docker provider lists every running container (labels
optional; only `edge.enable` routes by labels), with networks, ports,
compose project/service and health, for the palette. The document lives in
the control plane's data volume (`connector/draft.json`,
`connector/applied/<n>.json`); a provider (`:connector`) turns the applied
document into workloads, so the compiler, policies, TLS and console need no
special case (D22). Exportable as a route file.

**Envex owns its host** (user decision): it uses the host's capabilities and
offers them in the UI rather than staying read-only. A container that isn't
on `envex_edge` gets a **Connect** action; envex attaches it itself. Docker
writes go through a second socket proxy (`socket-proxy-write`) that only
the control plane reaches; reads stay on the read-only one. More actions
(restart, stop, logs) can use the same path.

Steps:
1. ✅ **Model and compile** (server; c610c1c, 1a7167c): Docker inventory of all containers;
   connector document → workloads, validation per block; draft, apply,
   versions; tests.
2. ✅ **The page** (5c89a32): palette (blocks + Docker containers, searchable), canvas,
   inspector, typed connections, locked existing routes, Apply with diff,
   live status on blocks.
3. ✅ **Domain check and certificates** on Domain blocks: `Envex.Domains`
   (DNS against `ENVEX_PUBLIC_IPS`, else the console host's addresses;
   reach through a one-off answer served by Envoy, `Envex.Certs.put_probe`);
   the certificate issuer refuses to ask the CA while DNS points elsewhere.
   Draft revisions: a save on top of a newer draft is refused and that
   editor shows the current one; open editors follow changes live and
   resync on reconnect.
4. ✅ **Comfort**: templates (domain → container, domain + paths,
   protected app, load-balanced), undo/redo (Ctrl+Z / Ctrl+Shift+Z),
   "Tidy up" (columns in request order, real block heights), export as a
   route file; route files gained `container:` targets for that. The
   www → apex redirect needs a redirect block (IR and Envoy support): moved
   to Phase 10.
5. ✅ **Docker actions**: Connect to `envex_edge` (step 1); on container
   blocks, per container: restart and stop (confirmed first), start for
   matching stopped containers, the last 200 log lines (read proxy). Every
   action is on the timeline. Phase 9 is complete; Phase 10 next (the user
   marked both as very important).

### Phase 18: installation and user documentation (2026-12-10)

The user's choice after 17.3 (17.4+ set aside, IN PLAN): a real install
for Debian/Ubuntu (other distributions later) and a consistent user guide
in English and Ukrainian, with screenshots. Decisions:

* **Package = Compose + ready images.** The .deb installs envex under
  `/opt/envex` (compose files, Envoy bootstrap, scripts), its settings in
  `/etc/envex/`, a systemd service and an `envex` command (setup wizard:
  domain, ACME e-mail, admin password, ports; status, logs, upgrade). It
  depends on Docker and the Compose plugin and pulls versioned images from
  GitHub Container Registry; nothing is built on the server.
* **Distribution = GitHub Releases.** `apt install ./envex_<version>_<arch>.deb`;
  upgrades by installing the next one (no apt repository yet).
* **Screenshots** from a local demo instance with sample apps and made-up
  data, taken by a Playwright script so they can be retaken after UI
  changes; no real hosts, addresses or sessions.
* **Docs** in `docs/en/` and `docs/uk/` (same file names), screenshots in
  `docs/images/`. English first, then Ukrainian. LABELS.md, KUBERNETES.md
  and this file stay as the technical references.

Steps:

1. ✅ **Release images.** `VERSION` (0.18.0) is the one version;
   `scripts/set-version.sh` writes it into mix.exs, Cargo.toml/.lock and
   the chart (`--check` verifies). Images
   `ghcr.io/abitcipher/envex-{control-plane,xds-server,tunnel}:<version>`:
   `scripts/release-images.sh` builds them for this machine (`--push`,
   `PLATFORMS=` with buildx), `.github/workflows/release-images.yml` builds
   amd64 and arm64 natively on a `v<version>` tag and joins them into one
   tag. `deploy/compose.yaml` takes `ENVEX_CONTROL_PLANE_IMAGE`,
   `ENVEX_XDS_IMAGE` (dev defaults), the tunnel sidecar `ENVEX_TUNNEL_IMAGE`
   (built only in a checkout); `scripts/compose-release.py DIR` writes the
   package's compose file (no `build:`, release defaults) and
   `release.env`. The chart defaults to the release images (empty tag =
   appVersion). Tested on a fresh Docker-in-Docker host from loaded images
   (`--pull never`): routes in ~5 s. Found there and fixed: Envoy could
   start before `xds_server` had a DNS name and then stall on the host's
   search domain: Envoy `depends_on` xds_server, and its resolver skips
   search domains. Not pushed yet: publishing is asked first.
2. ✅ **The package.** `scripts/build-deb.sh [VERSION]` →
   `dist/envex_<version>_all.deb` (no binaries, so one package for amd64
   and arm64; depends on `docker.io | docker-ce` and `docker-compose-v2 |
   docker-compose-plugin | docker-compose (>= 2.17)`). Layout: the release
   compose file, `release.env` and Envoy's bootstrap in `/opt/envex/deploy`;
   `compose-tcp.sh` and `remote-kit.sh` in `/opt/envex/scripts`; settings
   in `/etc/envex/envex.env` (made on first install: a random
   `SECRET_KEY_BASE`, routes and Wasm folders in `/etc/envex`, every option
   from `.env.example` commented; mode 600; `/opt/envex/.env` links to it);
   `envex.service` (oneshot, `envex up`/`envex down`). The `envex` command:
   `setup` (wizard, or flags for scripts: `--domain`, `--acme
   production|staging|off`, `--console-public|private`,
   `--admin-password-stdin`, `--yes`), `start|stop|restart`, `status`,
   `logs`, `admin-password`, `edit`, `pull`, `doctor` (Docker, Compose
   version, ports 80/443 taken, DNS of `console.<domain>`), `console`,
   `remote-kit`. It works without systemd too (containers, WSL): then it
   runs Compose itself. Upgrade: a running envex restarts on the new
   images, settings untouched; remove stops it and keeps settings and data
   volumes; purge deletes `/etc/envex` and prints how to delete the
   volumes. Only missing images are pulled. `scripts/deb-test.sh DIR
   [DISTRO]` runs all of this on a clean distribution (a plain container
   installs, a docker:dind container is the engine; 24 checks): passed on
   Debian 13 on the VPS.
3. **Tests and release**: install, upgrade and removal on clean Debian 12/13
   and Ubuntu 22.04/24.04; a GitHub Release with the .deb (asked first).
   ✅ Tests (`scripts/deb-test.sh` on the VPS, 24 checks each), all passed:

   | Distribution | Docker and Compose | Result |
   |---|---|---|
   | Debian 13 | docker.io 26.1, docker-compose 2.26 (Debian) | passed |
   | Debian 12 | docker-ce, docker-compose-plugin 5.8 (Docker's repository; Debian's own Compose is v1, so apt refuses the package) | passed |
   | Ubuntu 24.04 | docker.io 29.1, docker-compose-v2 2.40 (Ubuntu) | passed |
   | Ubuntu 22.04 | docker.io 29.1, docker-compose-v2 2.40 (Ubuntu) | passed |

   systemd: `scripts/deb-vm-test.sh DIR` boots a Debian 13 cloud image in
   QEMU (software emulation inside a plain container, no /dev/kvm; ~1 h)
   and checks what containers can't: setup enables `envex.service`,
   `systemctl restart|stop|start`, envex back after a reboot, removal
   disables it, purge leaves no unit. Passed on the VPS (systemd 257), 24 checks
   including the upgrade through systemd after a reboot.
   ✅ Released 2026-12-11: tag `v0.18.0`, GitHub Release with
   `envex_0.18.0_all.deb` and `SHA256SUMS`, public images on ghcr.io
   (amd64 and arm64). The published package, installed from the release
   page with images pulled from ghcr.io, passed `deb-test.sh` on Debian 13.
4. ✅ **User guide (English)**: `docs/en/` (12 chapters: install, first
   route, console, route options, access control, TCP/UDP, route files,
   Connector, users, servers, Kubernetes, operations) with 15 screenshots
   in `docs/images/en/`. The demo: `deploy/docs-demo` (made-up apps under
   example.com: replicas, HTTPS, a path API with CORS and a rate limit,
   envex sign-in, basic auth, an allow-list, a route file, TCP and UDP, a
   traffic generator) plus `envex.yaml` (Pebble certificates via Envoy
   aliases). `scripts/docs-demo.sh up|tunnel|down SSH_TARGET` runs it on a
   server in its own docker:dind (release images; a local control plane
   image with `DOCS_DEMO_CONTROL_PLANE_IMAGE`); `scripts/docs-screenshots.mjs`
   (Playwright's Chromium, 1440×900, light theme, `DOCS_LANG`). Found and
   fixed on the way: `edge.udp.*` labels reported as typos; remote kits
   naming dev images (now the main server's versions).
5. ✅ **Ukrainian guide**: `docs/uk/`, the same 12 chapters, screenshots in
   `docs/images/uk/` (`DOCS_LANG=uk`; the script's button clicks match
   both languages). Console labels are quoted as the console shows them:
   about 15% of its texts (added after Phase 12) are still English until
   the final translation pass. 0.18.1 (2026-12-11) released the fixes
   found in 18.4.

### Phase 17: edge protocols (2026-12-10)

The user's choice after Phase 16: TLS passthrough (and TLSRoute), UDP
(and UDPRoute), request mirroring. Several envex replicas in Kubernetes was
explained and left for later (it matters only for multi-node production
clusters).

1. ✅ **TLS passthrough.** `TcpRoute.sni_hosts`: a route with names is
   matched by SNI (tls_inspector) and forwarded still encrypted. Routes
   with names share a port (one listener, a filter chain each, plus at
   most one catch-all); on an HTTPS entrypoint's port they join its
   listener next to the certificates' chains, so 443 serves both and
   nothing new is published. xds_server rejects a name that is both a
   certificate's and passed through there, a name twice on a port, and a
   name-less route on an HTTPS port; the compiler holds such routes back
   first (with `tls_hosts`, the names envex terminates). Labels
   `edge.tcp.<name>.sni` (port optional), route files `sni:`, the
   Connector's TCP block "TLS passthrough for"; the Routes page shows the
   names and "HTTPS port".
2. ✅ **TLSRoute** (`v1`, standard channel from Gateway API v1.5). `TLS`
   listeners in Passthrough mode on 443 (next to the HTTPS listener) or on
   a TCP-rule port; a TLSRoute becomes one TCP route per port with `sni` =
   its hostnames that match the listener's hostname (`tl-<ns>-<name>-<port>`),
   backends weighted as for TCPRoutes. `Terminate` on a TLS listener is
   `UnsupportedValue`. Status through `v1`; RBAC and chart 0.17.0; kind
   e2e checks the app's own certificate on 443 next to the HTTPS
   listener's.
3. ✅ **UDP**. `UdpRoute` in the IR (port, service, allow-list, public,
   idle timeout, servers) → one listener per port (`udp-<port>`, a UDP
   socket) with Envoy's `udp_proxy`: a session per client address and
   port, ended after the idle timeout (60 s default). UDP has no network
   filters, so the allow-list is the proxy's own routing: a match tree on
   the source IP (`xds.type.matcher.v3.IPMatcher`, which envoy-types
   doesn't generate: xds_server defines the message and adds its
   descriptor to the pool it renders with) routes only the allowed ranges,
   other datagrams match nothing and are dropped. UDP ports are separate
   from TCP ones; 51820 (the tunnel) is taken; one route per port. Labels
   `edge.udp.<name>.*` (the TCP parser with `:udp`: port, target_port,
   ipallow, network, servers, weight, idle_timeout), route files `udp:`,
   the Connector's UDP port block, `ENVEX_UDP_PORTS` (published as `/udp`
   by `scripts/compose-tcp.sh`, `Envex.UdpPorts`), the Routes page's UDP
   table. UDPRoute (`v1alpha2`, experimental) on `UDP` listeners
   (1024-65535; hostname ignored) → UDP routes `ur-<ns>-<name>-<port>`,
   backends on the Service's UDP port (a Service may have 53/TCP and
   53/UDP); chart `udp.ports` (Service ports with `protocol: UDP`), RBAC.
   VPS e2e: echo server behind envoy:15999/udp (the TCP check's port
   number), allow-list drops; kind e2e: UDPRoute from a client pod to the
   published port, then an allow-list that drops it.
4. ✅ **Request mirroring.** `Route.mirrors` (`RouteMirror`: service,
   percent) → Envoy `request_mirror_policies` (answers ignored; Host gets
   `-shadow`). Labels `edge.mirror` (`name` or `name:percent`, comma-
   separated) and `edge.mirror.percent`; a route without a host but with
   `edge.service` is a service that only receives copies (an error if
   nothing mirrors to it). Unknown or own service: warning, no copies.
   Route files: a route without `host` (its name is the service);
   HTTPRoute/GRPCRoute `RequestMirror` (`percent`, `fraction`; its
   backendRef → host-less entry `<rule>-m<i>`); Connector: the Service
   block's "copies" handle (`sourceHandle: mirror`, dashed edge) and
   `mirror_percent` → route `cx-<service>-mirror`; Import lists `mirror`
   as skipped. Per server (view.rs) mirrors to tunnelled services are
   dropped: the far end picks the service from the route's header, so a
   copy would reach the route's own service. Routes page shows copies.
   VPS e2e: a python mirror logs `<host>-shadow` while the visitor gets
   the route's 200.
5. **IN PLAN.** **Chart, kind e2e and docs.**

### Phase 16: Gateway API, part 2 (2026-12-10)

1. ✅ **CRDs at any time.** The provider lists the Gateway API kinds it
   couldn't read (no CRD: 404, no RBAC: 403) again every 30 seconds
   (`discover_ms`) and watches those it finds; a kind whose watch gets a
   404 or 403 (CRD removed) is dropped, with its routes, and looked for
   again. No restart, and no reconnect of the other watches.
2. ✅ **GRPCRoute** (gateway.networking.k8s.io/v1), through the
   HTTPRoute code (`xroute/4`): a method match is a path
   (`/service/method`: exact, a service's methods by regex, or RE2 for
   either part), header matches and header modifiers as for HTTPRoutes,
   backends with `protocol=grpc` (HTTP/2). Listeners take both kinds unless
   `allowedRoutes.kinds` says otherwise (`supportedKinds`); verdicts are
   kept apart (`grpcroutes`), so an HTTPRoute and a GRPCRoute may share a
   name. Long streams need `edge.timeout` (the route timeout ends them).
3. ✅ **TCPRoute** (v1alpha2, experimental channel). `TCP` listeners
   (ports 1024-65535, not envex's own) take TCPRoutes only. A TCPRoute's
   first rule becomes one envex TCP route per attached port
   (`tr-<ns>-<name>-<port>`): its backends' pods are TCP workloads grouped
   by the route, so they share one service, weighted like HTTPRoute
   backends (TCP labels gained `weight`). `edge.ipallow`, `edge.servers`,
   `edge.backend.tls*` annotations apply. Published ports: the chart's
   `tcp.ports` → edge Service ports and `ENVEX_TCP_PORTS`, so the usual
   rule holds (a published port needs an allow-list). Status through
   `v1alpha2`. ReferenceGrants now check the route's own kind (GRPCRoute
   and TCPRoute were checked as HTTPRoute).
4. ✅ **Connector matches.** The Path block has a Method and rows of
   header / query parameter matches (exact value, or RE2 with `.*`
   ticked); they compile to `edge.match.*` options, so the Connector, labels
   and route files share one route order. Problems (an unknown method, a
   bad header name or regex, one name matched twice) show on the block.
   Importing a route with `edge.match.*` puts them on its Path block (a
   Path block is drawn even for `/`) instead of a policy block.
5. ✅ **Chart, kind e2e, console and docs.** Chart 0.16.0 (RBAC for
   GRPCRoutes / TCPRoutes and their status, `tcp.ports`); `just k8s-e2e`
   16/16 with the experimental CRDs installed after envex; the console's
   route pills, Settings → Kubernetes counts and the Connector's locked
   blocks cover every route kind; the Path block's matches checked in a
   browser. Phase 16 is complete.

### Phase 15: Gateway API (2026-12-09)

The user's choices: every core HTTPRoute match (path, headers, query
parameters, method), status written back to the cluster (never spec), and
the standard filters mapped natively with `edge.*` annotations for what the
Gateway API doesn't have.

* **Matches everywhere** (15.1): the IR route gains `headers`, `query` and
  `method` (a value match: exact or regex). Labels, route files and
  Ingress annotations get `edge.match.method`, `edge.match.header.<name>`
  and `edge.match.query.<name>` (with `.regex`). Envoy's order follows the
  Gateway API: the path first, then a method match, more header matches,
  more query matches, then priority. Two routes conflict only when their
  matches are equal too. The route tester predicts the same order.
* **HTTPRoutes** (15.2, `Envex.Providers.Kubernetes.Gateway`, pure): Gateways
  whose GatewayClass names `envex.io/gateway-controller`
  (`ENVEX_GATEWAY_CONTROLLER`) are envex's. Listeners: HTTP on 80 and HTTPS
  on 443 (envex's entrypoints); `allowedRoutes` Same, All or a namespace
  selector. Each match of each rule of an attached HTTPRoute becomes an
  entry exactly like an Ingress path, so the Mapper, the compiler and the
  console handle both alike. Hosts are the route's hostnames intersected
  with the listener's; a host on both an HTTP and an HTTPS listener is
  served on both without the redirect. `backendRefs` are Services (another
  namespace needs a ReferenceGrant); their `weight` becomes a per-pod
  weight (1–128) so the split holds whatever the replica counts. Filters:
  header modifiers (`headers.*.add` is new: append), `RequestRedirect`
  (new `redirect.scheme|host|port|path|prefix`; a prefix redirect is a regex
  rewrite in Envoy), `URLRewrite` (`ReplaceFullPath` with Exact matches
  only), `timeouts.request`; `RequestMirror` is ignored, `ExtensionRef` and
  unknown filters hold the rule back. The Gateway API kinds are optional:
  without the CRDs (404) or the right to read them (403) envex routes
  Ingresses only.
* **Status** (15.3, `GatewayStatus`, pure): `Gateway.analyze/2` keeps a
  verdict per listener and per parentRef; the patches set `Accepted` on our
  GatewayClasses; `Accepted`, `Programmed`, `addresses` and per-listener
  conditions and `attachedRoutes` on our Gateways; one `status.parents`
  entry per parentRef to our Gateways on HTTPRoutes (`Accepted` or its
  reason, `ResolvedRefs`, `PartiallyInvalid`), leaving other controllers'
  entries alone. A merge patch with the object's resourceVersion, sent only
  when the status differs; conditions keep their `lastTransitionTime`, so
  our own write's watch event changes nothing. HTTPS listeners serve their
  first `certificateRefs` Secret for the hosts of attached routes (with
  `ENVEX_INGRESS_SECRETS`); otherwise ACME, with `ResolvedRefs=False`
  saying so (unlike the spec, the listener keeps serving). A Secret's
  wildcard certificate now serves wildcard hosts.
* **Chart and e2e** (15.4): `gatewayAPI` values, RBAC to read the kinds and
  patch only their status, the GatewayClass when the CRDs exist. The kind
  e2e installs Gateway API v1.5.0 and checks an HTTPRoute end to end,
  verified HTTPS from a listener's Secret, and the status. It found that
  certificate files weren't readable by Envoy in the chart (its certs
  subPath isn't setgid): `ENVEX_CERTS_GID` gives them Envoy's group.
* **Console** (15.5): an HTTPRoute's routes carry a pill naming it;
  Settings → Kubernetes counts Gateways and attached HTTPRoutes or says the
  Gateway API isn't there; the route tester takes a method and request
  headers (it sends only GET, HEAD and OPTIONS through Envoy; other methods
  are predicted only).

Not done: TLS passthrough, TCPRoute, GRPCRoute, RequestMirror, backendRef
filters; CRDs installed after envex started needed a restart (Phase 16.1).

### Phase 14: Kubernetes (2026-12-08)

The user's choices: envex as the ingress of a cluster (plus a Helm chart to
install it there); routes from standard Ingresses with `edge.*` annotations
(Gateway API later); kind locally and k3s on the test server; the console's
existing pages show Kubernetes as one more source, read-only.

* **Provider** (14.1, `Envex.Providers.Kubernetes`, on with
  `ENVEX_KUBERNETES=true`): lists Ingresses, Services and EndpointSlices,
  then watches each from the listed resource version (a watch the server
  ends is reopened; an error or 410 starts over with a new listing). It
  connects with the pod's service account in the cluster, or a kubeconfig
  (`ENVEX_KUBECONFIG`: token or client certificate; exec plugins are not
  supported). It never writes to the cluster. When the cluster can't be
  reached it keeps the last routes and shows an error, without holding back
  the other providers.
* **Mapping** (`Envex.Providers.Kubernetes.Mapper`, pure): every path of an
  Ingress of the class `envex` (`ENVEX_INGRESS_CLASS`; also the old
  `kubernetes.io/ingress.class` annotation) becomes a label route; every
  ready address of the backend Service's EndpointSlices becomes a workload
  on the pseudo-network `k8s` (pod IPs) carrying the routes to it. So the
  compiler handles Ingresses exactly like labelled containers. `edge.*`
  annotations on the Service, then the Ingress, are route options; host,
  path, port and service come only from the Ingress. Hosts listed in
  `spec.tls` get `tls=true` (ACME). Terminating but serving addresses drain;
  unready ones are withheld. `ENVEX_DOCKER=false` turns the Docker provider
  off (a cluster has no Docker socket).
* **Ingress details** (14.2): a rule without a host and `spec.defaultBackend`
  use the catch-all host `*` (also allowed as `edge.host`), which Envoy
  serves for hosts no other route names; unlike Kubernetes, a known host
  with no matching path still answers 404 instead of the default backend.
  A `Prefix` path `/foo` becomes an exact route `/foo` plus a prefix route
  `/foo/`, so it matches whole path elements (never `/foobar`);
  `ImplementationSpecific` stays a plain string prefix.
  `ENVEX_INGRESS_SECRETS=true` watches Secrets of type `kubernetes.io/tls`
  and serves the certificates Ingresses name for their `tls` hosts
  (`Envex.Providers.Kubernetes.Certs`: written under `<certs>/.k8s/` like
  ACME versions, which ACME then leaves alone); without it those hosts get
  ACME certificates. `ENVEX_INGRESS_ADDRESS` (IPs or host names) is written
  into each Ingress's `status.loadBalancer`, the only write to the cluster.
* **Helm chart** (14.3, `deploy/helm/envex`): one pod with the control
  plane, the xDS server and Envoy over localhost (`Recreate`: the data
  volume is ReadWriteOnce), sharing one volume for data and certificates
  (`fsGroup: 101`, Envoy's group). Envoy's bootstrap is
  `deploy/envoy/envoy.yaml` (a symlink) with the xDS address and the admin
  port moved to `127.0.0.1`. The console listens on localhost too
  (`ENVEX_LISTEN=loopback`), so other pods reach only Envoy; `kubectl
  port-forward` still opens it. `console.public` adds a Service and an
  Ingress for `console.<domain>` and requires a sign-in. RBAC: get, list and
  watch Ingresses, IngressClasses, Services and EndpointSlices; Secrets only
  with `tls.secrets`, `ingresses/status` patch only with `ingressAddress`.
  `ingressClass.default` makes envex the default class (Ingresses without a
  class: `ENVEX_INGRESS_DEFAULT`). `scripts/k8s-e2e.sh` (`just k8s-e2e`):
  kind, the chart, the example app, and real requests through Envoy
  (annotations, replicas, Prefix paths, status, RBAC, closed ports, pod
  replacement).
* **Console** (14.4): Kubernetes is one more source on the existing pages.
  Routes carry a pill with their Ingress (`namespace/name`, from the
  provider's route → Ingress map); the Overview counts Kubernetes pods
  apart from containers; Settings has a Kubernetes group (the `ENVEX_*`
  settings, plus the live connection: API server, Ingresses of the class,
  pods receiving traffic, or the error). The Connector shows these routes
  as locked blocks without Import: they stay the cluster's. Disabling a
  route works as for any other (envex-side only, nothing is written).
* **Guide** (14.5): [KUBERNETES.md](KUBERNETES.md) (install, values, how an
  Ingress becomes routes, access, testing). The planned k3s test on the test
  server was skipped at the user's choice; Gateway API and published images
  are left for later.

### Phase 13: users & OIDC (2026-12-07)

The user's choices: three roles, local users plus OIDC, the OIDC role from
the IdP's groups claim, and app sign-in for every user with per-route group
limits.

* **Roles** (`Envex.Auth.Role`, `Envex.Auth.can?/2`): `viewer` sees
  everything and changes nothing; `operator` also changes routing (the
  Connector, disabling routes, Docker actions); `admin` also manages access
  and servers (users, API tokens, remote servers).
* **Local users** (`Envex.Users`, 13.1): created by admins on Settings →
  Users, stored in `envex_data/users.json` (0600) with PBKDF2 hashes like the
  admin's. Each has an `epoch` that changes with its password, role or
  status; sessions and app sign-in cookies carry it, so such a change signs
  the user out everywhere, open LiveViews included (they re-check on every
  `{:users, _}` broadcast). The last enabled admin can't be demoted,
  disabled or deleted unless the `.env` admin exists.
* **Role checks** (13.2): one `handle_event` hook (`EnvexWeb.Auth.authorize/3`)
  checks every LiveView event. A view lists the events that need more than
  viewing in `permission/1` (Connector: draft, apply, import, restore,
  Docker actions and logs; Routes: disable; Servers and Settings → Users /
  API tokens: admin). A refused event gets an error flash and
  `%{error: …}` as its reply, so the Connector's awaited calls end too.
  Pages hide what the role can't use (`@can.operate`, `@can.administer`);
  for viewers the Connector opens read-only (no palette, dragging,
  connecting, saving or Apply; the inspector's fields are disabled). The
  server kit download (it holds a private key) is admin-only. `/api/v1` is
  read-only and open to every role.
* **Single sign-on** (13.3, `Envex.OIDC`): OpenID Connect authorization
  code flow with PKCE (S256), `state` and `nonce`; a confidential client
  (`client_secret_basic`). Discovery and JWKS are cached for an hour (an
  unknown `kid` refetches the keys). The ID token must be signed with an
  asymmetric algorithm (never HS*) and match issuer, audience/azp, expiry
  and nonce; groups come from the ID token or userinfo (same `sub`).
  `ENVEX_OIDC_ROLES` (`group=role,…`) gives the highest role of the user's
  groups; a user in none is refused. Nothing is stored: the session (and
  the app sign-in cookie, which now carries the session values) holds name
  and groups, and the role is worked out again on every check, so a
  mapping change applies at once. SSO sessions last 12 h, because removing
  a user at the IdP can't reach envex. The login page shows "Sign in with
  …", and hides the password form when no password account exists.
  `just sso-demo` adds an OIDC provider with an `envex` client to the
  Authelia demo; e2e signs in through it with curl.
* **App sign-in for users** (13.4): every console account opens
  `edge.signin=envex` apps. `signin.groups` / `signin.users` limit a route;
  the compiler puts them in that route's check URL
  (`/signin/check?groups=…&users=…`, per-route Lua filter context), so the
  check needs no route lookup and works the same for every server. A
  signed-in visitor outside the limits gets `403`. Apps receive
  `remote-groups` (SSO users) next to `remote-user`; Envoy drops both
  from the visitor's request.
* **The `.env` admin** stays as the break-glass account: always an admin,
  managed only on the server (`just admin-password`). Sign-in is on when it,
  any user or single sign-on exists; with neither, the console is loopback-only as before.

### Phase 12: console languages (2026-12-06)

The console speaks 22 languages: English (the source), Ukrainian, German, French, Spanish, Italian, Polish, Romanian, Turkish, Finnish, Danish, Latvian, Yiddish, Swedish, Norwegian Bokmål, Arabic, Simplified Chinese, Japanese, Hindi, Bengali, Urdu, Indonesian. The list, with each language's own name, writing direction and a beta mark (Bengali, Urdu, Yiddish: fewer native references), is `Envex.Locales`.

What is translated: everything the console says. What is not: label names (`edge.*`), Envoy terms (cluster, listener, xDS), names of containers, hosts and routes, logs, the API and scripts. They must match what operators type and what Envoy's documentation says.

How it works:
- **Gettext** (`EnvexWeb.Gettext`, files in `control_plane/priv/gettext/<locale>/LC_MESSAGES/`). The English text in the code is the message id, so a missing translation shows English, never a blank. `EnvexWeb.Gettext.Plural` adds Yiddish to Gettext's plural rules.
- **Choosing the language** (`EnvexWeb.Locale`): the `envex_locale` cookie, set by the Language setting on Settings (app.js writes it and reloads the page), else the browser's `Accept-Language` (by quality; a region falls back to its language; Chinese is Simplified unless Traditional is asked; Norwegian is Bokmål), else English. The plug sets the locale for the request and puts it in the session; LiveViews read it there (`on_mount`). A cookie rather than localStorage, so even the first HTML is in the right language. `<html lang>` follows.
- **Messages from the domain** (`EnvexWeb.DomainText`, Gettext domain `domain`): diagnostics, timeline entries, policy summaries, certificate states, tester and Docker results are built in English by the domain code and stay English in logs, the API and tests. The console translates them when it shows them, with `dt/1`: every English message envex produces is declared once as a template (`%{name}` placeholders, plurals with `%{count}`), and a shown message is matched against those templates (most specific first, a cheap literal pre-check, compiled once per code version). Captured values are translated in turn when they are messages themselves (to 4 levels). Text made of several messages is split on lines, `"; "`, `" · "`, a routing change summary (`+2 routes, −1 service`) and `"prefix: rest"`. Anything that matches no template is shown in English, never broken. A new message in the domain code needs a template there, then `gettext.extract --merge` and its translations; a test checks every template in every language.
- **Islands** (React/TS, `assets/ts/i18n.ts`): the LiveView renders an island's strings with Gettext and hands them over as JSON in `data-t` (English msgid → translation, placeholders kept as `%{name}`); the island shows them with `t(msgid, vars)`, English when a key is missing. The topology diagram uses it; the Connector follows in 12.4.
- **Checks**: `mix precommit` fails when the `.pot`/`.po` files are out of date with the code (`gettext.extract --check-up-to-date`), and a test fails while any language has a fuzzy message (completeness: `mix test --only translations`). References carry file names only, so moving code doesn't churn every file.

After changing texts: `mix gettext.update` (extract and merge, never fuzzy guesses: Gettext would show those as translations). New texts are written in English and stay English (empty `msgstr`) until a translation pass; `mix test --only translations` lists what is left.

Steps: 12.1 setup, Language setting, layout and navigation ✅ · 12.2 pages and the sign-in page ✅ · 12.3 help texts and diagnostics, translated when shown (`EnvexWeb.DomainText`; logs and the API stay English) ✅ · 12.4 React islands (a dictionary from the same files) · 12.5 right to left (`dir="rtl"`, logical CSS) and font stacks · 12.6 all translations reviewed, plus overflow checks in a long (German, Finnish) and a short (Chinese, Japanese) language.

### Phase 11: multiple servers (2026-12-06)

One envex (console + control plane + xds_server) on the main server;
more servers run an Envoy (and, from 11.3, a small agent) and connect to it.

1. ✅ **Servers and groups.** An Envoy's server is its `node.cluster`
   (`ENVEX_SERVER`, default `main`). Routes and TCP routes may name servers
   (`edge.servers`, route files `servers:`, a Connector field); none = all.
   xds_server translates one view per named server (its routes plus the
   unscoped ones) and one for everyone else; each ADS stream gets its
   node's view. The same host on disjoint servers is not a conflict. The
   last applied IR is kept on disk (`ENVEX_STATE_DIR`, 0600, it holds
   certificate keys) and served at once after a restart.
2. ✅ **Secured link**: xds_server serves ADS, telemetry and basic-auth
   checks on `ENVEX_REMOTE_PORT` (18443) with mutual TLS. envex keeps its
   own CA (data volume); `scripts/remote-kit.sh NAME` issues a server's
   certificate and writes its kit (Envoy bootstrap, compose, install.sh).
   The TLS material and the allowed certificates (by SHA-256) travel in the
   IR (`Snapshot.remote`), so they persist and change like any config; the
   port stays closed until a server exists. A certificate is valid only for
   its own server (node.cluster must match, else refused), and revoking
   (`Envex.Remote.revoke/1`) ends that Envoy's stream at once.
3. ✅ **Agent**: `envex-xds agent` (the xds_server image) runs on each
   remote server with a read-only socket proxy. It polls the running
   containers (every 2 s) and reports them over the mutual-TLS link
   (`Agent.Report`, remote port only) on change and every 30 s; only what
   routing needs, never environment variables. The server is the
   certificate's, never the message's. xds_server keeps the last report per
   server (`ListAgentReports`) and emits `agent_report` events;
   `Envex.Providers.Remote` maps them with the Docker mapper into workloads
   with `server` set: their routes are served by that server only, and
   their services are prefixed `<server>--`, so same-named apps on two
   servers never merge. Revoked servers' reports are ignored.
4. ✅ **Servers page** (`/servers`): one card per server (this one, every
   server with a certificate, any other an Envoy announces or a route
   names): status (connected, applying, config rejected, no Envoy, no
   certificate), its Envoys and their xDS state, routes served (and only
   there), the agent's last report, the certificate. "Add a server" issues
   the certificate and offers the kit as a one-time .tar.gz download (kept
   0600 in the data volume, deleted on download or after 15 minutes);
   Revoke asks first. Not yet: Envoy admin views for remote servers (their
   admin port stays inside the container; stats and traffic do arrive).
5. ✅ **One site on several servers**:
   - (b) The same host on several servers: a route naming servers wins
     there over a route for every server, so each server serves the site
     from its own copy (point DNS at all of them). Remote Envoys get
     certificate contents over their mutual-TLS link; Wasm routes go only
     to servers that have the module.
   - (a) WireGuard tunnel (`ENVEX_TUNNEL_PORT`, UDP): a sidecar
     (`envex/tunnel`) in each Envoy's network namespace; main is
     10.89.0.1 and links to every remote server, remote servers to main.
     xds_server's per-server views (`xds/view.rs`): an Envoy gets only
     backends on its own host; other hosts' are one endpoint each (that
     server's tunnel listener, port 15080) at priority 1, so a server's
     own copy always comes first. The tunnel listener accepts peers only,
     picks the service from `x-envex-service`, forwards to local backends
     only (no loops), and only for services of routes the peer serves.
     A remote container's route may name more servers
     (`edge.servers=eu-2,main`): main then serves it through the tunnel.
     Not over the tunnel: TCP routes; remote ↔ remote.

TCP ports stay unique across all servers for now. Keys are PKCS#8 (Envoy
refuses SEC1 "EC PRIVATE KEY" files); Envoy's image runs as uid 101, which
must own the kit's key (install.sh does it).

### Phase 10: composable routes (many sites on one VPS)

The scenario the user described: many app stacks on one VPS, combined
per host and path, some reaching other servers, some through middleware,
all managed from the console.

| # | Request | Goes to | Status |
|---|---|---|---|
| 1 | `domain1.name` | Nginx1 + PHP (+ MySQL1/DB1 inside the stack) | works (labels) |
| 2 | `domain1.name/route1` | Phoenix LiveView | works (longest prefix wins; WebSockets on) |
| 3 | `domain2.name` | Go HTTP server | works |
| 4 | `domain3.name` | Nginx2 + Python (+ PostgreSQL1) | works |
| 5 | `domain3.name/anower` | VPS2 `https://domain11.name/route123` | route file + https backend + `backend.host` work; **missing: rewrite `/anower` → `/route123`** |
| 6 | `domain1.name/special_sql` | Nginx1 + PHP using MySQL2 on VPS3 | HTTP part works (route + request header naming the DB); **missing: a TCP route for PHP → VPS3:3306** |
| 7 | `domain1.name/wasm` | Envoy Wasm middleware, then an app | **missing: Wasm middleware** (Envoy image has the V8 runtime) |
| 8 | `domain1.name/special_db` | middleware changes parameters → Nginx1 + PHP (reads them) → DB2 | fixed values work (`headers.request.set`); **dynamic changes need #7** |

Databases inside a stack stay that stack's business (Docker networks);
envex routes HTTP, and TCP only where traffic crosses servers.

Plan (started 2026-12-05; the user: "a very important phase"). Every step
works the same three ways (labels, route files, Connector blocks), compiles
into the IR, is validated by xds_server, and ships with unit, golden and
e2e tests, a deploy and a VPS check.

1. ✅ **Path rewrite** (case 5): `backend.path` replaces the matched prefix:
   `path=/anower` + `backend.path=/route123` sends `/anower/x` to
   `/route123/x` (Envoy `prefix_rewrite`; `regex_rewrite` for regex paths).
   `strip_prefix` is the special case `backend.path=/`. Connector: a
   "Rewrite to" field on the Path block.
2. ✅ **Redirects** (www → apex and the like): `redirect=https://example.com`
   answers with a redirect instead of proxying (Envoy `RedirectAction`):
   scheme, host and port from the URL, path kept unless the URL has one,
   `redirect.code` 301/302/307/308 (default 308), query kept. A redirect
   route needs no backend. Connector: a **Redirect** block (a domain or
   path connects to it, nothing after it); the www → apex template.
3. ✅ **Request transforms** (cases 6, 8): header values may use request
   variables, translated to Envoy formatters, with every other `%`
   escaped: `{client_ip}`, `{host}`, `{path}`, `{method}`,
   `{header:x-name}`, `{query:name}`. Query parameters set/removed per
   route (`query.set.<name>`, `query.remove`; Envoy `header_mutation`).
   Connector: a **Transform** block.
4. ✅ **TCP routes** (case 6, a database on another server; published
   ports are a list of ports and ranges, `ENVEX_TCP_PORTS`, user decision): Envoy listens on
   a port and forwards to `host:port` (`tcp_proxy`), with TLS to the
   backend and an IP allow-list. Internal by default: reachable on
   `envex_edge` as `envoy:<port>`, never published; publishing a port on
   the host is a separate, explicit setting (decided with the user in that
   step). Labels: `edge.tcp.<name>.port` etc.; route files: `tcp:`;
   Connector: a **TCP port** block wired to a container or external.
5. ✅ **Lua middleware** (case 8, small changes): named middleware, defined
   in route files or the Connector (code in labels is unreadable; labels
   reference by name: `edge.middlewares=a,b`), run in order. Compiled
   into one per-route Lua script (`LuaPerRoute.source_code`) that calls
   each middleware's `on_request`/`on_response` in turn; an error answers
   503 (fail-closed) unless the middleware says `fail_open`.
6. ✅ **Wasm middleware** (cases 7, 8; Envoy's Wasm filter has no per-route
   config, so each of 4 slots is a composite filter behind a matcher that a
   route fills with "run this plugin"; a plugin Envoy refuses is
   quarantined so the refused update never freezes routing): modules in `deploy/wasm/*.wasm`
   (read-only in Envoy) or an https URL pinned by sha256; one Wasm filter
   per module, off by default, turned on per route, with per-route JSON
   config in route metadata. Fail-closed by default. The console shows
   whether each module loaded on each Envoy. Needs a small sample module
   (Rust, proxy-wasm) to prove the path; details researched in that step.

### Phase 6: HTTPS

* **Issuance** (`Envex.Certs`, `Envex.Acme`, `Envex.Certs.Issuer`): a small
  RFC 8555 client (JOSE-signed requests over Req). One host at a time, in a
  supervised task. The `Envex.Certs` process holds state in a protected ETS
  table that the Planner reads at compile time, so a compile never waits on
  an issuance in progress. Hosts that want TLS come back from the compiler
  (`plan.tls_hosts`).
* **Challenges in the IR**: `Snapshot.challenges` become direct-response
  routes on the HTTP listeners. The console is never exposed to the internet
  to answer them. Before asking the CA, envex fetches the answer through
  Envoy (self-check).
* **Delivery**: certificates are files on the `envex_certs` volume (same path
  in both containers, read-only in Envoy). The volume root is setgid to
  Envoy's group (101): keys are 0640, readable by Envoy and nobody else; the
  ACME account key is 0600. The IR carries file paths; xds_server emits one
  SDS `Secret` per host and a TLS listener with one filter chain per
  certificate (SNI match, ALPN h2 + http/1.1). Each issuance writes a new
  directory, so a renewal changes the secret only (tested: listener, route
  and cluster versions stay the same). The HTTPS listener opens once the
  first certificate exists.
* **Safety**: no redirect until all of a route's hosts have certificates;
  each certificate records the ACME directory that issued it, so switching
  staging → production replaces them automatically.
* **Testing**: `just pebble-up` + `just e2e-tls` issue a real certificate
  from Pebble (Let's Encrypt's test CA), validated through Envoy, then check
  HTTPS, the redirect, ALPN h2, unknown SNI and that no key appears in
  Envoy's config dump. On the VPS the same script runs against Let's Encrypt
  staging, then production.

### Phase 6: console access

* **One admin** (`Envex.Auth`): `ENVEX_ADMIN_USER` + `ENVEX_ADMIN_PASSWORD_HASH`
  (PBKDF2-SHA256, 600k iterations, via `:crypto`; format
  `pbkdf2-sha256:<iter>:<salt>:<hash>`, `:` because Compose interpolates `$`).
  `just admin-password` (or `admin-password-vps`) prompts without echo,
  hashes inside the running release, writes `.env`, restarts the control plane.
* **Sessions**: signed + encrypted cookie (7 days), fresh session id at
  sign-in, a version derived from the hash (a new password signs everyone
  out), a per-session LiveView socket id (sign-out closes open LiveViews).
  LiveViews re-check the session on every (re)connect.
* **Throttling**: 5 failures per client per 10 min, 50 overall. The client is
  the address Envoy appends to x-forwarded-for (unforgeable with
  `use_remote_address`).
* **No password = not public**: requests that came through a proxy get 403.
  Publishing the route can't expose an open console by mistake.
* **Public route by labels**: the control_plane container carries `edge.*`
  labels (`console.<domain>`, `edge.tls=true`, mesh network), enabled by
  `ENVEX_CONSOLE_PUBLIC=true`: envex routes and certifies its own console.
  Phoenix `force_ssl` (trusting the x-forwarded-proto Envoy sets) adds HSTS.
* Envoy now enables WebSocket upgrades on every listener (LiveView, and any app).
* **API tokens** (`Envex.Tokens`): read-only `/api/v1` access for scripts
  and monitoring, `Authorization: Bearer envex_<id>_<secret>`. Created and
  revoked on Settings → API tokens; the token is shown once. Only SHA-256 of
  the 256-bit secret is stored, in `envex_data` (`/var/lib/envex/data`,
  0700, control plane only). Works in both auth modes and through Envoy.
* **`GET /healthz`**: no sign-in, one word (`ok` / `degraded` 200,
  `error` 503), no details, for uptime monitors.

### Phase 6: telemetry pushed by Envoy (no admin polling)

```
Envoy ──gRPC access logs (HCM, 1 s buffer)──▶ xds_server ──TrafficTick (1/s)──▶ Bridge ─▶ Envex.Telemetry ─▶ console
      ──metrics_service stats sink (5 s)────▶            ──EnvoyStats (5 s)──▶
```

* Both streams go to `xds_cluster` (port 18000, beside ADS). Envoy never
  blocks traffic on them; if xds_server is away it drops the entries.
* **xds_server** (`telemetry/`) sums requests per (node, route, service)
  into one-second windows: count, status classes, a latency histogram
  (bounds in the message), bytes. Up to 100 requests per window go out as
  samples (path without query string). Twin routes (`…/idempotent`) are
  folded into their route. Stats keep server state/uptime/memory and
  per-cluster membership gauges.
* **Envex.Telemetry** keeps 120 s of seconds and the last 500 samples, in
  memory only. Once a second (while there is traffic, plus one final zero)
  it computes rate, 5xx share, p50/p95 and a 60-point series for all, per
  route, per service and per route→service link, and broadcasts it.
  The console assigns it without rebuilding its state; streamed rows
  update in place; the topology island gets `topology:traffic`
  (edges only, no re-layout).
* **Liveness** comes from the pushed stats (stale after 15 s). The stats
  sink has no per-endpoint health (not even with `per_endpoint_stats`), so
  `Envex.EnvoyAdmin` reads `/clusters` *only when* the pushed cluster
  gauges change or an Envoy ACKs CDS/EDS. No timer.
* UI: Overview → Traffic panel, live figures on Routes and Services,
  `/requests` (live log: filter, pause), weighted/red topology links.
  API: `GET /api/v1/traffic`.

### Phase 5: the console

One read model, `Envex.Console`, backs every page and `/api/v1`, so the UI
and the API never disagree. `state/0` gathers process state, and does so
safely when a process is down. Every other function is pure.

| Page | Answers |
|---|---|
| Overview | Is everything in sync? KPIs, topology, per-Envoy xDS sync per type, problems, recent activity |
| Routes | What does each host/path go to, and is anything serving it? (filterable, sticky-header table) |
| Services | Each endpoint as Docker sees it *and* as each Envoy sees it (`/clusters`: health, requests, connections). Containers that asked for traffic but aren't routed, with the reason. |
| Proxies | Per Envoy: accepted/pending/rejected version per xDS type, the NACK error, admin `/server_info` |
| Timeline | Plans (with a per-resource change list), pushes, ACK/NACK, connects, all in one log |
| Inspector | IR per generation diffed against the previous one. Rendered Envoy resources. **Intended vs running**: xds_server's rendering diffed against Envoy's `config_dump` per resource. Both sides are normalized (proto defaults, int64-as-string), so only real drift shows. |
| Route tester | Predicted route, virtual host and upstream path, for a method and request headers, then a real GET, HEAD or OPTIONS through Envoy (other methods predicted only) |

Live updates: an `on_mount` hook subscribes every page to Planner, Bridge,
History, EnvoyAdmin and Store, and merges bursts (a push plus N ACKs) into one
refresh every 150 ms. The Envoy admin API is polled every 5 s through an
allowlist of read-only paths.

Resolved in Phase 6: the scaling test used to see **one 503 in ~4,800
requests**. Envoy's counters showed the cause
(`upstream_cx_destroy_remote_with_active_rq`): a replica exiting on SIGTERM
closed a pooled keep-alive connection that had a request in flight. Each
route now has an idempotent twin (`:method` GET/HEAD/OPTIONS) that also
retries on `reset`. Other methods keep the safe retries only, because the
request may already have had an effect. `just e2e` checks it
deterministically with a replica that drops every connection mid-request:
GETs 30/30 OK, POSTs not replayed.

Access: port 4000 is published on 127.0.0.1 only (SSH tunnel:
`ssh -L 4000:127.0.0.1:4000 host`). Phase 6 adds the public route; see
"Console access" below.

---

### Phase 4 results (measured with `just e2e` on Docker 29 / Envoy 1.40)

| Scenario | Result |
|---|---|
| `docker run` with labels → routable | ~200–400 ms, including container start |
| `docker stop` → unrouted | ~15 ms (drain and remove skip the debounce) |
| Scale 2→4→2 twice under sequential load | 800/800 × 200, slowest request < 25 ms |
| xds_server restart | Envoy keeps serving. The new instance is gated until Elixir re-applies (~130 ms), and Envoy sees identical content-hash versions, so nothing reloads. |
| control_plane restart | Envoy keeps serving. Docker is re-listed, and the same fingerprint means no change is pushed. |

What made the difference, found by measuring:
- **Urgent path.** Drains and removals compile at once. Debouncing them sent requests to containers that had already exited.
- **Safe retries** on every virtual host (`connect-failure,refused-stream,reset-before-request`, on a different host), plus a **1 s connect timeout**: a stopped container's IP doesn't answer, so a connect to it hangs until the timeout.
- **Prompt stream shutdown** in xds_server. Graceful shutdown waited 10 s on never-ending ADS streams, and Envoy's reconnect backoff grew to 30 s. Now streams end with UNAVAILABLE immediately, and the bootstrap caps Envoy's xDS backoff at 5 s.

## 9. Decision log

| ID | Decision | Status |
|---|---|---|
| D1 | Option A: separate Rust process, gRPC bridge | accepted |
| D2 | Bridge carries a domain IR (`envex.control.v1alpha1`), not Envoy resources | accepted |
| D3 | Per-type content-hash versions (blake3); Elixir `generation` is for humans/UI only | accepted |
| D4 | SotW ADS first; cache designed so Delta is additive | accepted |
| D5 | No database in v1: state is derived from providers. SQLite is added only when UI-managed routes / audit log arrive | accepted |
| D6 | UI: LiveView + TS islands + versioned JSON API | accepted (2026-12-05) |
| D7 | Label prefix `edge.` (configurable), simple + named-route forms (see LABELS.md) | proposed |
| D8 | Elixir Docker client: Req over the unix socket (`unix_socket:` option), no third-party Docker lib | accepted |
| D9 | Bridge transport: TCP loopback by default (compose: internal network), UDS optional | accepted. elixir-grpc 1.1 supports `unix:` targets, with the Mint adapter |
| D10 | Not-ready containers are withheld from EDS, not sent as UNHEALTHY (panic mode would route to them) | accepted |
| D11 | Drain and remove events bypass the debounce; additions are batched | accepted |
| D12 | React islands where interaction is rich (React Flow topology, shadcn/ui), lazy-loaded; LiveView stays the shell. Dependency-free classic renderer kept as runtime fallback; `v0.5.0-lite` tag as full downgrade | accepted (2026-12-05) |
| D13 | All settings on a dedicated `/settings` page, generated from one schema (`Envex.Settings`); no in-place switchers | accepted (2026-12-05) |
| D14 | Certificates via our own ACME client (HTTP-01 answered by Envoy direct responses from the IR), delivered as files + SDS. No certbot/lego sidecar, no wildcard (no DNS API) | accepted (2026-12-05) |
| D15 | Console auth: one admin, PBKDF2 hash in env, cookie sessions; no password ⇒ proxied requests refused; public route via the console's own `edge.*` labels. OIDC later if needed | accepted (2026-12-05) |
| D16 | API tokens: read-only bearer tokens managed in Settings, SHA-256 at rest in a private volume; `/healthz` public but detail-free | accepted (2026-12-05) |
| D17 | Telemetry is pushed: gRPC access logs + metrics_service sink to xds_server, aggregated per second there; admin API read only on change; request samples in memory only, no query strings | accepted (2026-12-05) |
| D18 | Route policies: named (`edge.policy.<name>.*`, attached by `edge.policies`) + inline options, labels are the only source; resolved in Elixir into one effective `RoutePolicy` per IR route; a route whose policy can't be resolved is held back (fail-closed). Envoy: one fixed HTTP filter chain on every listener (CORS → RBAC → local rate limit → compressor (disabled) → router), enabled per route via `typed_per_filter_config`, so policy changes touch only RDS. Resource versions hash a canonical (JSON) form because protobuf maps encode in random order | accepted (2026-12-05) |
| D19 | Basic auth via Envoy ext_authz (gRPC) answered by xds_server, not Envoy's basic_auth filter (unsalted SHA-1 only): bcrypt/argon2id hashes in labels, success cache (keyed hash, 5 min), at most 4 parallel verifications, fail-closed (503) when xds_server is unreachable. xds_server stops within 0.5s of SIGTERM and Envoy re-resolves it every second, so a restart costs auth routes about a second | accepted (2026-12-05) |
| D20 | Forward auth by an Envoy Lua filter (Traefik ForwardAuth semantics: any 2xx allows, other answers returned as-is, X-Forwarded-* sent), not ext_authz HTTP (200-only, no original method/URI) and not xds_server (it would have to join `envex_edge`, exposing ADS and the control API to app containers). One DNS cluster per auth origin, TLS verified for https. Settings per route in `LuaPerRoute.filter_context`; fail-closed (503) on any error | accepted (2026-12-05) |
| D21 | envex sign-in for apps = forward auth (D20) to the control plane's `/signin/check` over envex_mesh, with a signed cookie (Phoenix.Token, bound to the admin password) set for the whole domain at console sign-in. Because every app on the domain receives that cookie, Envoy strips it from all requests after auth (an always-on Lua filter); otherwise any app could replay it. One admin account until users/OIDC exist | accepted (2026-12-05) |
| D22 | Route files (`Envex.Providers.File`): YAML in one directory, keys = label names without the prefix, so each backend becomes a `Workload` on the pseudo-network `file` and the compiler, policies and console need no special case. Polling (2 s) instead of inotify (unreliable on bind mounts). Host names resolved in the control plane (re-resolved every 30 s, last addresses kept on failure) so the IR keeps IP endpoints. File-level problems are provider diagnostics kept in the Store. Read-only: still no editing in the console | accepted (2026-12-05) |
| D23 | HTTPS to backends is a per-service `UpstreamTls` (SNI = verified DNS SAN, public CA bundle of the Envoy image), or explicitly `insecure` for self-signed backends; a container IP never matches a certificate, so neither set is an error, not a silent downgrade. `backend.host` rewrites the Host header (external services). For both containers and route files | accepted (2026-12-05) |
| D24 | Users without a database: `users.json` next to `tokens.json`, PBKDF2 like the `.env` admin, a per-user epoch in every session and app cookie (a change signs that user out everywhere). Three roles (viewer < operator < admin); the `.env` admin stays as break-glass. OIDC adds users whose role comes from the IdP groups at each sign-in (not stored) | accepted (2026-12-07) |
| D25 | Gateway API: envex writes status only, never spec; the HTTPRoute's spec owns host, path, matches, backends, redirects and rewrites (annotations for them are ignored with a warning); one route per match per host mode, so HTTPRoutes reuse the Ingress path through the Mapper and compiler | accepted (2026-12-09) |

---

## 10. Testing strategy

- **Rust translate**: golden files (IR JSON → Envoy JSON), plus `envoy --mode validate` on a rendered bootstrap with static resources, in CI.
- **Rust xDS**: in-process tonic client tests for the ACK/NACK/nonce state machine, stale nonce, reconnect, warm-up gate.
- **Elixir**: unit and property tests (StreamData) for label parsing and the compiler's determinism (same input in any order → same IR and hash). `Req.Test` stubs for Docker.
- **E2E** (`just e2e`): compose up → scale whoami to 3 → assert round-robin → stop one → assert no 5xx → push a bad IR → assert a NACK is visible.
