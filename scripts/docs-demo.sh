#!/usr/bin/env bash
# The documentation demo on a server: envex (release images) and the
# made-up apps of deploy/docs-demo, in a Docker engine container of their
# own (docker:dind, privileged: run it on a SERVER, not your desktop), so
# the server's own Docker, ports and files stay untouched. A tunnel brings
# the console and the edge to this machine for the screenshots
# (scripts/docs-screenshots.mjs).
#
#   scripts/docs-demo.sh up SSH_TARGET      e.g. root@203.0.113.10
#   scripts/docs-demo.sh tunnel SSH_TARGET  console → 127.0.0.1:14000, edge → 127.0.0.1:18080
#   scripts/docs-demo.sh down SSH_TARGET    removes everything it made
#
# The console's admin password (user admin) is kept in
# $DOCS_DEMO_PASSWORD_FILE (default .docs-demo-password, mode 600, ignored
# by git); it never appears on a command line.
set -euo pipefail
cd "$(dirname "$0")/.."
cmd=${1:?up, tunnel or down}
target=${2:?SSH target, e.g. root@203.0.113.10}
SSH=(ssh -o IdentitiesOnly=yes "$target")
pwfile=${DOCS_DEMO_PASSWORD_FILE:-.docs-demo-password}
v=$(cat VERSION)
n=docsdemo
DC="cd /opt/envex/deploy && docker compose --env-file release.env --env-file /opt/envex/.env -f compose.yaml -f compose.tcp.yaml -f /opt/envex/demo/envex.yaml"
DEMO="docker compose --env-file /opt/envex/.env -f /opt/envex/demo/compose.yaml"

on_engine() { "${SSH[@]}" "docker exec -i $n-dind sh -c $(printf '%q' "$1")"; }
engine_ip() { "${SSH[@]}" "docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $n-dind"; }

case $cmd in
up)
  b=$(mktemp -d); trap 'rm -rf "$b"' EXIT
  mkdir -p "$b/envex/deploy/envoy" "$b/envex/scripts"
  scripts/compose-release.py "$b/envex/deploy" "$v" >/dev/null
  cp deploy/envoy/envoy.yaml "$b/envex/deploy/envoy/"
  cp scripts/compose-tcp.sh "$b/envex/scripts/"
  cp -r deploy/docs-demo "$b/envex/demo"
  cp deploy/pebble/pebble-config.json "$b/envex/demo/"
  cat > "$b/envex/.env" <<ENV
SECRET_KEY_BASE=$(head -c 48 /dev/urandom | base64 -w0)
ENVEX_DOMAIN=example.com
ENVEX_ROUTES_DIR=/opt/envex/demo/routes
ENVEX_TCP_PORTS=16379
ENVEX_UDP_PORTS=15353
ENVEX_SIGNIN_CONSOLE_URL=http://127.0.0.1:14000
ENV
  (cd "$b/envex" && scripts/compose-tcp.sh >/dev/null)
  [[ -s $pwfile ]] || (umask 077; head -c 18 /dev/urandom | base64 | tr -d '/+=' > "$pwfile")

  echo "engine container on $target..."
  "${SSH[@]}" "docker rm -f $n-dind >/dev/null 2>&1; docker volume rm $n-engine >/dev/null 2>&1; docker network rm $n >/dev/null 2>&1
    docker network create $n >/dev/null
    docker run -d --name $n-dind --privileged --network $n -e DOCKER_TLS_CERTDIR= -v $n-engine:/var/lib/docker docker:dind >/dev/null
    for i in \$(seq 60); do docker exec $n-dind docker info >/dev/null 2>&1 && break; sleep 1; done"
  tar -C "$b" -czf - envex | "${SSH[@]}" "docker exec -i $n-dind sh -c 'mkdir -p /opt && tar -C /opt -xzf -'"

  # DOCS_DEMO_CONTROL_PLANE_IMAGE: a local control plane image instead of
  # the release one (to show a fix before it is released).
  if [[ -n ${DOCS_DEMO_CONTROL_PLANE_IMAGE:-} ]]; then
    echo "loading $DOCS_DEMO_CONTROL_PLANE_IMAGE..."
    docker save "$DOCS_DEMO_CONTROL_PLANE_IMAGE" | gzip -1 | "${SSH[@]}" "gunzip | docker exec -i $n-dind docker load >/dev/null"
    on_engine "echo 'ENVEX_CONTROL_PLANE_IMAGE=$DOCS_DEMO_CONTROL_PLANE_IMAGE' >> /opt/envex/.env"
  fi

  echo "envex $v (images from ghcr.io), Pebble..."
  on_engine "id=\$(docker create ghcr.io/letsencrypt/pebble:latest) && docker cp \$id:/test/certs/pebble.minica.pem /opt/envex/demo/pebble-ca.pem && docker rm \$id >/dev/null"
  on_engine "$DC pull -q --policy missing && $DEMO pull -q"
  hash=$(on_engine "$DC run --rm --no-deps -T control_plane bin/envex eval 'Envex.Auth.hash_stdin()'" < "$pwfile" 2>/dev/null \
    | grep -E '^pbkdf2-sha256:[0-9]+:[A-Za-z0-9_-]+:[A-Za-z0-9_-]+$' | tail -1)
  [[ -n $hash ]] || { echo "hashing the password failed" >&2; exit 1; }
  on_engine "echo 'ENVEX_ADMIN_PASSWORD_HASH=$hash' >> /opt/envex/.env"
  on_engine "$DC up -d --quiet-pull >/dev/null 2>&1"

  echo "demo apps and the console forwarder..."
  on_engine "$DEMO up -d >/dev/null 2>&1"
  on_engine "docker run -d -q --name console-forward --restart unless-stopped --network host alpine/socat -d tcp-listen:14000,fork,reuseaddr tcp:127.0.0.1:4000 >/dev/null"
  echo "up. Next: scripts/docs-demo.sh tunnel $target"
  ;;
tunnel)
  ip=$(engine_ip)
  echo "console http://127.0.0.1:14000 (admin, password in $pwfile), edge http://127.0.0.1:18080 (Ctrl-C ends it)"
  exec ssh -o IdentitiesOnly=yes -o ExitOnForwardFailure=yes -N -L "14000:$ip:14000" -L "18080:$ip:80" "$target"
  ;;
down)
  "${SSH[@]}" "docker rm -f $n-dind >/dev/null 2>&1; docker volume rm $n-engine >/dev/null 2>&1; docker network rm $n >/dev/null 2>&1; echo removed"
  ;;
*) echo "up, tunnel or down" >&2; exit 2 ;;
esac
