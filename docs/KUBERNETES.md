# envex in Kubernetes

envex can be the ingress controller of a cluster. Ingresses with
`ingressClassName: envex` are routed to their pods by Envoy, with the same
`edge.*` options containers get from labels ([LABELS.md](LABELS.md)). envex
reads the cluster and never changes your objects.

## Install

The chart is `deploy/helm/envex`. By default it runs the release images
for its `appVersion` (`ghcr.io/abitcipher/envex-control-plane` and
`envex-xds-server`, amd64 and arm64). To run images built from a checkout
instead:

```sh
docker build -t envex/control_plane:dev control_plane
docker build -f xds_server/Dockerfile -t envex/xds_server:dev .

# kind
kind load docker-image envex/control_plane:dev envex/xds_server:dev
# k3s (on the node)
docker save envex/control_plane:dev envex/xds_server:dev | k3s ctr images import -
# then add to helm install:
#   --set images.controlPlane.repository=envex/control_plane --set images.controlPlane.tag=dev
#   --set images.xdsServer.repository=envex/xds_server --set images.xdsServer.tag=dev
```

Then install it:

```sh
helm install envex deploy/helm/envex -n envex --create-namespace \
  --set domain=example.com
kubectl -n envex get service envex-edge      # where traffic enters
```

Everything runs in one pod: the control plane (console), the xDS server and
Envoy, talking over localhost. Other pods can reach only Envoy (8080/8443).

### Values worth knowing

