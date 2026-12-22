#!/usr/bin/env bash
# The tags of an image on GitHub's container registry, one per line.
#
#   published-tags.sh ghcr.io/OWNER/NAME
#
# Exit codes: 0 = listed (no output: the package has no tags or does not exist), 3 = access denied, which is
# also ghcr.io's answer for a package that does not exist, 1 = anything else (network, server error): the caller
# must not take that for "not published". Anonymous unless REGISTRY_USER and REGISTRY_TOKEN are set.
# Needs bash, curl and jq. GHCR_URL overrides the registry's address (tests).
set -euo pipefail

image=${1:?usage: published-tags.sh ghcr.io/OWNER/NAME}
[[ $image =~ ^ghcr\.io/([a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*)$ ]] || { echo "published-tags.sh: not a ghcr.io/owner/name image: '$image'" >&2; exit 2; }
name=${BASH_REMATCH[1]} base=${GHCR_URL:-https://ghcr.io}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# GET URL with extra curl config on stdin (credentials never go into argv); prints the HTTP status.
get() { curl -sS --retry 3 --max-time 60 -K - -D "$tmp/headers" -o "$tmp/body" -w '%{http_code}' "$1"; }
fail() {   # STATUS WHAT
  case $1 in
    401|403) echo "published-tags.sh: access to $image denied (no such package, or no permission)" >&2; exit 3;;
    *) echo "published-tags.sh: $2 for $image: HTTP $1" >&2; exit 1;;
  esac
}

auth=""
if [[ -n ${REGISTRY_USER:-} && -n ${REGISTRY_TOKEN:-} ]]; then auth="user = \"$REGISTRY_USER:$REGISTRY_TOKEN\""; fi
code=$(get "$base/token?service=ghcr.io&scope=repository:$name:pull" <<<"$auth") || fail "none" "token request"
[[ $code == 200 ]] || fail "$code" "token request"
token=$(jq -er '.token | strings' "$tmp/body" | tr -d '\r') || fail "$code without a token" "token request"

path="/v2/$name/tags/list?n=1000"
for ((page = 0; page < 100; page++)); do
  code=$(get "$base$path" <<<"header = \"Authorization: Bearer $token\"") || fail "none" "tag list"
  [[ $code != 404 ]] || exit 0
  [[ $code == 200 ]] || fail "$code" "tag list"
  jq -r '(.tags // []) | .[] | strings' "$tmp/body" | tr -d '\r' || fail "$code with an unexpected body" "tag list"
  # Next page: Link: </v2/NAME/tags/list?last=...&n=...>; rel="next"
  path=$(sed -n 's/^[Ll]ink: *<\([^>]*\)>; *rel="next".*/\1/p' "$tmp/headers" | tr -d '\r')
  [[ -n $path ]] || exit 0
  [[ $path == "/v2/$name/tags/list?"* ]] || fail "$code with an unexpected next page" "tag list"
done
fail "$code (too many pages)" "tag list"
