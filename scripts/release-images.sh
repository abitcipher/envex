#!/usr/bin/env bash
# Builds envex's release images for VERSION, tagged
#   $REGISTRY/envex-control-plane:<version>
#   $REGISTRY/envex-xds-server:<version>
#   $REGISTRY/envex-tunnel:<version>
# for this machine's architecture. With --push they are pushed (and
# PLATFORMS, e.g. linux/amd64,linux/arm64, builds several at once with
# buildx; other architectures need QEMU and are slow; the GitHub workflow
# .github/workflows/release-images.yml builds both natively).
#   scripts/release-images.sh                 # build, local only
#   scripts/release-images.sh --push          # build and push
set -euo pipefail
cd "$(dirname "$0")/.."
REGISTRY=${REGISTRY:-ghcr.io/abitcipher}
push=0; [[ ${1:-} == --push ]] && push=1
scripts/set-version.sh --check
v=$(cat VERSION)
rev=$(git rev-parse HEAD 2>/dev/null || echo unknown)
labels=(--label "org.opencontainers.image.source=https://github.com/abitcipher/envex"
        --label "org.opencontainers.image.version=$v"
        --label "org.opencontainers.image.revision=$rev"
        --label "org.opencontainers.image.licenses=MIT")

build() { # build <image> <dockerfile> <context>
  local tag="$REGISTRY/$1:$v"
  if [[ -n ${PLATFORMS:-} ]]; then
    (( push )) || { echo "PLATFORMS needs --push (a multi-arch image can't be loaded locally)" >&2; exit 1; }
    docker buildx build --platform "$PLATFORMS" "${labels[@]}" -f "$2" -t "$tag" --push "$3"
  else
    docker build -q "${labels[@]}" -f "$2" -t "$tag" "$3" >/dev/null
    (( push )) && docker push -q "$tag" >/dev/null
  fi
  echo "$tag"
}
build envex-xds-server xds_server/Dockerfile .
build envex-control-plane control_plane/Dockerfile control_plane
build envex-tunnel control_plane/priv/tunnel/Dockerfile control_plane/priv/tunnel
