#!/usr/bin/env bash
# systemd test for the envex .deb: a Debian cloud image booted with QEMU
# (software emulation: no /dev/kvm, no privileges) inside a plain
# container. Checks what containers can't: envex.service enabled by setup,
# systemctl restart/stop/start, envex back after a reboot, the upgrade's
# restart through systemd, and removal disabling the service.
#
# Long runs: start it detached, e.g.
#   setsid nohup scripts/deb-vm-test.sh DIR </dev/null >vm-test.log 2>&1 &
# Run it on a server's Docker: it is slow (emulation: 30-60 min) and keeps
# 3 CPUs busy. Everything is named pkgtest-vm and removed at the end, except
# the downloaded cloud image (volume pkgtest-vm-cache) for the next run.
#
#   scripts/deb-vm-test.sh DIR [IMAGE_URL]
# DIR holds envex_<v>_all.deb, optionally a newer envex_<v2>_all.deb and
# envex-images.tar.gz (as for scripts/deb-test.sh).
set -euo pipefail
dir=$(realpath "$1")
url=${2:-https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2}
n=pkgtest-vm

cleanup() { docker rm -f "$n" >/dev/null 2>&1 || true; }
cleanup; trap cleanup EXIT
docker run -d --name "$n" -v "$dir:/pkg:ro" -v "$n-cache:/cache" debian:trixie sleep infinity >/dev/null
# The container part runs from a file: on stdin, ssh would read it away.
sed -n '/^# --- in the container ---$/,$p' "$0" | docker exec -i "$n" sh -c 'cat > /run-test.sh'
docker exec -e URL="$url" "$n" bash /run-test.sh
exit $?

# --- in the container ---
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "...  installing QEMU in the container"
apt-get update -qq >/dev/null
apt-get install -y -qq qemu-system-x86 qemu-utils genisoimage openssh-client curl >/dev/null 2>&1
[[ -s /cache/base.qcow2 ]] || echo "...  downloading $URL"
[[ -s /cache/base.qcow2 ]] || { curl -fsSL "$URL" -o /cache/base.part && mv /cache/base.part /cache/base.qcow2; } || { echo "FAIL download"; exit 1; }
mkdir -p /vm && cd /vm
qemu-img create -q -f qcow2 -F qcow2 -b /cache/base.qcow2 disk.qcow2 20G
ssh-keygen -q -t ed25519 -N '' -f key
cat > user-data <<EOF
#cloud-config
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: ["$(cat key.pub)"]
EOF
printf 'instance-id: envex-vm\nlocal-hostname: envex-vm\n' > meta-data
genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data

boot() {
  qemu-system-x86_64 -accel tcg,thread=multi -cpu max -smp 3 -m 4096 \
    -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,media=cdrom \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
    -display none -serial file:serial.log -daemonize -pidfile qemu.pid
}
SSH=(ssh -p 2222 -i key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 debian@127.0.0.1)
wait_ssh() { for _ in $(seq 180); do "${SSH[@]}" true </dev/null 2>/dev/null && return 0; sleep 5; done; echo "FAIL the VM didn't answer on SSH"; tail -20 serial.log; exit 1; }
g() { "${SSH[@]}" sudo "$@"; }   # a command in the VM as root

echo "...  booting the VM (emulated: minutes)"
t0=$(date +%s); boot; wait_ssh
echo "ok   VM up: $(g cat /etc/os-release </dev/null | sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p') with $(g systemctl --version </dev/null | head -1) ($(( $(date +%s) - t0 ))s)"
# /var/tmp, not /tmp: Debian 13 empties /tmp on reboot.
scp -q -P 2222 -i key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR /pkg/envex_*_all.deb /pkg/envex-images.tar.gz debian@127.0.0.1:/var/tmp/ 2>/dev/null \
  || scp -q -P 2222 -i key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR /pkg/envex_*_all.deb debian@127.0.0.1:/var/tmp/

