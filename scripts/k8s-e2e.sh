#!/usr/bin/env bash
# End-to-end checks of envex in Kubernetes: a kind cluster, the Gateway API
# CRDs, the Helm chart, the example app (deploy/kubernetes/example-whoami.yaml),
# real requests through Envoy to the pods, from Ingresses and HTTPRoutes.
#
#   scripts/k8s-e2e.sh            # build the images, create/reuse kind "envex-e2e"
#   NO_BUILD=1 scripts/k8s-e2e.sh # reuse the images already built
#   KEEP=1 scripts/k8s-e2e.sh     # leave the cluster running afterwards
set -euo pipefail
cd "$(dirname "$0")/.."

CLUSTER=${CLUSTER:-envex-e2e}
NS=envex
GATEWAY_API=${GATEWAY_API:-v1.5.0}
KCFG=$(mktemp)
TMPD=$(mktemp -d)
PF_PID=""
pass=0

ok() { echo "ok   $*"; pass=$((pass + 1)); }
die() { echo "FAIL $*" >&2; exit 1; }
k() { kubectl --kubeconfig "$KCFG" "$@"; }

cleanup() {
  [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null || true
  if [ -z "${KEEP:-}" ] && [ -n "${CREATED:-}" ]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; fi
  rm -rf "$KCFG" "$TMPD"
}
trap cleanup EXIT

if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  kind create cluster --name "$CLUSTER" --wait 120s >/dev/null
  CREATED=1
fi
kind get kubeconfig --name "$CLUSTER" >"$KCFG"

if [ -z "${NO_BUILD:-}" ]; then
  docker build -q -t envex/control_plane:dev control_plane >/dev/null
  docker build -q -f xds_server/Dockerfile -t envex/xds_server:dev . >/dev/null
fi
docker pull -q envoyproxy/envoy:v1.40-latest >/dev/null
docker pull -q python:3-alpine >/dev/null  # UDP echo server and client
for img in envex/control_plane:dev envex/xds_server:dev envoyproxy/envoy:v1.40-latest python:3-alpine; do
  kind load docker-image --name "$CLUSTER" "$img" >/dev/null
done
ok "images loaded into kind"

helm upgrade --install envex deploy/helm/envex --kubeconfig "$KCFG" -n "$NS" --create-namespace \
  --set service.type=ClusterIP --set tls.secrets=true --set 'ingressAddress={203.0.113.10}' \
  --set 'tcp.ports={15432}' --set 'udp.ports={5353}' \
  --set images.controlPlane.repository=envex/control_plane --set images.controlPlane.tag=dev \
  --set images.xdsServer.repository=envex/xds_server --set images.xdsServer.tag=dev \
  --wait --timeout 180s >/dev/null
# Restart so a rebuilt :dev image is used even when the chart didn't change.
k -n "$NS" rollout restart deploy/envex >/dev/null
k -n "$NS" rollout status deploy/envex --timeout=180s >/dev/null
ok "chart installed, pod ready (control plane, xDS server, Envoy)"

k apply -f deploy/kubernetes/example-whoami.yaml >/dev/null
k scale deploy/whoami --replicas=2 >/dev/null
k rollout status deploy/whoami --timeout=180s >/dev/null

k -n "$NS" port-forward svc/envex-edge 18080:80 18443:443 >/dev/null 2>&1 &
PF_PID=$!
for _ in $(seq 50); do curl -s -o /dev/null localhost:18080 && break; sleep 0.2; done

get() { curl -s -m 5 -H "Host: $1" "localhost:18080$2" "${@:3}"; }
wait_for() { # wait_for <description> <command...>
  local what=$1; shift
  for _ in $(seq 120); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
  die "$what"
}

wait_for "Ingress route never answered" sh -c "curl -sf -m 3 -H 'Host: whoami.k8s.localhost' localhost:18080/ | grep -q Hostname"
headers=$(get whoami.k8s.localhost / -D - -o /dev/null)
echo "$headers" | grep -qi '^x-routed-by: envex' || die "annotation edge.headers.response.set.x-routed-by not applied"
ok "Ingress → Envoy → pod, with the edge.* annotation's response header"

hosts() { for _ in $(seq 30); do get whoami.k8s.localhost / | sed -n 's/^Hostname: //p'; done | sort -u | wc -l; }
[ "$(hosts)" -eq 2 ] || die "requests didn't reach both replicas"
k scale deploy/whoami --replicas=3 >/dev/null
k rollout status deploy/whoami --timeout=120s >/dev/null
wait_for "the third replica never got traffic" sh -c "[ \$(for i in \$(seq 40); do curl -s -m 3 -H 'Host: whoami.k8s.localhost' localhost:18080/ | sed -n 's/^Hostname: //p'; done | sort -u | wc -l) -eq 3 ]"
ok "load balanced over the replicas, a new one picked up (2 → 3)"

[ "$(get other.example / -o /dev/null -w '%{http_code}')" = 404 ] || die "an unknown host must get envex's 404"
k apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: whoami-paths, namespace: default}
spec:
  ingressClassName: envex
  rules:
    - host: paths.k8s.localhost
      http:
        paths:
          - {path: /api, pathType: Prefix, backend: {service: {name: whoami, port: {name: http}}}}
