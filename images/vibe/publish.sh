#!/usr/bin/env bash
# Push a built and tested image and say how a server uses it. Needs a prior `docker login ghcr.io`.
#
#   publish.sh LOCAL_IMAGE X.Y.Z
#
# Whether to push at all, where to, and whether :latest moves is decided here by plan.sh, from the registry as it
# is now: an earlier answer may be stale (GitHub's "Re-run failed jobs" keeps the old one). plan.sh reads OWNER,
# REBUILD, REGISTRY_USER and REGISTRY_TOKEN from the environment.
# The text goes to $GITHUB_STEP_SUMMARY when set, else to stdout.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
usage="usage: publish.sh LOCAL_IMAGE X.Y.Z"
local_image=${1:?$usage} version=${2:?$usage}
[[ $# == 2 && $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "$usage" >&2; exit 2; }

plan=$(VERSION=$version "$BASH" "$HERE/plan.sh")
printf '%s\n' "$plan"
image=$(sed -n 's/^image=//p' <<<"$plan") build=$(sed -n 's/^build=//p' <<<"$plan") move_latest=$(sed -n 's/^move_latest=//p' <<<"$plan")
if [[ $build != true ]]; then
  msg="Nothing pushed: $image:$version has been published in the meantime (rebuild it with force)."
  echo "$msg"; [[ -z ${GITHUB_STEP_SUMMARY:-} ]] || echo "$msg" >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

# :latest first: if a push fails half-way, the x.y.z tag is still missing and the next scheduled run retries.
tags=("$version"); [[ $move_latest != true ]] || tags=(latest "$version")
for t in "${tags[@]}"; do
  docker tag "$local_image" "$image:$t"
  out=$(docker push "$image:$t" 2>&1) || { printf '%s\n' "$out" >&2; exit 1; }
  printf '%s\n' "$out" | tail -n 2
done
digest=$(grep -oE 'digest: sha256:[0-9a-f]{64}' <<<"$out" | tail -n 1 | cut -d' ' -f2) || true
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "publish.sh: pushed, but found no digest in docker's output" >&2; exit 1; }

public=yes; env -u REGISTRY_USER -u REGISTRY_TOKEN "$BASH" "$HERE/published-tags.sh" "$image" >/dev/null 2>&1 || public=no
{
  echo "### Published $image:$version"
  echo
  if [[ $move_latest == true ]]; then echo "\`:latest\` now points at it."; else echo "\`:latest\` was not moved (a newer version exists)."; fi
  echo
  echo "To use it on a server, set in \`/etc/agent-pool/config\` and then run \`agentctl vibe status --smoke\` as the pool user:"
  # shellcheck disable=SC2016
  printf '\n```\nVIBE_SBX_TEMPLATE=%s@%s\nVIBE_VERSION=%s\n```\n' "$image" "$digest" "$version"
  if [[ $public == no ]]; then
    printf '\n**The package could not be read anonymously.** If this is its first publish, make it public once in the package settings (images/README.md); until then servers cannot pull it.\n'
  fi
} | if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then cat >> "$GITHUB_STEP_SUMMARY"; else cat; fi
