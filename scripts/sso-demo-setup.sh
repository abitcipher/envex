#!/usr/bin/env bash
# Makes the secrets of deploy/sso-demo once (all 0600, never printed):
# Authelia's session/storage/JWT secrets, the "demo" user with a random
# password (kept in secrets/demo-password for you to read), and the OpenID
# Connect provider for the console: signing key, HMAC secret, and the envex
# client secret (plain in secrets/oidc-client-secret for envex's
# ENVEX_OIDC_CLIENT_SECRET, its digest for Authelia).
set -euo pipefail
cd "$(dirname "$0")/../deploy/sso-demo"
umask 077
mkdir -p secrets
for s in session storage jwt oidc-hmac; do
  [[ -s secrets/$s ]] || head -c 48 /dev/urandom | base64 | tr -d '\n/+=' > "secrets/$s"
done
if [[ ! -s secrets/users.yml ]]; then
  out=$(docker run --rm authelia/authelia:4.39 authelia crypto hash generate argon2 --random --random.length 24)
  pw=$(sed -n 's/^Random Password: //p' <<<"$out")
  digest=$(sed -n 's/^Digest: //p' <<<"$out")
  [[ -n $pw && $digest == '$argon2id$'* ]] || { echo "could not make a password hash" >&2; exit 1; }
  printf '%s\n' "$pw" > secrets/demo-password
  cat > secrets/users.yml <<YAML
users:
  demo:
    displayname: "Demo User"
    email: demo@example.com
    password: "$digest"
    groups: [demo]
YAML
  unset pw out
  echo "made user demo; password in deploy/sso-demo/secrets/demo-password"
fi
if [[ ! -s secrets/oidc-key.pem ]]; then
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out secrets/oidc-key.pem 2>/dev/null
fi
if [[ ! -s secrets/oidc-client-digest ]]; then
  out=$(docker run --rm authelia/authelia:4.39 authelia crypto hash generate pbkdf2 --variant sha512 --random --random.length 64 --random.charset alphanumeric)
  secret=$(sed -n 's/^Random Password: //p' <<<"$out")
  digest=$(sed -n 's/^Digest: //p' <<<"$out")
  [[ -n $secret && $digest == '$pbkdf2-sha512$'* ]] || { echo "could not make the OIDC client secret" >&2; exit 1; }
  printf '%s' "$secret" > secrets/oidc-client-secret
  printf '%s' "$digest" > secrets/oidc-client-digest
  unset secret out
  echo "made the envex OIDC client; secret in deploy/sso-demo/secrets/oidc-client-secret"
fi
# Authelia runs as root in its container, but keep the files readable to it
# whatever the umask did.
chmod 600 secrets/*