EOF
wait_for "Prefix route never answered" sh -c "[ \$(curl -s -m 3 -o /dev/null -w '%{http_code}' -H 'Host: paths.k8s.localhost' localhost:18080/api) = 200 ]"
[ "$(get paths.k8s.localhost /api/x -o /dev/null -w '%{http_code}')" = 200 ] || die "/api/x must match Prefix /api"
[ "$(get paths.k8s.localhost /apix -o /dev/null -w '%{http_code}')" = 404 ] || die "/apix must not match Prefix /api"
ok "Prefix /api: /api and /api/x routed, /apix not; unknown host 404"

wait_for "Ingress status not written" sh -c "kubectl --kubeconfig $KCFG get ingress whoami -o jsonpath='{.status.loadBalancer.ingress[0].ip}' | grep -qx 203.0.113.10"
ok "Ingress status shows the address (ingressAddress)"

# ── Gateway API ──
# Installed while envex runs: it finds the CRDs within 30 s, no restart.
pod=$(k -n "$NS" get pod -l app.kubernetes.io/name=envex -o jsonpath='{.items[0].metadata.uid}')
# The experimental channel: it has TCPRoute and UDPRoute (v1alpha2); TLSRoute is v1.
k apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API/experimental-install.yaml" >/dev/null
k wait --for=condition=Established crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io \
  crd/tcproutes.gateway.networking.k8s.io crd/udproutes.gateway.networking.k8s.io --timeout=60s >/dev/null
# The chart's GatewayClass needs the CRDs at install or upgrade time.
helm upgrade envex deploy/helm/envex --kubeconfig "$KCFG" -n "$NS" --reuse-values --wait --timeout 180s >/dev/null
k get gatewayclass envex >/dev/null 2>&1 || die "helm upgrade didn't create the GatewayClass"
ok "Gateway API $GATEWAY_API CRDs (experimental channel) installed after envex, GatewayClass by helm upgrade"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -subj "/CN=gw.k8s.localhost" -addext "subjectAltName=DNS:gw.k8s.localhost" \
  -keyout "$TMPD/key.pem" -out "$TMPD/cert.pem" 2>/dev/null
k -n "$NS" create secret tls gw-tls --cert="$TMPD/cert.pem" --key="$TMPD/key.pem" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: edge, namespace: $NS}
spec:
  gatewayClassName: envex
  listeners:
    - {name: http, protocol: HTTP, port: 80, allowedRoutes: {namespaces: {from: All}}}
    - name: https
      protocol: HTTPS
      port: 443
      tls: {certificateRefs: [{name: gw-tls}]}
      allowedRoutes: {namespaces: {from: All}}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: gw, namespace: default}
spec:
  parentRefs: [{name: edge, namespace: $NS}]
  hostnames: [gw.k8s.localhost]
  rules:
    - matches: [{path: {type: PathPrefix, value: /gw}}]
      filters:
        - type: RequestHeaderModifier
          requestHeaderModifier: {set: [{name: x-via, value: gateway}]}
      backendRefs: [{name: whoami, port: 80}]
    - matches: [{path: {type: Exact, value: /old}}]
      filters:
        - type: RequestRedirect
          requestRedirect: {path: {type: ReplaceFullPath, replaceFullPath: /gw/new}, statusCode: 301}
    - matches: [{path: {type: PathPrefix, value: /hdr}, headers: [{name: x-canary, value: "1"}]}]
      backendRefs: [{name: whoami, port: 80}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: lost, namespace: default}
spec:
  parentRefs: [{name: edge, namespace: $NS, sectionName: nope}]
  hostnames: [lost.k8s.localhost]
  rules: [{backendRefs: [{name: whoami, port: 80}]}]
