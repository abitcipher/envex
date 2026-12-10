#!/usr/bin/env bash
# Issues a certificate for remote server NAME and writes its kit (Envoy
# bootstrap, compose file, certificates, install.sh) to OUT (default
# remote-kits/NAME, gitignored). Copy OUT to the server and run install.sh
# there. Run on the main server (where envex runs). Issuing again replaces
# the server's certificate; the old kit stops working.
#   scripts/remote-kit.sh eu-2
set -euo pipefail
cd "$(dirname "$0")/.."
name=${1:?usage: scripts/remote-kit.sh NAME [OUT]}
out=${2:-remote-kits/$name}
[[ $name =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || { echo "server names are lowercase letters, digits and -" >&2; exit 1; }
tmp=/tmp/envex-kit-$name-$$
res=$(docker exec envex-control_plane-1 bin/envex rpc "case Envex.Remote.kit(\"$name\", \"$tmp\") do {:ok, _} -> IO.puts(\"kit:ok\"); {:error, e} -> IO.puts(\"kit:\" <> inspect(e)) end" 2>/dev/null | sed -n 's/^kit://p')
[[ $res == ok ]] || { echo "envex refused: $res" >&2; exit 1; }
umask 077; rm -rf "$out"; mkdir -p "$out"
docker cp "envex-control_plane-1:$tmp/." "$out/" >/dev/null
docker exec envex-control_plane-1 rm -rf "$tmp"
chmod 700 "$out" "$out/tls"; chmod 600 "$out/tls/tls.key"
echo "kit for server $name in $out: copy it to the server, then run ./install.sh there"
