#!/usr/bin/env bash
# Install test for the envex .deb on a clean distribution, in containers:
# a plain DISTRO container installs the package with apt, and a docker:dind
# container is the Docker engine envex runs on (DOCKER_HOST). /opt/envex
# and /etc/envex are volumes shared by both, so bind mounts resolve.
#
# Run it on a SERVER's Docker (the engine container is privileged), never
# on a machine people are working on. Everything it makes is named
# pkgtest-* and removed at the end; ports stay inside its own network.
#
#   scripts/deb-test.sh DIR [DISTRO] [docker-repo]
#     DISTRO: debian:trixie (default), debian:bookworm, ubuntu:24.04, ubuntu:22.04
#     docker-repo: install Docker from Docker's own apt repository first
#     (docker-ce + docker-compose-plugin), as on Debian 12, whose own
#     docker-compose is version 1
# DIR holds envex_<v>_all.deb, optionally a newer envex_<v2>_all.deb (the
# upgrade step), and optionally envex-images.tar.gz (images not on a
# registry yet; the upgrade's tags are made from the first version's).
set -euo pipefail
dir=$(realpath "$1"); distro=${2:-debian:trixie}; repo=${3:-}
n=pkgtest-$(echo "$distro" | tr -c 'a-z0-9\n' '-')
mapfile -t debs < <(ls "$dir"/envex_*_all.deb | sort -V)
(( ${#debs[@]} )) || { echo "no envex_*_all.deb in $dir" >&2; exit 2; }
v1=$(basename "${debs[0]}" | sed 's/^envex_\(.*\)_all.deb$/\1/')
v2=""; (( ${#debs[@]} > 1 )) && v2=$(basename "${debs[-1]}" | sed 's/^envex_\(.*\)_all.deb$/\1/')

cleanup() {
  docker rm -f "$n-deb" "$n-dind" >/dev/null 2>&1 || true
  docker volume rm "$n-opt" "$n-etc" "$n-engine" >/dev/null 2>&1 || true
  docker network rm "$n" >/dev/null 2>&1 || true
}
cleanup; trap cleanup EXIT

docker network create "$n" >/dev/null
docker run -d --name "$n-dind" --privileged --network "$n" --network-alias docker -e DOCKER_TLS_CERTDIR= \
  -v "$n-opt:/opt/envex" -v "$n-etc:/etc/envex" -v "$n-engine:/var/lib/docker" docker:dind >/dev/null
docker run -d --name "$n-deb" --network "$n" -e DOCKER_HOST=tcp://docker:2375 \
  -v "$n-opt:/opt/envex" -v "$n-etc:/etc/envex" -v "$dir:/pkg:ro" "$distro" sleep infinity >/dev/null
for _ in $(seq 60); do docker exec "$n-dind" docker info >/dev/null 2>&1 && break; sleep 1; done

# Images: the ones on this host (pulled if missing), and envex's own.
for img in envoyproxy/envoy:v1.40-latest tecnativa/docker-socket-proxy:3.4 traefik/whoami; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null
done
docker save envoyproxy/envoy:v1.40-latest tecnativa/docker-socket-proxy:3.4 traefik/whoami | docker exec -i "$n-dind" docker load >/dev/null
if [[ -f $dir/envex-images.tar.gz ]]; then
  gunzip -c "$dir/envex-images.tar.gz" | docker exec -i "$n-dind" docker load >/dev/null
  if [[ -n $v2 ]]; then
    for i in control-plane xds-server; do
      docker exec "$n-dind" docker tag "ghcr.io/abitcipher/envex-$i:$v1" "ghcr.io/abitcipher/envex-$i:$v2"
    done
  fi
fi

echo "== $distro${repo:+ ($repo)}: envex $v1${v2:+ → $v2}"
docker exec -i -e V1="$v1" -e V2="$v2" -e REPO="$repo" "$n-deb" bash -s <<'TEST'
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
fails=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi; }
route() { # route HOST → 0 when the app answers through envex within 30 s
  for _ in $(seq 30); do curl -fsS -m 3 -H "Host: $1" http://docker/ 2>/dev/null | grep -q ^Hostname && return 0; sleep 1; done
  return 1
}
# A container has no init system: services must not start.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod +x /usr/sbin/policy-rc.d
apt-get update -qq >/dev/null

if [[ $REPO == docker-repo ]]; then
  # Docker's instructions (docs.docker.com/engine/install/debian).
  . /etc/os-release
  apt-get install -y -qq ca-certificates curl >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID $VERSION_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq >/dev/null
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin >/dev/null 2>&1 \
    && ok "Docker's repository: docker-ce + docker-compose-plugin" || { fail "Docker's repository"; exit 1; }
fi

out=$(apt-get install -y "/pkg/envex_${V1}_all.deb" 2>&1)
if dpkg -s envex 2>/dev/null | grep -q '^Status: install ok installed'; then
  ok "install $V1 with apt (Docker CLI $(docker version --format '{{.Client.Version}}' 2>/dev/null), compose $(docker compose version --short))"
else
  fail "install $V1"; echo "$out" | tail -15; exit 1
fi
check "settings file is private (600)" test "$(stat -c %a /etc/envex/envex.env)" = 600
check "secret key generated" grep -qE '^SECRET_KEY_BASE=.{40,}' /etc/envex/envex.env
grep -q 'sudo envex setup' <<<"$out" && ok "install tells what to do next" || fail "install hint"

head -c 24 /dev/urandom | base64 | envex setup --domain pkgtest.example --acme off --console-private \
  --admin-password-stdin --yes >/tmp/setup.log 2>&1 && ok "setup (non-interactive)" || { fail "setup"; tail -15 /tmp/setup.log; }
check "admin password hashed" grep -q '^ENVEX_ADMIN_PASSWORD_HASH=pbkdf2-sha256:' /etc/envex/envex.env
docker rm -f app >/dev/null 2>&1
docker run -d --name app --network envex_edge -l edge.enable=true -l edge.host=app.pkgtest.example -l edge.port=80 traefik/whoami >/dev/null
check "a labelled container gets its route" route app.pkgtest.example
check "doctor finds nothing wrong" envex doctor
envex stop >/dev/null 2>&1; check "stop: no envex containers" test -z "$(docker ps -q --filter label=com.docker.compose.project=envex)"
envex start >/dev/null 2>&1; check "start: route back" route app.pkgtest.example
check "commands need root" bash -c '! su nobody -s /bin/sh -c "envex stop" 2>/dev/null'

if [[ -n $V2 ]]; then
  sum=$(md5sum </etc/envex/envex.env)
  apt-get install -y "/pkg/envex_${V2}_all.deb" >/tmp/up.log 2>&1 && ok "upgrade to $V2" || { fail "upgrade"; tail -15 /tmp/up.log; }
  check "upgrade keeps the settings" test "$sum" = "$(md5sum </etc/envex/envex.env)"
  check "upgrade runs the new images" bash -c "test \$(docker ps --format '{{.Image}}' | grep -c ':$V2\$') = 2"
  check "route after upgrade" route app.pkgtest.example
fi

apt-get remove -y envex >/dev/null 2>&1 && ok "remove" || fail "remove"
check "remove stops envex" test -z "$(docker ps -q --filter label=com.docker.compose.project=envex)"
check "remove keeps the settings" test -s /etc/envex/envex.env
check "remove keeps the data volumes" bash -c 'docker volume ls -q | grep -q ^envex_'
check "remove leaves no files in /opt/envex" test -z "$(find /opt/envex -mindepth 1 2>/dev/null)"

last=$(ls /pkg/envex_*_all.deb | sort -V | tail -1)
apt-get install -y "$last" >/dev/null 2>&1; envex start >/dev/null 2>&1
check "reinstall + start: same settings, route back" route app.pkgtest.example

out=$(apt-get purge -y envex 2>&1)
check "purge" bash -c '! dpkg -s envex >/dev/null 2>&1'
# /etc/envex is a mounted volume here: its contents go, the folder can't.
check "purge deletes the settings" test -z "$(find /etc/envex -mindepth 1 2>/dev/null)"
grep -q 'docker volume rm' <<<"$out" && ok "purge says how to delete the data volumes" || fail "purge volume hint"
docker rm -f app >/dev/null 2>&1

(( fails == 0 )) && echo "deb test: all checks passed" || { echo "deb test: $fails failed"; exit 1; }
TEST