EOF

gw_answers() { get gw.k8s.localhost /gw | grep -qi '^X-Via: gateway'; }
# Up to 30 s until envex looks again, then the usual wait.
for _ in $(seq 40); do gw_answers && break; sleep 1; done
wait_for "HTTPRoute never answered (with x-via)" gw_answers
[ "$(k -n "$NS" get pod -l app.kubernetes.io/name=envex -o jsonpath='{.items[0].metadata.uid}')" = "$pod" ] ||
  die "envex was restarted; the CRDs should have been found while it ran"
ok "HTTPRoute → Envoy → pod, with RequestHeaderModifier (CRDs found without a restart)"

redirect=$(get gw.k8s.localhost /old -o /dev/null -w '%{http_code} %{redirect_url}')
[ "$redirect" = "301 http://gw.k8s.localhost/gw/new" ] || die "RequestRedirect: $redirect"
[ "$(get gw.k8s.localhost /hdr -o /dev/null -w '%{http_code}')" = 404 ] || die "/hdr without x-canary must not match"
[ "$(get gw.k8s.localhost /hdr -o /dev/null -w '%{http_code}' -H 'x-canary: 1')" = 200 ] || die "/hdr with x-canary: 1 must match"
ok "RequestRedirect 301 (ReplaceFullPath); header match"

https_ok() { curl -sf -m 3 --cacert "$TMPD/cert.pem" --resolve gw.k8s.localhost:18443:127.0.0.1 https://gw.k8s.localhost:18443/gw >/dev/null; }
wait_for "HTTPS listener never served the Secret's certificate" https_ok
[ "$(get gw.k8s.localhost /gw -o /dev/null -w '%{http_code}')" = 200 ] || die "HTTP and HTTPS listeners: HTTP must not redirect"
ok "HTTPS listener: the certificateRefs Secret's certificate (verified); HTTP still served"

# cond <get args...> <conditions jsonpath> <type>  →  status/reason
cond() {
  local type=${*: -1} path=${*: -2:1}
  k get "${@:1:$#-2}" -o "jsonpath={${path}[?(@.type==\"$type\")].status}/{${path}[?(@.type==\"$type\")].reason}" 2>/dev/null
}
class_ok() { [ "$(cond gatewayclass envex .status.conditions Accepted)" = True/Accepted ]; }
route_ok() { [ "$(cond httproute gw '.status.parents[0].conditions' Accepted)" = True/Accepted ]; }
lost_ok() { [ "$(cond httproute lost '.status.parents[0].conditions' Accepted)" = False/NoMatchingParent ]; }
wait_for "GatewayClass not Accepted" class_ok
wait_for "HTTPRoute gw not Accepted" route_ok
wait_for "HTTPRoute lost: no NoMatchingParent" lost_ok
[ "$(cond httproute gw '.status.parents[0].conditions' ResolvedRefs)" = True/ResolvedRefs ] || die "HTTPRoute gw refs not resolved"
[ "$(cond -n "$NS" gateway edge .status.conditions Programmed)" = True/Programmed ] || die "Gateway not Programmed"
[ "$(k -n "$NS" get gateway edge -o jsonpath='{.status.addresses[0].value}')" = 203.0.113.10 ] || die "Gateway address missing"
[ "$(k -n "$NS" get gateway edge -o jsonpath='{.status.listeners[?(@.name=="https")].attachedRoutes}')" = 1 ] || die "https listener: attachedRoutes != 1"
[ "$(get lost.k8s.localhost / -o /dev/null -w '%{http_code}')" = 404 ] || die "a rejected HTTPRoute must not be served"
ok "status: GatewayClass Accepted; Gateway Programmed, its address, attachedRoutes; HTTPRoute Accepted / NoMatchingParent"

# GRPCRoute → agnhost's gRPC health service, over HTTP/2 both ways.
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: grpc, namespace: default}
spec:
  selector: {matchLabels: {app: grpc}}
  template:
    metadata: {labels: {app: grpc}}
    spec:
      containers:
        - name: agnhost
          image: registry.k8s.io/e2e-test-images/agnhost:2.53
          args: [grpc-health-checking, --port=5000, --http-port=8081]
          ports: [{containerPort: 5000, name: grpc}]
