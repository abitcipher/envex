#!/usr/bin/env bash
# Sets the console admin password: prompts (no echo), hashes it inside the
# running control_plane (PBKDF2-SHA256), writes ENVEX_ADMIN_PASSWORD_HASH to
# .env and restarts the control plane. The password never appears on a
# command line or in shell history. Changing it signs every session out.
#   scripts/admin-password.sh          (in the repo root, where .env lives)
set -euo pipefail
cd "$(dirname "$0")/.."
DC=(docker compose --env-file .env -f deploy/compose.yaml)

read -rsp "New console password (12+ characters): " pw; echo
read -rsp "Type it again: " pw2; echo
[[ "$pw" == "$pw2" ]] || { echo "The two entries differ; nothing changed." >&2; exit 1; }
(( ${#pw} >= 12 )) || { echo "Use at least 12 characters." >&2; exit 1; }

# The VM may print runtime notices too; keep only the hash line.
hash=$(printf '%s' "$pw" | "${DC[@]}" exec -T control_plane bin/envex eval 'Envex.Auth.hash_stdin()' \
  | grep -E '^pbkdf2-sha256:[0-9]+:[A-Za-z0-9_-]+:[A-Za-z0-9_-]+$' | tail -1 || true)
unset pw pw2
[[ -n $hash ]] || { echo "Hashing failed; .env not changed." >&2; exit 1; }

touch .env && chmod 600 .env
if grep -q '^ENVEX_ADMIN_PASSWORD_HASH=' .env; then
  sed -i "s|^ENVEX_ADMIN_PASSWORD_HASH=.*|ENVEX_ADMIN_PASSWORD_HASH=$hash|" .env
else
  echo "ENVEX_ADMIN_PASSWORD_HASH=$hash" >> .env
fi
"${DC[@]}" up -d control_plane >/dev/null
echo "Password set (user: ${ENVEX_ADMIN_USER:-admin}). The console now requires signing in."
