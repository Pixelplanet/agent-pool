#!/usr/bin/env bash
# Build the image into the local Docker daemon (linux/amd64); pushes nothing.
#
#   build.sh IMAGE:TAG X.Y.Z
#
# SOURCE_URL and REVISION (optional) become the OCI source and revision labels.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ref=${1:?usage: build.sh IMAGE:TAG X.Y.Z} version=${2:?usage: build.sh IMAGE:TAG X.Y.Z}
args=(--platform linux/amd64 --build-arg "VIBE_VERSION=$version" -t "$ref"
      --label "org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)")
[[ -z ${SOURCE_URL:-} ]] || args+=(--label "org.opencontainers.image.source=$SOURCE_URL")
[[ -z ${REVISION:-} ]] || args+=(--label "org.opencontainers.image.revision=$REVISION")
cd "$HERE"
exec docker build --progress=plain "${args[@]}" .
