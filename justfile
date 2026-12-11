# envex developer entrypoints

default:
    @just --list

# Check the control-plane proto compiles
proto-check:
    protoc -I proto --descriptor_set_out=/dev/null proto/envex/control/v1alpha1/control.proto

# Start the stack: envoy, xds_server, control_plane, socket proxy
up:
    scripts/compose-tcp.sh
    docker compose --env-file .env -f deploy/compose.yaml -f deploy/compose.tcp.yaml up -d --build

# Release images for VERSION (this machine's architecture; --push to publish)
release-images *args:
    scripts/release-images.sh {{args}}

# The packaged compose file (no build:, release images) into DIR
compose-release dir:
    scripts/compose-release.py {{dir}}

# The Debian/Ubuntu package into dist/
deb *version:
    scripts/build-deb.sh {{version}}

down:
    docker compose --env-file .env -f deploy/compose.yaml down

# Set the console admin password (prompts; stores only a hash in .env)
admin-password:
    scripts/admin-password.sh

# Same, on the VPS
admin-password-vps:
    ssh -t -o IdentitiesOnly=yes {{vps}} /opt/envex/scripts/admin-password.sh

# Local HTTPS test stack: the core stack plus Pebble (Let's Encrypt's test CA)
pebble-up:
    [ -f deploy/pebble/pebble.minica.pem ] || (id=$(docker create ghcr.io/letsencrypt/pebble:latest) && docker cp $id:/test/certs/pebble.minica.pem deploy/pebble/ && docker rm $id >/dev/null)
    scripts/compose-tcp.sh
    docker compose --env-file .env -f deploy/compose.yaml -f deploy/compose.tcp.yaml -f deploy/pebble/compose.yaml up -d --build

# Issue a certificate from Pebble and test HTTPS end to end (after pebble-up)
e2e-tls:
    TLS_HOST=tls.envex.test TLS_CA=pebble scripts/e2e-tls.sh

grpcurl := "docker run --rm -i --network envex_mesh fullstorydev/grpcurl:latest -plaintext"

# Show connected Envoy nodes and their per-type ACK/NACK state
nodes:
    {{grpcurl}} xds_server:18001 envex.control.v1alpha1.ControlPlane/ListNodes

# Stream data-plane events (connect, push, ACK, NACK)
watch:
    {{grpcurl}} xds_server:18001 envex.control.v1alpha1.ControlPlane/WatchDataPlane

# All unit tests: Rust (unit + golden) and Elixir
test:
    cd xds_server && cargo test && cargo clippy --all-targets -- -D warnings
    cd control_plane && mix test
    just typecheck

# Type-check the console's TypeScript/React islands (installs JS deps on first run)
typecheck:
    cd control_plane/assets && ([ -d node_modules ] || npm ci --no-audit --no-fund) && npm run --silent typecheck

# Regenerate Elixir protobuf modules after changing proto/
proto-elixir:
    cd control_plane && protoc -I ../proto --elixir_out=plugins=grpc:lib/envex/proto ../proto/envex/control/v1alpha1/control.proto

# Hash a password for edge.basicauth.users.<user> (argon2id; read without echo, never an argument)
basicauth-hash user:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "{{user}}" =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || { echo "user names are 1-64 letters, digits, . _ @ -" >&2; exit 1; }
    read -rsp "Password for {{user}}: " pw; echo >&2
    read -rsp "Again: " again; echo >&2
    [[ "$pw" == "$again" ]] || { echo "the passwords differ" >&2; exit 1; }
    hash=$(printf '%s\n' "$pw" | docker compose --env-file .env -f deploy/compose.yaml exec -T xds_server envex-xds hash-password)
    unset pw again
    echo "compose file:  edge.basicauth.users.{{user}}: \"${hash//\$/\$\$}\""
    echo "docker run:    -l 'edge.basicauth.users.{{user}}=$hash'"

# Control-plane logs
logs svc="control_plane":
    docker compose --env-file .env -f deploy/compose.yaml logs -f {{svc}}

# End-to-end checks against the running stack (domain suffix, default localhost)
e2e domain="localhost":
    scripts/e2e.sh {{domain}}

# Kubernetes: kind cluster + Helm chart + example app, real requests (KEEP=1 keeps the cluster)
k8s-e2e:
    scripts/k8s-e2e.sh

# Start the demo apps (2 whoami replicas, an /api service and an unlabelled container)
demo:
    docker compose --env-file .env -f deploy/demo/compose.yaml up -d --scale whoami=2

# Sign-in demos over HTTPS (Authelia + envex sign-in); see deploy/sso-demo
sso-demo:
    scripts/sso-demo-setup.sh
    docker compose --env-file .env -f deploy/sso-demo/compose.yaml up -d

# Validate the Envoy bootstrap with the pinned Envoy image
envoy-validate:
    docker run --rm -v $PWD/deploy/envoy/envoy.yaml:/etc/envoy/envoy.yaml:ro envoyproxy/envoy:v1.40-latest --mode validate -c /etc/envoy/envoy.yaml --service-node t --service-cluster t

# Copy the repo to the VPS and (re)start envex there (no demo apps: they are
# for development, `just demo` / `just sso-demo`, and e2e starts them itself)
vps := "root@77.216.193.128"
# Envoy's bootstrap is a bind-mounted file: when it changes, Envoy needs a
# restart to read it (a second or two without the edge). Otherwise it stays up.
deploy:
    #!/usr/bin/env bash
    set -euo pipefail
    ssh="ssh -o IdentitiesOnly=yes {{vps}}"
    before=$($ssh 'sha256sum /opt/envex/deploy/envoy/envoy.yaml 2>/dev/null | cut -d" " -f1' || true)
    git archive --format=tar HEAD | $ssh 'mkdir -p /opt/envex && tar -x -C /opt/envex'
    $ssh "cd /opt/envex && scripts/compose-tcp.sh && docker compose --env-file .env -f deploy/compose.yaml -f deploy/compose.tcp.yaml up -d --build \
      && if [ \"\$(sha256sum deploy/envoy/envoy.yaml | cut -d' ' -f1)\" != '$before' ]; then \
           echo 'envoy.yaml changed: restarting Envoy'; docker compose --env-file .env -f deploy/compose.yaml restart envoy; fi"
