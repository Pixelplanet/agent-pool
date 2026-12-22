#!/usr/bin/env bash
# Build YOUR OWN private agy kit and push it to YOUR OWN private Docker Hub repository.
# .github/workflows/agy-kit.yml runs these steps in order; each also works on a workstation.
#
#   agy-kit.sh config   is a Docker Hub account configured? (configured=true|false)
#   agy-kit.sh plan     guard the repository, work out the tag, decide whether to build (build=true|false, tag=...)
#   agy-kit.sh smoke    build the recipe's build stage and run `agy --version` in it (no credentials, no push)
#   agy-kit.sh push     guard again, sign in, build the kit and push it, print the digest
#
# Environment: DOCKERHUB_USERNAME, DOCKERHUB_TOKEN (Read & Write access token), AGY_KIT_REPO
# (NAMESPACE/NAME, default <username>/agent-pool-agy-mixin), FORCE=true (rebuild an existing tag),
# AGY_KIT_TAG (push: the tag plan decided on). Run update-pin.sh first for the newest agy.
# `push` signs in to Docker Hub and out again, so the token does not stay stored. On a workstation this
# replaces and then ends your own Docker Hub session: run `docker login` again afterwards.
set +x
set -euo pipefail

CI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT="$(dirname "$CI_DIR")"
repo=${AGY_KIT_REPO:-}
[[ -n $repo || -z ${DOCKERHUB_USERNAME:-} ]] || repo="$DOCKERHUB_USERNAME/agent-pool-agy-mixin"

say()     { printf '%s\n' "$*"; if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; fi; }
output()  { printf '%s\n' "$1"; if [[ -n ${GITHUB_OUTPUT:-} ]]; then printf '%s\n' "$1" >> "$GITHUB_OUTPUT"; fi; }
die()     { echo "agy-kit: $*" >&2; exit 1; }

agy_version() {
  bash "$KIT/update-pin.sh" --check >&2 || return 1
  sed -n 's/^AGY_VERSION=//p' "$KIT/agy.pin" | head -n1
}
kit_tag() {
  local agy kit
  agy=$(agy_version) || die "agy.pin is not valid"
  kit=$(sed -n 's/^version: *"\([0-9][0-9.]*\)" *$/\1/p' "$KIT/agy-mixin.yaml")
  [[ $kit =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no x.y.z version in agy-mixin.yaml"
  echo "$agy-kit$kit"
}

case ${1:-} in
  config)
    if [[ -n ${DOCKERHUB_USERNAME:-} && -n ${DOCKERHUB_TOKEN:-} ]]; then output configured=true
    else
      output configured=false
      say "### agy kit: skipped"
      say "Nothing was built. This workflow only builds when the repository variable \`DOCKERHUB_USERNAME\` and the secret \`DOCKERHUB_TOKEN\` are both set. See kits/antigravity-mixin/README.md, \"Route 2b\"."
    fi;;
  plan)
    bash "$CI_DIR/hub-guard.sh" private "$repo"
    tag=$(kit_tag)
    state=$(bash "$CI_DIR/hub-guard.sh" tag "$repo" "$tag")
    output "tag=$tag"
    if [[ $state == exists && ${FORCE:-} != true ]]; then
      output build=false
      say "### agy kit: up to date"
      say "\`docker.io/$repo:$tag\` already exists; nothing was built. (A changed recipe needs a new \`version:\` in agy-mixin.yaml; or run the workflow by hand with \"force\".)"
    else
      output build=true
    fi;;
  smoke)
    version=$(agy_version) || die "agy.pin is not valid"
    image="agy-kit-smoke:$version-$$"
    trap 'docker image rm -f "$image" >/dev/null 2>&1 || true' EXIT
    docker buildx build --platform linux/amd64 --target build --load --provenance=false \
      -t "$image" -f "$KIT/agy-mixin.dockerfile" "$KIT"
    got=$(docker run --rm --network none --platform linux/amd64 --entrypoint agy "$image" --version </dev/null)
    [[ " ${got//$'\n'/ } " == *" $version "* ]] || die "smoke test: agy --version says '$got', the pin says $version"
    echo "agy-kit: smoke test ok: agy $version";;
  push)
    tag=${AGY_KIT_TAG:-$(kit_tag)}
    [[ $tag == "$(kit_tag)" ]] || die "AGY_KIT_TAG '$tag' does not match the pin and the kit version"
    # The last thing before the push: the repository exists and is private, or nothing leaves this machine.
    bash "$CI_DIR/hub-guard.sh" private "$repo"
    tmp=$(mktemp -d)
    # No registry argument: the CLI stores the login under https://index.docker.io/v1/, and
    # `docker logout docker.io` reports success but leaves that entry in place.
    trap 'docker logout >/dev/null || echo "agy-kit: WARNING: docker logout failed; the token may still be stored" >&2; rm -rf "${tmp:?}"' EXIT
    printf '%s' "$DOCKERHUB_TOKEN" | docker login --username "$DOCKERHUB_USERNAME" --password-stdin >/dev/null
    # No attestations: they would wrap the kit in an index with an extra "unknown/unknown" manifest, and
    # sbx pulls this digest as a kit artifact. The build's inputs are pinned in agy.pin and the recipe,
    # and nobody but the owner can read the repository. No cache export either: it would hold agy.
    docker buildx build "$KIT" -f "$KIT/agy-mixin.yaml" --platform linux/amd64 \
      --provenance=false --sbom=false --metadata-file "$tmp/metadata.json" \
      -t "docker.io/$repo:$tag" --push
    digest=$(jq -er '."containerimage.digest" | strings' "$tmp/metadata.json") || die "pushed, but the build reported no digest"
    [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "pushed, but the build reported an unexpected digest"
    say "### agy kit: pushed \`$tag\`"
    say "Digest: \`$digest\`"
    say ""
    say "Servers keep their current build until you change this line in \`/etc/agent-pool/config\`:"
    say ""
    say '```'
    say "AGY_SBX_KIT=docker.io/$repo@$digest"
    say '```';;
  *) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2;;
esac
