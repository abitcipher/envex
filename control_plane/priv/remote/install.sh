#!/usr/bin/env bash
# Installs (or updates) this envex remote server's kit here, then starts it.
set -euo pipefail
cd "$(dirname "$0")"
# Envoy runs as uid 101 in its image: it reads the bootstrap; only it may
# read the key.
chmod 755 .; chmod 644 envoy.yaml compose.yaml
mkdir -p wasm; chmod 755 wasm  # Wasm middleware modules for this server
mkdir -p tunnel; chmod 700 tunnel; chmod 600 tunnel/* 2>/dev/null || true  # WireGuard key: root only
chmod 700 tls; chown -R 101:101 tls; chmod 600 tls/tls.key; chmod 644 tls/tls.crt tls/ca.crt
[[ -f .env ]] || printf 'ENVEX_HTTP_BIND=0.0.0.0:80\nENVEX_HTTPS_BIND=0.0.0.0:443\n' > .env
docker compose --env-file .env up -d --build
