#!/usr/bin/env bash
# Offline tests of hub-guard.sh and agy-kit.sh with a fake curl and a fake docker: no network, no
# credentials, no Docker. Needs bash and jq.  Usage: bash kits/antigravity-mixin/ci/test-ci.sh
set -euo pipefail
CI_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin"
export T PATH="$T/bin:$PATH" DOCKERHUB_USERNAME=example DOCKERHUB_TOKEN=fake-hub-secret
unset AGY_KIT_REPO AGY_KIT_TAG FORCE GITHUB_ACTIONS GITHUB_OUTPUT GITHUB_STEP_SUMMARY

# The fake answers from $T/{auth,repo,tag}.{code,body}; code 000 is a connection failure.
cat > "$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/curl.args"
out="" url="" header=""
while (($#)); do
  case $1 in
    -o) out=$2; shift 2;;
    -H) header=$2; shift 2;;
    -w|-X|--proto|--max-redirs|--connect-timeout|--max-time|--retry|--max-filesize|--data-binary) shift 2;;
    -*) shift;;
    *) url=$1; shift;;
  esac
done
case $url in
  https://hub.docker.com/v2/auth/token) kind=auth; cat > "$T/auth.request";;
  https://hub.docker.com/v2/namespaces/example/repositories/*/tags/*) kind=tag;;
  https://hub.docker.com/v2/namespaces/example/repositories/*) kind=repo;;
  *) echo "fake curl: unexpected url $url" >&2; exit 3;;
esac
[[ $kind == auth ]] || grep -qx 'Authorization: Bearer fake.jwt.token' "${header#@}" || { printf 401; exit 0; }
code=$(cat "$T/$kind.code")
[[ $code != 000 ]] || exit 7
cat "$T/$kind.body" > "$out"; printf '%s' "$code"
FAKE
cat > "$T/bin/docker" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/docker.args"
# Like the real CLI: both login forms store under the index key, only a bare logout removes that key.
case "$1 ${2:-}" in
  "login docker.io"|"login -"*) cat > "$T/login.stdin"; : > "$T/stored.credential";;
  "logout ") rm -f "$T/stored.credential";;
