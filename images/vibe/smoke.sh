#!/usr/bin/env bash
# Checks a built image the way agent-pool uses it. No key and no model call; only --upgrade needs the network.
#
#   smoke.sh IMAGE X.Y.Z                    offline checks
#   smoke.sh IMAGE X.Y.Z --upgrade A.B.C    also run agentctl's install command for A.B.C over the image
#
# Exit 0 when every check passed. Needs bash and docker.
set -euo pipefail

usage="usage: smoke.sh IMAGE X.Y.Z [--upgrade A.B.C]"
image=${1:?$usage} version=${2:?$usage} upgrade=""; shift 2
while (($#)); do
  case $1 in
    --upgrade) upgrade=${2:?$usage}; shift 2;;
    *) echo "$usage" >&2; exit 2;;
  esac
done
for v in "$version" ${upgrade:+"$upgrade"}; do
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "smoke.sh: not a release x.y.z: '$v'" >&2; exit 2; }
done
export MSYS_NO_PATHCONV=1   # Git Bash on Windows must not rewrite the container's paths

fails=0
check() {   # NAME GOT WANT
  if [[ $2 == "$3" ]]; then echo "ok    $1"
  else echo "FAIL  $1"; echo "      got:  ${2:0:600}"; echo "      want: $3"; fails=$((fails + 1)); fi
}
# A command in a fresh offline container, through the image's own user, environment and entrypoint.
offline() { docker run --rm --network none "$image" "$@" 2>&1 </dev/null || true; }
cfg() { docker image inspect --format "$1" "$image"; }

echo "== image configuration (what sbx takes from the template) =="
check "platform linux/amd64" "$(cfg '{{.Os}}/{{.Architecture}}')" linux/amd64
check "USER agent" "$(cfg '{{.Config.User}}')" agent
check "ENTRYPOINT tini" "$(cfg '{{json .Config.Entrypoint}}')" '["tini","--"]'
check "CMD bash" "$(cfg '{{json .Config.Cmd}}')" '["bash"]'
check "WORKDIR" "$(cfg '{{.Config.WorkingDir}}')" /home/agent/workspace
check "label com.docker.sandboxes" "$(cfg '{{index .Config.Labels "com.docker.sandboxes"}}')" templates
check "label com.docker.sandboxes.start-docker" "$(cfg '{{index .Config.Labels "com.docker.sandboxes.start-docker"}}')" true
check "version label" "$(cfg '{{index .Config.Labels "org.opencontainers.image.version"}}')" "$version"
check "no key in the environment" "$(cfg '{{range .Config.Env}}{{println .}}{{end}}' | grep -ciE 'mistral|api_key|token' || true)" 0

echo "== vibe =="
# The same command agentctl compares with VIBE_VERSION.
# shellcheck disable=SC2016
vibe_version='PATH="$HOME/.local/bin:$PATH"; exec vibe --version'
check "vibe --version" "$(offline sh -c "$vibe_version")" "vibe $version"
# shellcheck disable=SC2016
check "runs as agent (uid 1000)" "$(offline sh -c 'echo "$(id -un) $(id -u) $HOME"')" "agent 1000 /home/agent"
check "vibe comes from ~/.local/bin" "$(offline sh -c 'command -v vibe')" /home/agent/.local/bin/vibe
# Every flag vibe_turn in bin/agentctl passes.
# shellcheck disable=SC2016
check "--help lists the flags agentctl uses" "$(offline sh -c 'h=$(vibe --help) || exit 1
  for f in --prompt --output --trust --workdir --agent --time-limit --output-dir --resume --session-id --model --thinking --max-turns --max-price; do
    printf "%s\n" "$h" | grep -qE -- "(^|[ ,])$f([ ,]|\$)" || echo "missing $f"; done; echo done')" "done"
check "no Vibe state or key baked in" "$(offline sh -c 'ls -d ~/.vibe ~/.cache/uv /tmp/uv-cache 2>/dev/null; echo none')" none

echo "== headless run without key or network =="
# One headless turn as agentctl starts it. Prints: exit code, outcome from export.json.
# shellcheck disable=SC2016
turn='mkdir -p /tmp/r && cd /tmp/r && git init -q . && rc=0
  echo hi | timeout 90 vibe -p --output streaming --trust --workdir /tmp/r --agent auto-approve --time-limit 10 --output-dir /tmp/out >/tmp/log 2>&1 || rc=$?
  echo "exit $rc $(jq -r .outcome /tmp/out/export.json)"; grep -o "Missing MISTRAL_API_KEY" /tmp/log | head -n 1'
check "no key: stops at once with a config error" "$(offline sh -c "$turn")" $'exit 1 config_error\nMissing MISTRAL_API_KEY'
# The value the sandbox proxy's kit sets; it is a placeholder, not a key.
check "no network: ends at its own time limit" "$(offline env MISTRAL_API_KEY=proxy-managed sh -c "$turn")" "exit 3 deadline"

echo "== upgrade path and audit trail =="
check "uv is on the PATH" "$(offline sh -c 'uv --version | grep -cE "^uv [0-9]"')" 1
check "uv knows the install" "$(offline sh -c 'uv tool list 2>&1 | head -n 1')" "mistral-vibe v$version"
# shellcheck disable=SC2016
check "the agent user owns the install" "$(offline sh -c 'find ~/.local ! -user agent | wc -l')" 0
# shellcheck disable=SC2016
check "installed packages are exactly the lock" "$(offline bash -c 'l=/usr/local/share/vibe-image/requirements.lock
  diff <(grep -oE "^[A-Za-z0-9._-]+==[^ ;]+" $l | sort) <(uv pip freeze --python ~/.local/share/uv/tools/mistral-vibe/bin/python 2>/dev/null | sort) && grep -c "^mistral-vibe==" $l')" 1
if [[ -n $upgrade ]]; then
  # The exact command of vibe_ensure_version in bin/agentctl, then its version check.
  # shellcheck disable=SC2016
  out=$(docker run --rm "$image" sh -c '
    sh -c '\''PATH="$HOME/.local/bin:$PATH"; exec uv tool install --force "mistral-vibe==$1"'\'' _ "$1" >/tmp/log 2>&1 || tail -n 5 /tmp/log
    '"${vibe_version/exec /}"'; uv tool list 2>&1 | head -n 1' _ "$upgrade" 2>&1 </dev/null) || true
  check "agentctl's upgrade command: $version -> $upgrade" "$out" "vibe $upgrade"$'\n'"mistral-vibe v$upgrade"
fi

if (( fails )); then echo "smoke.sh: $fails check(s) failed for $image" >&2; exit 1; fi
echo "smoke.sh: all checks passed for $image"