---
apiVersion: v1
kind: Service
metadata: {name: grpc, namespace: default}
spec:
  selector: {app: grpc}
  ports: [{name: grpc, port: 5000, targetPort: grpc}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: GRPCRoute
metadata: {name: grpc, namespace: default}
spec:
  parentRefs: [{name: edge, namespace: $NS, sectionName: http}]
  hostnames: [grpc.k8s.localhost]
  rules:
    - matches: [{method: {service: grpc.health.v1.Health}}]
      backendRefs: [{name: grpc, port: 5000}]
EOF
k rollout status deploy/grpc --timeout=180s >/dev/null
# A gRPC call by hand: an empty HealthCheckRequest (5-byte frame), cleartext HTTP/2.
grpc_call() { # grpc_call <path> → the grpc-status trailer, "none" without one
  printf '\0\0\0\0\0' | curl -s -m 5 --http2-prior-knowledge -o /dev/null -D - \
    -H 'Host: grpc.k8s.localhost' -H 'content-type: application/grpc' -H 'te: trailers' \
    --data-binary @- "localhost:18080$1" | tr -d '\r' | sed -n 's/^grpc-status: //p' | tail -1 | grep . || echo none
}
grpc_ok() { [ "$(grpc_call /grpc.health.v1.Health/Check)" = 0 ]; }
wait_for "GRPCRoute never answered grpc.health.v1.Health/Check" grpc_ok
[ "$(get grpc.k8s.localhost /other.Service/Call -o /dev/null -w '%{http_code}' --http2-prior-knowledge -X POST)" = 404 ] ||
  die "GRPCRoute: another service must not match"
[ "$(cond grpcroute grpc '.status.parents[0].conditions' Accepted)" = True/Accepted ] || die "GRPCRoute not Accepted"
ok "GRPCRoute → Envoy → pod over HTTP/2 (grpc-status 0); method match; status Accepted"

# TCPRoute on a TCP listener, its port published (tcp.ports): needs edge.ipallow.
k -n "$NS" patch gateway edge --type=json \
  -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"pg","protocol":"TCP","port":15432,"allowedRoutes":{"namespaces":{"from":"All"}}}}]' >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: TCPRoute
metadata:
  name: db
  namespace: default
  # port-forward connects from the pod's loopback
  annotations: {edge.ipallow: 127.0.0.0/8}
spec:
  parentRefs: [{name: edge, namespace: $NS, sectionName: pg}]
  rules: [{backendRefs: [{name: whoami, port: 80}]}]
EOF
# Plain TCP to whoami's HTTP port: any Host answers. A port-forward of its
# own per try: a refused connection (no listener yet) can end kubectl's.
tcp_ok() {
  k -n "$NS" port-forward svc/envex-edge 18432:15432 >/dev/null 2>&1 &
  local pf=$! ok=1
  for _ in $(seq 10); do curl -s -m 1 -o /dev/null localhost:18432 && break; sleep 0.3; done
  curl -s -m 3 -H 'Host: anything' localhost:18432/ | grep -q '^Hostname:' && ok=0
  kill "$pf" 2>/dev/null; wait "$pf" 2>/dev/null
  return $ok
}
wait_for "TCPRoute never forwarded port 15432" tcp_ok
[ "$(k -n "$NS" get svc envex-edge -o jsonpath='{.spec.ports[?(@.name=="tcp-15432")].port}')" = 15432 ] ||
  die "tcp.ports: the edge Service doesn't publish 15432"
[ "$(cond tcproute db '.status.parents[0].conditions' Accepted)" = True/Accepted ] || die "TCPRoute not Accepted"
[ "$(k -n "$NS" get gateway edge -o jsonpath='{.status.listeners[?(@.name=="pg")].supportedKinds[0].kind}')" = TCPRoute ] ||
  die "TCP listener: supportedKinds isn't TCPRoute"
ok "TCPRoute → Envoy port 15432 → pod (published, edge.ipallow); status Accepted"

# TLSRoute on a Passthrough TLS listener on 443: the app's own certificate
# reaches the client (envex never decrypts), next to the HTTPS listener's.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
  -subj "/CN=pt.k8s.localhost" -addext "subjectAltName=DNS:pt.k8s.localhost" \
  -keyout "$TMPD/pt-key.pem" -out "$TMPD/pt-cert.pem" 2>/dev/null
