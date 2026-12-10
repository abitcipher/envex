#!/bin/sh
# Keeps wg0 (in Envoy's network namespace) configured from $DIR/wg0.conf and
# $DIR/address, and follows changes (servers added or revoked). Without the
# files it waits (the tunnel is off).
set -u
DIR=${ENVEX_TUNNEL_DIR:-/etc/envex/tunnel}

apply() {
  ip link show wg0 >/dev/null 2>&1 || ip link add wg0 type wireguard || return 1
  wg syncconf wg0 "$DIR/wg0.conf" || return 1
  ip address replace "$(cat "$DIR/address")" dev wg0 || return 1
  ip link set wg0 up
}

last=""
while :; do
  # Envoy was restarted: this namespace lost its network. Exit, so Docker
  # restarts the sidecar in Envoy's new one.
  if ! ip link show eth0 >/dev/null 2>&1; then
    echo "tunnel: Envoy's network is gone; restarting"
    exit 1
  fi
  if [ -f "$DIR/wg0.conf" ] && [ -f "$DIR/address" ]; then
    now=$(cat "$DIR/wg0.conf" "$DIR/address" | md5sum)
    if [ "$now" != "$last" ]; then
      if apply; then
        echo "tunnel: up as $(cat "$DIR/address"), $(grep -c '^\[Peer\]' "$DIR/wg0.conf") peer(s)"
        last=$now
      else
        echo "tunnel: couldn't apply the configuration; retrying"
      fi
    fi
  fi
  sleep 5
done
