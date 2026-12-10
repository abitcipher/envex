#!/usr/bin/env bash
# Writes VERSION (or the version given) into everything that carries it:
# control_plane/mix.exs, xds_server/Cargo.toml (+ Cargo.lock), the Helm
# chart's version and appVersion. `--check` only verifies they agree (the
# release scripts run it).
#   scripts/set-version.sh 0.18.1     # set
#   scripts/set-version.sh --check    # verify
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} == --check ]]; then
  v=$(cat VERSION)
  bad=0
  grep -q "^      version: \"$v\"," control_plane/mix.exs || { echo "mix.exs isn't $v" >&2; bad=1; }
  grep -q "^version = \"$v\"" xds_server/Cargo.toml || { echo "Cargo.toml isn't $v" >&2; bad=1; }
  grep -q "^version: $v$" deploy/helm/envex/Chart.yaml || { echo "Chart.yaml version isn't $v" >&2; bad=1; }
  grep -q "^appVersion: \"$v\"$" deploy/helm/envex/Chart.yaml || { echo "Chart.yaml appVersion isn't $v" >&2; bad=1; }
  exit $bad
fi
v=${1:-$(cat VERSION)}
[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || { echo "not a version: $v" >&2; exit 1; }
echo "$v" > VERSION
sed -i -E "s/^      version: \"[^\"]+\",/      version: \"$v\",/" control_plane/mix.exs
sed -i -E "0,/^version = \"[^\"]+\"/s//version = \"$v\"/" xds_server/Cargo.toml
# The lock file's entry for the crate itself.
python3 - "$v" <<'PY'
import re, sys
p = "xds_server/Cargo.lock"
s = open(p).read()
s = re.sub(r'(\[\[package\]\]\nname = "envex-xds"\nversion = )"[^"]+"', r'\1"%s"' % sys.argv[1], s)
open(p, "w").write(s)
PY
sed -i -E "s/^version: .*/version: $v/; s/^appVersion: .*/appVersion: \"$v\"/" deploy/helm/envex/Chart.yaml
echo "version $v"