k create secret tls pt-tls --cert="$TMPD/pt-cert.pem" --key="$TMPD/pt-key.pem" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
k -n "$NS" patch gateway edge --type=json \
  -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"tls","protocol":"TLS","port":443,"hostname":"*.k8s.localhost","tls":{"mode":"Passthrough"},"allowedRoutes":{"namespaces":{"from":"All"}}}}]' >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: whoami-tls, namespace: default}
spec:
  selector: {matchLabels: {app: whoami-tls}}
  template:
    metadata: {labels: {app: whoami-tls}}
    spec:
      containers:
        - name: whoami
          image: traefik/whoami:v1.10
          args: [--port, "8443", --cert, /certs/tls.crt, --key, /certs/tls.key]
          ports: [{containerPort: 8443}]
          volumeMounts: [{name: certs, mountPath: /certs, readOnly: true}]
      volumes: [{name: certs, secret: {secretName: pt-tls}}]
---
apiVersion: v1
kind: Service
metadata: {name: whoami-tls, namespace: default}
spec:
  selector: {app: whoami-tls}
  ports: [{name: https, port: 443, targetPort: 8443}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: TLSRoute
metadata: {name: pt, namespace: default}
spec:
  parentRefs: [{name: edge, namespace: $NS, sectionName: tls}]
  hostnames: [pt.k8s.localhost]
  rules: [{backendRefs: [{name: whoami-tls, port: 443}]}]
EOF
k rollout status deploy/whoami-tls --timeout=180s >/dev/null
# Verified against the app's own certificate: only passthrough can show it.
# A port-forward of its own per try: until envex adds the name, Envoy
# closes the connection, and that ends kubectl's forward.
pt_ok() {
  k -n "$NS" port-forward svc/envex-edge 18444:443 >/dev/null 2>&1 &
  local pf=$! ok=1
  for _ in $(seq 10); do (: </dev/tcp/127.0.0.1/18444) 2>/dev/null && break; sleep 0.3; done
  curl -sf -m 3 --cacert "$TMPD/pt-cert.pem" --resolve pt.k8s.localhost:18444:127.0.0.1 https://pt.k8s.localhost:18444/ |
    grep -q '^Hostname:' && ok=0
  kill "$pf" 2>/dev/null; wait "$pf" 2>/dev/null
  return $ok
}
wait_for "TLSRoute never passed pt.k8s.localhost through to the app's certificate" pt_ok
kill "$PF_PID" 2>/dev/null || true
k -n "$NS" port-forward svc/envex-edge 18080:80 18443:443 >/dev/null 2>&1 &
PF_PID=$!
wait_for "TLS passthrough: the HTTPS listener's own site lost its certificate" https_ok
[ "$(cond tlsroute pt '.status.parents[0].conditions' Accepted)" = True/Accepted ] || die "TLSRoute not Accepted"
[ "$(k -n "$NS" get gateway edge -o jsonpath='{.status.listeners[?(@.name=="tls")].supportedKinds[0].kind}')" = TLSRoute ] ||
  die "TLS listener: supportedKinds isn't TLSRoute"
ok "TLSRoute → 443 passthrough → the app's own certificate, next to the HTTPS listener's; status Accepted"

# UDPRoute on a UDP listener, its port published (udp.ports): needs
# edge.ipallow. kubectl port-forward has no UDP: a client pod sends to the
# edge Service. kind's pods are in 10.244.0.0/16.
k -n "$NS" patch gateway edge --type=json \
  -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"dns","protocol":"UDP","port":5353,"allowedRoutes":{"namespaces":{"from":"All"}}}}]' >/dev/null
k apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: udp-echo, namespace: default}
spec:
  selector: {matchLabels: {app: udp-echo}}
  template:
    metadata: {labels: {app: udp-echo}}
    spec:
      containers:
        - name: echo
          image: python:3-alpine
          imagePullPolicy: IfNotPresent
          command:
            - python
            - -u
            - -c
            - |
              import socket
              s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind(("0.0.0.0",5300))
              while True:
                d,a=s.recvfrom(2048);s.sendto(b"echo:"+d,a)
          ports: [{containerPort: 5300, protocol: UDP}]
---
apiVersion: v1
kind: Service
metadata: {name: udp-echo, namespace: default}
spec:
  selector: {app: udp-echo}
  ports: [{name: dns, port: 53, targetPort: 5300, protocol: UDP}]
