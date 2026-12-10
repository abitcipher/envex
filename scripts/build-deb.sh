#!/usr/bin/env bash
# Builds dist/envex_<version>_all.deb: envex for Debian and Ubuntu as a
# Docker Compose stack of the release images (scripts/release-images.sh).
# The package holds no binaries, so one .deb serves amd64 and arm64.
#   scripts/build-deb.sh [VERSION]
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/set-version.sh --check
v=${1:-$(cat VERSION)}
deb_v=${v//-/\~}   # 0.18.0-rc1 → 0.18.0~rc1 (sorts before 0.18.0)
out=dist
stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
r=$stage/root
P=packaging/deb

install -d "$r/DEBIAN" "$r/opt/envex/deploy/envoy" "$r/opt/envex/scripts" \
  "$r/usr/bin" "$r/usr/lib/systemd/system" "$r/usr/share/envex" "$r/usr/share/doc/envex"

# The stack: compose file without build:, release images, Envoy's bootstrap.
scripts/compose-release.py "$r/opt/envex/deploy" "$v" >/dev/null
install -m 0644 deploy/envoy/envoy.yaml "$r/opt/envex/deploy/envoy/envoy.yaml"
install -m 0755 scripts/compose-tcp.sh scripts/remote-kit.sh "$r/opt/envex/scripts/"
install -m 0755 "$P/envex" "$r/usr/bin/envex"
install -m 0644 "$P/envex.service" "$r/usr/lib/systemd/system/envex.service"

# Settings: the header, and every option from .env.example, commented out.
install -m 0644 "$P/envex.env.head" "$r/usr/share/envex/envex.env.head"
{
  echo "# ── all options (from .env.example; uncomment to use) ──"
  sed -E 's/^([A-Z][A-Z0-9_]*=)/# \1/' .env.example
} > "$r/usr/share/envex/envex.env.options"
chmod 0644 "$r/usr/share/envex/envex.env.options"

# Docs.
install -m 0644 "$P/copyright" "$r/usr/share/doc/envex/copyright"
install -m 0644 "$P/README.Debian" "$r/usr/share/doc/envex/README.Debian"
{
  echo "envex ($deb_v) stable; urgency=medium"
  echo
  echo "  * Release $v. See https://github.com/abitcipher/envex/releases"
  echo
  echo " -- aBitCipher <artcomplect@gmail.com>  $(LC_ALL=C date -R)"
} | gzip -9n > "$r/usr/share/doc/envex/changelog.gz"

for f in postinst prerm postrm; do install -m 0755 "$P/$f" "$r/DEBIAN/$f"; done
size=$(du -sk --exclude=DEBIAN "$r" | cut -f1)
cat > "$r/DEBIAN/control" <<CONTROL
Package: envex
Version: $deb_v
Architecture: all
Maintainer: aBitCipher <artcomplect@gmail.com>
Installed-Size: $size
Depends: docker.io (>= 20.10) | docker-ce (>= 20.10), docker-compose-v2 | docker-compose-plugin | docker-compose (>= 2.17), coreutils, gawk | mawk
Recommends: curl, iproute2
Section: net
Priority: optional
Homepage: https://github.com/abitcipher/envex
Description: Envoy edge proxy for Docker containers, configured by labels
 envex routes HTTP(S), TCP and UDP traffic to Docker containers (and
 servers outside Docker) from labels, route files or a visual editor:
 certificates from Let's Encrypt, IP allow-lists, sign-in, rate limits,
 several servers and Kubernetes. A web console shows routes and traffic.
 .
 It runs as a Docker Compose stack of envex's release images (Envoy, the
 xDS server and the control plane); "sudo envex setup" configures and
 starts it.
CONTROL

# Plain modes whatever the umask: 0755 for directories and scripts, 0644 for the rest.
find "$r" -path "$r/DEBIAN" -prune -o -type d -exec chmod 0755 {} + -o -type f ! -perm -u+x -exec chmod 0644 {} +
mkdir -p "$out"
deb=$out/envex_${deb_v}_all.deb
dpkg-deb --root-owner-group -Zxz --build "$r" "$deb" >/dev/null
echo "$deb"