echo "...  installing and testing (emulated: slow)"
g bash -s <<'GUEST'
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
fails=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi; }
route() { for _ in $(seq 120); do curl -fsS -m 5 -H "Host: app.vmtest.example" http://127.0.0.1/ 2>/dev/null | grep -q ^Hostname && return 0; sleep 5; done; return 1; }
mapfile -t debs < <(ls /var/tmp/envex_*_all.deb | sort -V)
v() { basename "$1" | sed 's/^envex_\(.*\)_all.deb$/\1/'; }
V1=$(v "${debs[0]}"); V2=""; (( ${#debs[@]} > 1 )) && V2=$(v "${debs[-1]}")
echo "$V2" > /var/tmp/v2

apt-get update -qq >/dev/null
apt-get install -y -qq "${debs[0]}" >/var/tmp/install.log 2>&1 && ok "install $V1 with apt (Docker $(docker version --format '{{.Server.Version}}'))" || { fail "install"; tail -20 /var/tmp/install.log; exit 1; }
check "docker.service running (systemd)" systemctl is-active docker
check "envex.service installed, not yet enabled" bash -c '! systemctl is-enabled envex'
if [[ -f /var/tmp/envex-images.tar.gz ]]; then
  gunzip -c /var/tmp/envex-images.tar.gz | docker load >/dev/null
  [[ -n $V2 ]] && for i in control-plane xds-server; do docker tag "ghcr.io/abitcipher/envex-$i:$V1" "ghcr.io/abitcipher/envex-$i:$V2"; done
fi
head -c 24 /dev/urandom | base64 | envex setup --domain vmtest.example --acme off --console-private --admin-password-stdin --yes >/var/tmp/setup.log 2>&1 \
  && ok "setup" || { fail "setup"; tail -20 /var/tmp/setup.log; }
check "setup enabled envex.service" systemctl is-enabled envex
check "envex.service active" systemctl is-active envex
docker run -d -q --name app --restart unless-stopped --network envex_edge -l edge.enable=true -l edge.host=app.vmtest.example -l edge.port=80 traefik/whoami >/dev/null
check "route" route
systemctl restart envex; check "systemctl restart: route back" route
systemctl stop envex; check "systemctl stop: no envex containers" test -z "$(docker ps -q --filter label=com.docker.compose.project=envex)"
systemctl start envex; check "systemctl start: route back" route
exit $fails
GUEST
fails=$?

echo "...  rebooting the VM"
g systemctl reboot >/dev/null 2>&1 || true
sleep 20; wait_ssh
g bash -s <<'GUEST'
set -uo pipefail
fails=0
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi; }
route() { for _ in $(seq 120); do curl -fsS -m 5 -H "Host: app.vmtest.example" http://127.0.0.1/ 2>/dev/null | grep -q ^Hostname && return 0; sleep 5; done; return 1; }
export DEBIAN_FRONTEND=noninteractive
check "after reboot: envex.service active" bash -c 'for _ in $(seq 60); do systemctl is-active envex && exit 0; sleep 5; done; exit 1'
check "after reboot: route back" route
V2=$(cat /var/tmp/v2)
if [[ -n $V2 ]]; then
  apt-get install -y -qq "/var/tmp/envex_${V2}_all.deb" >/var/tmp/up.log 2>&1 && ok "upgrade to $V2" || { fail "upgrade"; tail -20 /var/tmp/up.log; }
  check "upgrade: service still active" systemctl is-active envex
  check "upgrade runs the new images" bash -c "test \$(docker ps --format '{{.Image}}' | grep -c ':$V2\$') = 2"
  check "route after upgrade" route
fi
apt-get remove -y -qq envex >/dev/null 2>&1 && ok "remove" || fail "remove"
check "remove: service gone or inactive" bash -c '! systemctl is-active envex'
check "remove: no envex containers" test -z "$(docker ps -q --filter label=com.docker.compose.project=envex)"
apt-get purge -y -qq envex >/dev/null 2>&1; check "purge: /etc/envex deleted" test ! -e /etc/envex
check "purge: no envex unit left" bash -c '! systemctl cat envex >/dev/null 2>&1'
exit $fails
GUEST
fails=$((fails + $?))

kill "$(cat qemu.pid)" 2>/dev/null || true
(( fails == 0 )) && echo "vm test: all checks passed" || { echo "vm test: $fails failed"; exit 1; }
