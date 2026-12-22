#!/usr/bin/env bash
# Docker Hub safety guard for the agy kit. The kit contains Google's agy binary, which must not be
# redistributed, and Docker Hub creates a missing repository on push with the namespace's default
# privacy (which may be public). So nothing is pushed unless this script has confirmed that the
# repository already exists and is private. It fails closed: any answer it does not fully understand
# is a refusal.
#
#   hub-guard.sh private NAMESPACE/NAME       exit 0 only if the repository exists and is private
#   hub-guard.sh tag     NAMESPACE/NAME TAG   print "exists" or "absent"; any other answer is an error
#
# Environment: DOCKERHUB_USERNAME, DOCKERHUB_TOKEN (a personal access token). Needs bash, curl, jq.
# API: https://docs.docker.com/reference/api/hub/latest/ (POST /v2/auth/token, then
# GET /v2/namespaces/{namespace}/repositories/{repository}[/tags/{tag}]). Tests: test-ci.sh.
set +x
set -euo pipefail

API=https://hub.docker.com/v2
die() { echo "hub-guard: REFUSED: $*" >&2; exit 1; }

mode=${1:-} repo=${2:-} tag=${3:-}
[[ $mode == private || $mode == tag ]] || { echo "usage: hub-guard.sh private NS/NAME | tag NS/NAME TAG" >&2; exit 2; }
# No dots in the namespace: "ghcr.io/name" must never pass for a Docker Hub repository.
[[ $repo =~ ^[a-z0-9_-]+/[a-z0-9]+([._-]+[a-z0-9]+)*$ ]] || die "not a Docker Hub NAMESPACE/NAME (lower case): '$repo'"
[[ $mode == private || $tag =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || die "not a valid tag: '$tag'"
[[ -n ${DOCKERHUB_USERNAME:-} && -n ${DOCKERHUB_TOKEN:-} ]] || die "DOCKERHUB_USERNAME and DOCKERHUB_TOKEN must be set"
export DOCKERHUB_USERNAME DOCKERHUB_TOKEN
command -v jq >/dev/null || die "jq is required"
ns=${repo%%/*} name=${repo#*/}

umask 077
tmp=$(mktemp -d); trap 'rm -rf "${tmp:?}"' EXIT

# request OUT CURL-ARGS...: print the HTTP status. No redirects; secrets never go into argv.
request() {
  local out=$1; shift
  curl -q -sS --proto '=https' --max-redirs 0 --connect-timeout 10 --max-time 30 --retry 2 \
    --max-filesize 1048576 -o "$out" -w '%{http_code}' "$@"
}
# one_object FILE FILTER ARGS...: the file holds exactly one JSON object and FILTER is true for it.
one_object() {
  local file=$1 filter=$2; shift 2
  jq -es "$@" "length == 1 and (.[0] | type == \"object\" and ($filter))" "$file" >/dev/null 2>&1
}

code=$(jq -n '{identifier: env.DOCKERHUB_USERNAME, secret: env.DOCKERHUB_TOKEN}' \
       | request "$tmp/auth" -X POST -H 'Content-Type: application/json' --data-binary @- "$API/auth/token") \
  || die "could not reach the Docker Hub API to sign in"
[[ $code == 200 ]] || die "Docker Hub sign-in answered HTTP $code (check DOCKERHUB_USERNAME and DOCKERHUB_TOKEN)"
one_object "$tmp/auth" '.access_token | type == "string"' || die "Docker Hub sign-in returned an unexpected answer"
bearer=$(jq -r .access_token "$tmp/auth")
[[ $bearer =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die "Docker Hub sign-in returned an unexpected token format"
# Only inside Actions, where the runner consumes this line; elsewhere it would print the token.
[[ ${GITHUB_ACTIONS:-} != true ]] || echo "::add-mask::$bearer" >&2
printf 'Authorization: Bearer %s\n' "$bearer" > "$tmp/header"

get() { request "$tmp/body" -H "@$tmp/header" "$API/namespaces/$ns/repositories/$name$1"; }

if [[ $mode == private ]]; then
  code=$(get "") || die "could not reach the Docker Hub API to look up $repo"
  case $code in
    200) ;;
    404) die "docker.io/$repo does not exist, or the token cannot see it. Create it as a PRIVATE repository first; a push would create it with the namespace's default privacy.";;
    *) die "looking up docker.io/$repo answered HTTP $code";;
  esac
  # shellcheck disable=SC2016  # $ns and $name are jq variables
  one_object "$tmp/body" '.namespace == $ns and .name == $name and (.is_private | type == "boolean")' --arg ns "$ns" --arg name "$name" \
    || die "unexpected answer for docker.io/$repo (no usable is_private field)"
  one_object "$tmp/body" '.is_private == true' \
    || die "docker.io/$repo is PUBLIC. The kit contains the agy binary: make the repository private."
  echo "hub-guard: docker.io/$repo exists and is private"
else
  code=$(get "/tags/$tag") || die "could not reach the Docker Hub API to look up the tag"
  case $code in
    200)
      # shellcheck disable=SC2016  # $tag is a jq variable
      one_object "$tmp/body" '.name == $tag' --arg tag "$tag" || die "unexpected answer for tag $tag"
      echo exists;;
    404) echo absent;;
    *) die "looking up tag $tag answered HTTP $code";;
  esac
fi
