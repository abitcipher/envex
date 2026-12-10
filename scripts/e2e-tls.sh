#!/usr/bin/env bash
# HTTPS end to end: a container labelled edge.tls=true gets a certificate by
# ACME HTTP-01 through Envoy, then is served over HTTPS with a redirect.
#   TLS_HOST=<host> TLS_CA=pebble|staging|public scripts/e2e-tls.sh
#     pebble   local Pebble CA (`just pebble-up`): issuer must say Pebble.
#              (Pebble makes a new root on every start, so the chain isn't
#              verified; certificates on disk may predate the running Pebble.)
#     staging  Let's Encrypt staging: untrusted root, issuer must say STAGING
#     public   a publicly trusted CA (Let's Encrypt production)
set -euo pipefail
cd "$(dirname "$0")/.."
HOST=${TLS_HOST:?set TLS_HOST}
CA=${TLS_CA:-public}
TIMEOUT=${TLS_TIMEOUT:-120}
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
trap 'docker rm -f envex-e2e-tls >/dev/null 2>&1 || true' EXIT

case $CA in
  pebble | staging) TLS=(-k) ;;
  public) TLS=() ;;
  *) fail "TLS_CA must be pebble, staging or public" ;;
esac
https() { curl -s --max-time 3 "${TLS[@]}" --resolve "$HOST:443:127.0.0.1" "$@"; }

docker rm -f envex-e2e-tls >/dev/null 2>&1 || true
docker run -d --name envex-e2e-tls --network envex_edge -l edge.enable=true -l "edge.host=$HOST" \
  -l edge.port=80 -l edge.tls=true traefik/whoami >/dev/null

t0=$(date +%s)
until https -o /dev/null "https://$HOST/" 2>/dev/null; do
  (( $(date +%s) - t0 < TIMEOUT )) || fail "no valid HTTPS for $HOST after ${TIMEOUT}s (see the Certificates page / control_plane logs)"
  sleep 1
done
ok "certificate issued and served for $HOST in $(( $(date +%s) - t0 ))s"

body=$(https "https://$HOST/")
grep -q "^Hostname:" <<<"$body" || fail "HTTPS did not reach the app"
grep -qi "^X-Forwarded-Proto: https" <<<"$body" || fail "app was not told the request was HTTPS"
ok "HTTPS reaches the app (X-Forwarded-Proto: https)"

issuer=$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$HOST" 2>/dev/null | openssl x509 -noout -issuer)
case $CA in
  pebble) grep -qi pebble <<<"$issuer" || fail "expected a Pebble issuer, got: $issuer" ;;
  staging) grep -qi staging <<<"$issuer" || fail "expected a staging issuer, got: $issuer" ;;
esac
ok "issuer: ${issuer#issuer=}"

loc=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $HOST" "http://127.0.0.1/path?q=1")
[[ $loc == "301 https://$HOST/path?q=1" ]] || fail "HTTP should redirect to HTTPS, got: $loc"
ok "HTTP → HTTPS redirect keeps path and query"

h2=$(https -o /dev/null -w '%{http_version}' --http2 "https://$HOST/")
[[ $h2 == 2 ]] || fail "expected HTTP/2 over TLS (ALPN), got $h2"
ok "HTTP/2 negotiated by ALPN"

unknown=$(echo | openssl s_client -connect 127.0.0.1:443 -servername "unknown.invalid" 2>&1 | grep -c "BEGIN CERTIFICATE" || true)
[[ $unknown == 0 ]] || fail "a certificate was served for an unknown SNI name"
ok "unknown SNI gets no certificate"

if curl -s 127.0.0.1:9901/config_dump?resource=dynamic_active_secrets | grep -q "BEGIN .*PRIVATE KEY"; then
  fail "private key visible in Envoy's config dump"
fi
ok "private key never in Envoy's config dump (file reference only)"
echo "e2e-tls: all checks passed"
