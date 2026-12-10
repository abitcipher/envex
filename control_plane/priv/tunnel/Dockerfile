# envex's WireGuard sidecar: runs in Envoy's network namespace and keeps the
# tunnel interface (wg0) set up from /etc/envex/tunnel (written by envex on
# the main server, by the kit on remote ones).
FROM alpine:3.20
RUN apk add --no-cache wireguard-tools-wg iproute2
COPY tunnel.sh /usr/local/bin/tunnel.sh
ENTRYPOINT ["/bin/sh", "/usr/local/bin/tunnel.sh"]
