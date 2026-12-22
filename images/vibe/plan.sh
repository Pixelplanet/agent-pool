#!/usr/bin/env bash
# Decides what a run of .github/workflows/vibe-image.yml does; prints key=value lines (for $GITHUB_OUTPUT).
# publish.sh asks again right before it pushes.
#   image=ghcr.io/<owner>/vibe-image  version=x.y.z  build=true|false  move_latest=true|false
#
# Input (environment):
#   OWNER      the GitHub account the image belongs to (lowercased here)
#   VERSION    the release to build; empty = the newest stable one on PyPI
#   REBUILD    true = build even when the version's tag exists (the tag then moves to a new digest)
#   REGISTRY_USER, REGISTRY_TOKEN   optional, see published-tags.sh
#   TAGS_FILE  read the published tags from this file instead of the registry (tests)
#
# Rules: an existing x.y.z tag is only rebuilt when REBUILD=true; :latest moves only to a version at least as
# new as every published one. If the registry cannot be read the run fails instead of guessing; with REBUILD=true
# an "access denied" counts as "not published yet", but then only the newest release on PyPI may become :latest.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
owner=${OWNER:?OWNER is not set}; owner=${owner,,}
[[ $owner =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "plan.sh: invalid OWNER" >&2; exit 2; }
image=ghcr.io/$owner/vibe-image
rebuild=${REBUILD:-false}
[[ $rebuild == true || $rebuild == false ]] || { echo "plan.sh: REBUILD must be true or false" >&2; exit 2; }

if [[ -n ${VERSION:-} ]]; then version=$("$BASH" "$HERE/latest-version.sh" --check "$VERSION")
else version=$("$BASH" "$HERE/latest-version.sh"); fi

may_be_latest=true
if [[ -n ${TAGS_FILE:-} ]]; then tags=$(cat -- "$TAGS_FILE")
else
  rc=0; tags=$("$BASH" "$HERE/published-tags.sh" "$image") || rc=$?
  if (( rc == 3 )) && [[ $rebuild == true ]]; then
    # ghcr.io says "denied" for a package that does not exist yet, but maybe also for a while for one that does
    # (throttling, an auth problem). Its tags are unknown then, so an older release must not take :latest.
    echo "plan.sh: $image is not readable; treating it as not published yet" >&2; tags=""
    newest_release=$("$BASH" "$HERE/latest-version.sh")
    [[ $version == "$newest_release" ]] || may_be_latest=false
  elif (( rc != 0 )); then
    echo "plan.sh: cannot tell which versions are published. First publish: run the workflow by hand with force (images/README.md)." >&2
    exit 1
  fi
fi

build=true
if grep -qxF -- "$version" <<<"$tags" && [[ $rebuild != true ]]; then build=false; fi
newest=$( { grep -xE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$tags" || true; echo "$version"; } | sort -V | tail -n 1)
move_latest=false; [[ $newest != "$version" ]] || move_latest=$may_be_latest

printf 'image=%s\nversion=%s\nbuild=%s\nmove_latest=%s\n' "$image" "$version" "$build" "$move_latest"