EOF
udp_route() {
  k apply -f - >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1alpha2
kind: UDPRoute
metadata:
  name: dns
  namespace: default
  annotations: {edge.ipallow: "$1", edge.idle_timeout: 10s}
spec:
  parentRefs: [{name: edge, namespace: $NS, sectionName: dns}]
  rules: [{backendRefs: [{name: udp-echo, port: 53}]}]
EOF
}
udp_route 10.244.0.0/16
edge_ip=$(k -n "$NS" get svc envex-edge -o jsonpath='{.spec.clusterIP}')
udp_reply() {
  k run "udpc-$RANDOM" -i --rm --restart=Never --quiet --image=python:3-alpine --image-pull-policy=IfNotPresent -- \
    python -c 'import socket,sys
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(1)
for i in range(3):
  s.sendto(b"ping",(sys.argv[1],5353))
  try: print(s.recv(2048).decode()); break
  except OSError: pass
else: print("no reply")' "$edge_ip" 2>/dev/null || true
}
udp_ok() { udp_reply | grep -q '^echo:ping'; }
wait_for "UDPRoute never forwarded UDP port 5353" udp_ok
[ "$(k -n "$NS" get svc envex-edge -o jsonpath='{.spec.ports[?(@.name=="udp-5353")].protocol}')" = UDP ] ||
  die "udp.ports: the edge Service doesn't publish 5353/UDP"
[ "$(cond udproute dns '.status.parents[0].conditions' Accepted)" = True/Accepted ] || die "UDPRoute not Accepted"
[ "$(k -n "$NS" get gateway edge -o jsonpath='{.status.listeners[?(@.name=="dns")].supportedKinds[0].kind}')" = UDPRoute ] ||
  die "UDP listener: supportedKinds isn't UDPRoute"
# An allow-list without the pods' network: their datagrams are dropped.
udp_route 192.0.2.0/24
udp_closed() { ! udp_ok; }
wait_for "UDPRoute's allow-list let another client through" udp_closed
ok "UDPRoute → Envoy UDP port 5353 → pod (published, edge.ipallow drops others); status Accepted"

sa=system:serviceaccount:$NS:envex
for verb in "create ingresses" "delete pods" "patch services" "create secrets"; do
  [ "$(k auth can-i $verb --as "$sa" 2>/dev/null || true)" = no ] || die "envex may $verb"
done
[ "$(k auth can-i watch endpointslices.discovery.k8s.io --as "$sa")" = yes ] || die "envex can't watch endpointslices"
[ "$(k auth can-i patch httproutes.gateway.networking.k8s.io --subresource=status --as "$sa")" = yes ] || die "envex can't write HTTPRoute status"
[ "$(k auth can-i patch httproutes.gateway.networking.k8s.io --as "$sa" 2>/dev/null || true)" = no ] || die "envex may change HTTPRoutes"
ok "RBAC: reads only, writes status only (Ingresses, Gateway API)"

pod_ip=$(k -n "$NS" get pod -l app.kubernetes.io/name=envex -o jsonpath='{.items[0].status.podIP}')
k delete pod envex-probe --ignore-not-found >/dev/null
k run envex-probe --restart=Never --image=busybox:1.37 -- \
  sh -c "for p in 4000 9901 18000 18001 8080; do if nc -z -w 2 $pod_ip \$p; then echo \$p:open; else echo \$p:closed; fi; done" >/dev/null
k wait --for=jsonpath='{.status.phase}'=Succeeded pod/envex-probe --timeout=120s >/dev/null
probe=$(k logs envex-probe)
k delete pod envex-probe >/dev/null
echo "$probe" | grep -q '8080:open' || die "Envoy's port must be reachable ($probe)"
for p in 4000 9901 18000 18001; do
  echo "$probe" | grep -q "$p:closed" || die "port $p must not be reachable from other pods ($probe)"
done
ok "from another pod: only Envoy answers (console, Envoy admin, xDS closed)"

k -n "$NS" delete pod -l app.kubernetes.io/name=envex --wait=false >/dev/null
k -n "$NS" rollout status deploy/envex --timeout=180s >/dev/null
kill "$PF_PID" 2>/dev/null || true
k -n "$NS" port-forward svc/envex-edge 18080:80 18443:443 >/dev/null 2>&1 &
PF_PID=$!
wait_for "routes not back after the pod restarted" sh -c "curl -sf -m 3 -H 'Host: whoami.k8s.localhost' localhost:18080/ | grep -q Hostname"
ok "pod replaced: routes back from the cluster's state"

k delete ingress whoami-paths >/dev/null
k delete httproute gw lost >/dev/null
echo "k8s e2e: all $pass checks passed"