| Value | Default | What it does |
|---|---|---|
| `domain` | `localhost` | The console is `console.<domain>`; app sign-in sends visitors there. |
| `service.type` | `LoadBalancer` | Envoy's entry on 80/443. Works on clouds and k3s (ServiceLB). Use `NodePort` or `hostPorts: true` elsewhere. |
| `service.externalTrafficPolicy` | `Local` | Keeps the visitor's address, which IP allow-lists and rate limits need. |
| `hostPorts` | `false` | Bind 80/443 on the node itself (bare metal without a load balancer). |
| `tcp.ports` | `[]` | TCP ports the edge Service publishes for TCPRoutes (they become `ENVEX_TCP_PORTS`). |
| `udp.ports` | `[]` | UDP ports the edge Service publishes for UDPRoutes (they become `ENVEX_UDP_PORTS`). |
| `ingressClass.name` | `envex` | The class envex routes. |
| `ingressClass.default` | `false` | Also route Ingresses that name no class. |
| `tls.secrets` | `false` | Serve the certificates in the TLS Secrets Ingresses name. Gives envex read access to Secrets. |
| `tls.acmeDirectory`, `tls.acmeEmail` | empty | ACME (Let's Encrypt) for `tls` hosts without a Secret. |
| `ingressAddress` | `[]` | Written into each Ingress's status, so `kubectl get ingress` shows the address. |
| `console.adminPasswordHash` | empty | The admin sign-in (`just admin-password` prints a hash), or `console.existingSecret`. |
| `console.public` | `false` | Route `https://console.<domain>` through envex. Needs a sign-in. |
| `env` | `{}` | Any other `ENVEX_*` setting (OIDC, `ENVEX_PUBLIC_IPS`, ...), see `.env.example`. |
| `persistence.enabled` | `true` | Users, tokens, Connector drafts and certificates survive pod moves. |

## Route an app

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: shop
  annotations:
    edge.ratelimit: "100/s"
    edge.headers.response.set.x-served-by: envex
spec:
  ingressClassName: envex
  tls:
    - hosts: [shop.example.com]
      secretName: shop-tls          # optional: used with tls.secrets=true
  rules:
    - host: shop.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend: {service: {name: shop, port: {number: 80}}}
```

A full example is `deploy/kubernetes/example-whoami.yaml`.

How an Ingress becomes routes:

* **Each path is a route** to the ready pods behind the Service (from its
  EndpointSlices), so traffic goes straight to pod IPs and follows scaling
  within a moment. Pods that are shutting down drain; pods that aren't ready
  get no traffic.
* **Options** are `edge.*` annotations, first on the Service, then on the
  Ingress (the Ingress wins). Host, path, port and service come only from
  the Ingress; `edge.host`, `edge.path` and the like are ignored there, and
  the console says so.
* **Paths:** `Exact` matches one path. `Prefix /foo` matches `/foo` and
  `/foo/...`, never `/foobar`. `ImplementationSpecific` is a plain string
  prefix.
* **Hosts:** a rule without a host and `spec.defaultBackend` serve the
  catch-all host (`*`), for hosts no other route names. Unlike some
  controllers, a known host without a matching path answers 404 rather than
  falling through to the default backend.
* **TLS:** hosts in `spec.tls` get HTTPS. With `tls.secrets=true` envex serves
  the named Secret's certificate; otherwise it gets one by ACME.

## Gateway API

With the [Gateway API](https://gateway-api.sigs.k8s.io/) CRDs installed,
envex also serves HTTPRoutes attached to Gateways of its GatewayClass.
envex looks for the CRDs when it connects, and again every 30 seconds while
any are missing, so installing them later needs no restart (removing them
drops their routes). The chart creates the GatewayClass `envex` too
(`gatewayAPI.gatewayClass`), but only when the CRDs exist at install or
upgrade time: installed later, run `helm upgrade` once.

```sh
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.0/standard-install.yaml
```

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: {name: envex}
spec: {controllerName: envex.io/gateway-controller}
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: edge, namespace: envex}
spec:
  gatewayClassName: envex
  listeners:
    - {name: http, protocol: HTTP, port: 80, allowedRoutes: {namespaces: {from: All}}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: shop
  annotations: {edge.ratelimit: "100/s"}     # envex extras, as on Ingresses
spec:
  parentRefs: [{name: edge, namespace: envex}]
  hostnames: [shop.example.com]
  rules:
    - matches: [{path: {type: PathPrefix, value: /}}]
      backendRefs:
        - {name: shop, port: 80, weight: 90}
        - {name: shop-canary, port: 80, weight: 10}
```

* **Listeners:** HTTP on port 80 and HTTPS on 443 (envex's entrypoints);
  others are reported and skipped. `allowedRoutes` with `Same`, `All` or a
  namespace `Selector`.
* **Hosts:** the route's `hostnames` intersected with the listener's
  `hostname` (wildcards included). A host on both an HTTP and an HTTPS
  listener is served on both, without the HTTPS redirect.
* **Matches:** path (`PathPrefix`, `Exact`, `RegularExpression`), headers,
  query parameters and method, ordered as the Gateway API says.
* **Backends:** Services, split by `weight` (0 takes one out). A Service in
  another namespace needs a ReferenceGrant there.
* **Filters:** `RequestHeaderModifier`, `ResponseHeaderModifier`,
  `RequestRedirect` and `URLRewrite` (`ReplaceFullPath` with `Exact`
  matches only). `ExtensionRef` holds the rule back. `timeouts.request` sets
  the route timeout.
* **RequestMirror:** a copy of each request goes to the filter's
  `backendRef` (a Service and port, like `backendRefs`; ReferenceGrants
  apply), or `percent` / `fraction` of them. Clients only get the rule's own
  backends' answers. A mirror that can't be used is a warning and the rule
  is served without it; one on a redirect copies nothing.
* **Options:** `edge.*` annotations on the HTTPRoute (rate limits, sign-in,
  policies...). Host, path, matches, backends, redirects and rewrites come
  from the spec only.

### GRPCRoutes

A GRPCRoute attached to an envex Gateway is served like an HTTPRoute, on the
same HTTP and HTTPS listeners; envex talks HTTP/2 to its backends
(`protocol=grpc`). Clients reach Envoy over HTTP/2: cleartext with prior
knowledge on port 80, ALPN `h2` on 443.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata: {name: cart, namespace: shop}
spec:
  parentRefs: [{name: edge, namespace: envex}]
  hostnames: [rpc.example.com]
  rules:
    - matches: [{method: {service: shop.v1.Cart}}]      # every method
      backendRefs: [{name: cart, port: 9000}]
```

* **Method matches** become paths: `service` and `method` →
  `/shop.v1.Cart/Add` (exact), `service` alone → every method of it,
  `method` alone → that method of any service; `RegularExpression` takes
  RE2 for either part. Header matches as for HTTPRoutes.
* **Filters:** the header modifiers and `RequestMirror`;
  `RequestRedirect` and `URLRewrite` aren't part of GRPCRoute.
* **Streams:** the route timeout (15 s unless set) also ends long-running
  streams; `edge.timeout` on the GRPCRoute (e.g. `1h`) raises it.
* A listener takes both kinds unless `allowedRoutes.kinds` names only one.
  Its status lists both in `supportedKinds`; a GRPCRoute gets the same
  `status.parents` as an HTTPRoute.

### TCPRoutes

TCPRoute is in the Gateway API's experimental channel (`v1alpha2`), so it
needs the experimental CRDs (`experimental-install.yaml` instead of
`standard-install.yaml`). A TCPRoute attached to a `TCP` listener of an
envex Gateway forwards that port to its backends, like a TCP route from
labels:

```yaml
# The Gateway's listener; the port is Envoy's own (1024-65535).
- {name: pg, protocol: TCP, port: 15432, allowedRoutes: {namespaces: {from: All}}}
---
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: TCPRoute
metadata:
  name: db
  namespace: shop
  annotations: {edge.ipallow: "203.0.113.0/24"}   # who may connect
spec:
  parentRefs: [{name: edge, namespace: envex, sectionName: pg}]
  rules: [{backendRefs: [{name: postgres, port: 5432}]}]
```

* **Reach:** a port in the chart's `tcp.ports` is published on the edge
  Service (and is in `ENVEX_TCP_PORTS`): the TCPRoute needs an
  `edge.ipallow` annotation, or it is held back. Any other TCP listener
  port answers inside the cluster only, on the envex pod's IP.
* **Backends:** Services, split by `weight`; across namespaces with a
  ReferenceGrant naming `TCPRoute`. Only the first rule is served (TCP
  connections can't be told apart).
* **Annotations:** `edge.ipallow`, `edge.servers` and the
  `edge.backend.tls*` ones; other `edge.*` keys are HTTP options and are
  ignored with a warning.
* Two TCPRoutes on one port: the older one is served, the other is held
  back with a diagnostic (Overview).

### TLSRoutes

TLSRoute is in the standard channel from Gateway API v1.5 (`v1`). A
TLSRoute attached to a `TLS` listener in `Passthrough` mode forwards TLS
connections for its hostnames **without decrypting them**: the app holds
the certificate (a mail server, a database with TLS, client certificates).

```yaml
# The Gateway's listener: on 443 it sits next to the HTTPS listener.
- name: tls
  protocol: TLS
  port: 443
  hostname: "*.example.com"          # optional: limits the names
  tls: {mode: Passthrough}
  allowedRoutes: {namespaces: {from: All}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: TLSRoute
metadata: {name: mail, namespace: shop}
spec:
  parentRefs: [{name: edge, namespace: envex, sectionName: tls}]
  hostnames: [mail.example.com]
  rules: [{backendRefs: [{name: mail, port: 993}]}]
```

* **Port 443** needs nothing new: names are picked by SNI next to the
  HTTPS sites. Another port follows the TCP listener rules (1024-65535,
  `tcp.ports` to publish it, `edge.ipallow` required there).
* The names served are the route's hostnames that match the listener's
  `hostname`. A name an HTTPS listener (or an Ingress with TLS) already
  serves with a certificate is never passed through: that route is held
  back with a diagnostic, as is a name another TLSRoute took first.
* `Terminate` mode on a `TLS` listener isn't supported (the listener is
  reported `UnsupportedValue`); use an HTTPS listener for that.
* Backends, weights, ReferenceGrants (naming `TLSRoute`) and annotations
  as for TCPRoutes.

### UDPRoutes

UDPRoute is in the experimental channel (`v1alpha2`), like TCPRoute. A
UDPRoute attached to a `UDP` listener forwards that UDP port to its
backends' UDP port (DNS, WireGuard, game servers):

```yaml
- {name: dns, protocol: UDP, port: 5353, allowedRoutes: {namespaces: {from: All}}}
---
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: UDPRoute
metadata:
  name: dns
  namespace: shop
  annotations: {edge.ipallow: "203.0.113.0/24", edge.idle_timeout: "30s"}
spec:
  parentRefs: [{name: edge, namespace: envex, sectionName: dns}]
  rules: [{backendRefs: [{name: coredns, port: 53}]}]
```

* **Reach:** a port in the chart's `udp.ports` is published on the edge
  Service (`protocol: UDP`, and in `ENVEX_UDP_PORTS`): the UDPRoute needs
  `edge.ipallow`, or it is held back. Other UDP listener ports answer
  inside the cluster only. Datagrams from clients that aren't allowed are
  dropped.
* **Backends:** the Service port with `protocol: UDP` (a Service may have
  53/TCP and 53/UDP side by side), split by `weight`; only the first rule
  is served.
* **Annotations:** `edge.ipallow`, `edge.idle_timeout` (a client's session
  ends after this long without datagrams, default 60s) and `edge.servers`.
* UDP listener ports are 1024-65535, except 51820 (envex's tunnel).

### Certificates and status

* **Certificates:** an HTTPS listener's first `certificateRefs` Secret
  serves the hosts of the routes attached to it, wildcards included (with
  `ENVEX_INGRESS_SECRETS=true`; a Secret in another namespace needs a
  ReferenceGrant there). Without one, or without access to Secrets, its
  hosts get ACME certificates, like labels' hosts.

envex writes status, never spec:

* **GatewayClass:** `Accepted`.
* **Gateway:** `Accepted`, `Programmed`, `addresses` (from
  `ENVEX_INGRESS_ADDRESS`), and for each listener `Accepted`,
  `ResolvedRefs`, `Programmed`, `supportedKinds` and `attachedRoutes`.
* **HTTPRoute:** one `status.parents` entry per parentRef to an envex
  Gateway: `Accepted` (or why not: `NotAllowedByListeners`,
  `NoMatchingListenerHostname`, `NoMatchingParent`), `ResolvedRefs`
  (`RefNotPermitted`, `BackendNotFound`, `InvalidKind`) and
  `PartiallyInvalid` when rules are held back. Other controllers' entries
  are left alone.

```sh
kubectl get gateway,httproute,grpcroute,tcproute -A    # PROGRAMMED / ACCEPTED columns
kubectl describe httproute shop     # why a route isn't served
```

`ENVEX_GATEWAY_CONTROLLER` changes the `controllerName` envex answers for;
`ENVEX_GATEWAY_API=false` turns it off; `ENVEX_GATEWAY_STATUS=false` stops
the status writes.

## The console

```sh
kubectl -n envex port-forward deployment/envex 4000   # http://localhost:4000
```

Kubernetes is one more source on the usual pages: routes carry a pill with
their Ingress, HTTPRoute, GRPCRoute or TCPRoute, the Overview counts pods, and Settings →
Kubernetes shows the connection, how many Ingresses use the class, how many
pods get traffic, and the Gateways and routes envex serves. The route
tester takes a method and request headers, for routes that match on them.
The Connector shows these routes as locked blocks without Import, because
they belong to the cluster. Change them with `kubectl`.

## Access envex needs

The chart's ClusterRole only reads: get, list and watch on Ingresses,
IngressClasses, Services and EndpointSlices, and (`gatewayAPI.enabled`, on
by default) GatewayClasses, Gateways, HTTPRoutes, GRPCRoutes, TCPRoutes,
ReferenceGrants and Namespaces. It writes status only:

* `gatewayAPI.status` (on by default): patch on the status of
  GatewayClasses, Gateways, HTTPRoutes, GRPCRoutes and TCPRoutes;

* `tls.secrets` (off by default): get, list and watch on Secrets (only `kubernetes.io/tls` ones
  are requested);
* `ingressAddress`: patch on `ingresses/status`.

## Outside the cluster

The control plane can also watch a cluster from a Docker install, next to
its containers: set `ENVEX_KUBERNETES=true` and `ENVEX_KUBECONFIG` to a
kubeconfig with a token or a client certificate (exec plugins aren't
supported). Envoy must then be able to reach the pod IPs.

## Testing

`just k8s-e2e` creates a kind cluster, installs the chart and the example
app, and sends real requests through Envoy: annotations, load balancing over
replicas, Prefix paths, the Ingress status, an HTTPRoute (header modifier,
redirect, header match, an HTTPS listener with a Secret's certificate), a
GRPCRoute (a real gRPC call over HTTP/2), a TCPRoute on a published port,
a TLSRoute, a UDPRoute (from a client pod) and the status envex writes, RBAC, closed ports and a pod replacement. It
installs the Gateway API CRDs (`GATEWAY_API=v1.5.0`, experimental channel) after envex, to check
they are found without a restart. `KEEP=1` leaves the cluster running; `NO_BUILD=1` reuses the
images.

## Not yet

* More than one envex replica: the data volume is ReadWriteOnce, so the
  chart runs one pod (`Recreate` on upgrades).