esac
[[ "$*" != *--push* || ! -e $T/push.fails ]] || exit 1
while (($#)); do
  [[ $1 != --metadata-file ]] || printf '{"containerimage.digest":"sha256:%064d"}' 7 > "$2"
  shift
done
FAKE
chmod +x "$T/bin/curl" "$T/bin/docker"

set_answer() { printf '%s' "$2" > "$T/$1.code"; printf '%s' "$3" > "$T/$1.body"; }
PRIVATE='{"namespace":"example","name":"agent-pool-agy-mixin","is_private":true}'
reset() {
  rm -f "${T:?}/curl.args" "${T:?}/docker.args" "${T:?}/login.stdin" "${T:?}/stored.credential" "${T:?}/push.fails" "${T:?}/out" "${T:?}/summary"
  set_answer auth 200 '{"access_token":"fake.jwt.token"}'
  set_answer repo 200 "$PRIVATE"
  set_answer tag 404 '{"message":"not found"}'
}
pass=0 fail=0
ok()  { if "${@:2}"; then pass=$((pass+1)); echo "ok   $1"; else fail=$((fail+1)); echo "FAIL $1"; sed 's/^/     /' "$T/log" 2>/dev/null || true; fi; }
run() { rc=0; "$@" > "$T/log" 2>&1 || rc=$?; }
G=(bash "$CI_DIR/hub-guard.sh"); K=(bash "$CI_DIR/agy-kit.sh"); R=example/agent-pool-agy-mixin
said() { grep -qF -- "$1" "$T/log"; }
allowed() { [[ $rc == 0 ]]; }
refused() { [[ $rc != 0 ]] && said "REFUSED" && said "$1"; }
no_push() { [[ $rc != 0 ]] && ! grep -qsE '^login|--push' "$T/docker.args"; }
no_secret() { ! grep -qE 'fake-hub-secret|fake\.jwt\.token' "$T/log" "$T/curl.args"; }

# refuse LABEL MESSAGE: the guard refuses, and `push` neither signs in nor pushes.
refuse() {
  run "${G[@]}" private "$R"; ok "guard refuses: $1" refused "$2"
  ok "no secret in output or argv: $1" no_secret
  run "${K[@]}" push; ok "push stops before docker login: $1" no_push
}

reset; run "${G[@]}" private "$R"
ok "a private repository passes" allowed
ok "no secret in output or argv" no_secret
ok "the sign-in body carries identifier and secret" jq -e '. == {identifier: "example", secret: "fake-hub-secret"}' "$T/auth.request"
reset; run env GITHUB_ACTIONS=true "${G[@]}" private "$R"
ok "in Actions the derived token is masked" said "::add-mask::fake.jwt.token"

reset; set_answer repo 200 "${PRIVATE/true/false}";      refuse "public repository" "is PUBLIC"
reset; set_answer repo 404 '{"message":"object not found"}'; refuse "missing repository" "does not exist"
for c in 301 401 403 429 500 503; do reset; set_answer repo "$c" "$PRIVATE"; refuse "repository lookup HTTP $c" "HTTP $c"; done
reset; set_answer repo 000 '';                           refuse "connection failure" "could not reach"
reset; set_answer repo 200 '{"is_private": tr';          refuse "malformed JSON" "unexpected answer"
reset; set_answer repo 200 '';                           refuse "empty body" "unexpected answer"
reset; set_answer repo 200 "[$PRIVATE]";                 refuse "JSON array" "unexpected answer"
reset; set_answer repo 200 "$PRIVATE$PRIVATE";           refuse "two JSON documents" "unexpected answer"
reset; set_answer repo 200 '{"namespace":"example","name":"agent-pool-agy-mixin","is_private":"true"}'; refuse "is_private is a string" "unexpected answer"
reset; set_answer repo 200 "${PRIVATE/true/null}";       refuse "is_private is null" "unexpected answer"
reset; set_answer repo 200 '{"namespace":"example","name":"agent-pool-agy-mixin"}'; refuse "is_private is missing" "unexpected answer"
reset; set_answer repo 200 "${PRIVATE/agent-pool/other}"; refuse "answer for another repository" "unexpected answer"
reset; set_answer auth 401 '{"message":"no"}';           refuse "sign-in HTTP 401" "HTTP 401"
reset; set_answer auth 000 '';                           refuse "sign-in connection failure" "could not reach"
reset; set_answer auth 200 'oops';                       refuse "sign-in malformed JSON" "unexpected answer"
reset; set_answer auth 200 '{"access_token":"a\nb"}';    refuse "sign-in token with a newline" "token format"
for bad in ghcr.io/example example registry.example/a/b Example/kit ../x 'example/a b' ''; do
  reset; run "${G[@]}" private "$bad"; ok "guard refuses the name '$bad'" refused "not a Docker Hub"
done
reset; run env -u DOCKERHUB_TOKEN "${G[@]}" private "$R"; ok "guard refuses without a token" refused "must be set"

reset; run "${G[@]}" tag "$R" 1.2.3-kit1.0.0; ok "tag lookup: absent" said absent
set_answer tag 200 '{"name":"1.2.3-kit1.0.0"}'; run "${G[@]}" tag "$R" 1.2.3-kit1.0.0; ok "tag lookup: exists" said exists
set_answer tag 500 ''; run "${G[@]}" tag "$R" 1.2.3-kit1.0.0; ok "tag lookup: an API error is an error" refused "HTTP 500"

export GITHUB_OUTPUT="$T/out" GITHUB_STEP_SUMMARY="$T/summary"
has() { grep -qF -- "$2" "$T/$1"; }
reset; run env -u DOCKERHUB_TOKEN "${K[@]}" config
ok "config without a secret exits 0" allowed
ok "config without a secret: configured=false" has out configured=false
ok "config without a secret explains itself in the summary" has summary skipped
reset; run "${K[@]}" config; ok "config with both: configured=true" has out configured=true
reset; run "${K[@]}" plan; ok "plan: a new tag is built" has out build=true
tag=$(sed -n 's/^tag=//p' "$T/out")
ok "plan: the tag is <agy>-kit<kit>" grep -qE '^[0-9]+\.[0-9]+\.[0-9]+-kit[0-9]+\.[0-9]+\.[0-9]+$' <<<"$tag"
reset; set_answer tag 200 "{\"name\":\"$tag\"}"; run "${K[@]}" plan; ok "plan: an existing tag is skipped" has out build=false
reset; set_answer tag 200 "{\"name\":\"$tag\"}"; run env FORCE=true "${K[@]}" plan; ok "plan: force rebuilds it" has out build=true
reset; set_answer tag 500 ''; run "${K[@]}" plan; ok "plan: a failed tag lookup fails" test "$rc" != 0
reset; run env AGY_KIT_TAG="$tag" "${K[@]}" push
ok "push to a private repository succeeds" allowed
ok "push: the exact repository and tag" grep -qE -- "-t docker.io/$R:$tag --push\$" "$T/docker.args"
# shellcheck disable=SC2016  # expanded by the inner bash
ok "push: the token goes to docker login on stdin only" bash -c 'grep -qx fake-hub-secret "$T/login.stdin" && ! grep -q fake-hub-secret "$T/docker.args" "$T/log"'
signed_out() { [[ -s $T/login.stdin && ! -e $T/stored.credential ]]; }
ok "push: no credential stays stored" signed_out
ok "push: the summary has the AGY_SBX_KIT line" grep -qxE "AGY_SBX_KIT=docker.io/$R@sha256:[0-9]{64}" "$T/summary"
reset; : > "$T/push.fails"; run env AGY_KIT_TAG="$tag" "${K[@]}" push
ok "push: a failed push fails" test "$rc" != 0
ok "push: no credential stays stored after a failed push" signed_out
reset; run env AGY_KIT_TAG=9.9.9-kit9.9.9 "${K[@]}" push; ok "push: a tag that is not the pin's is refused" no_push

echo "passed $pass, failed $fail"
((fail == 0))
