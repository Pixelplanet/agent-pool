#!/usr/bin/env bash
# Real end-to-end check on the server. Run as the pool user:
#   sudo -iu agentpool /opt/agent-pool/tests/smoke.sh [--harness claude|agy] OWNER/REPO [BRANCH]
# Uses a throwaway task: the worker adds one file on branch agent/<job-id>.
set -euo pipefail
harness=claude
if [[ "${1:-}" == --harness ]]; then harness=${2:?usage: smoke.sh [--harness claude|agy] OWNER/REPO [BRANCH]}; shift 2; fi
repo=${1:?usage: smoke.sh [--harness claude|agy] OWNER/REPO [BRANCH]}; base=${2:-main}
step() { echo; echo "==> $*"; }
fail() { echo "SMOKE FAIL: $*" >&2; exit 1; }

step "Prerequisites"
command -v sbx >/dev/null || fail "sbx not installed"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
systemctl --user is-active --quiet sbx-daemon.service \
  || fail "sbx daemon not running: systemctl --user status sbx-daemon (re-run install.sh)"
id -nG | grep -qw kvm || fail "$(id -un) is not in the kvm group"
if [[ "$harness" == agy ]]; then
  agentctl agy status | grep -q 'enabled=on' || fail "AGY_ENABLED is not 'on' in /etc/agent-pool/config"
else
  grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.\+' /etc/agent-pool/claude.env || fail "CLAUDE_CODE_OAUTH_TOKEN missing in /etc/agent-pool/claude.env"
fi
sbx ls >/dev/null || fail "'sbx ls' failed - did you run 'sbx login' as $(id -un)?"
sbx secret ls 2>/dev/null | grep -qi github || echo "warning: no github secret found ('sbx secret set github'); push will fail"
agentctl capacity

step "Starting a small test job on $repo ($base) with harness $harness"
id=$(agentctl start --harness "$harness" --repo "$repo" --base "$base" --profile small --owner smoke --brief - <<'BRIEF'
Smoke test for agent-pool. Create the file `agent-pool-smoke.md` at the repository root containing:
the current date (`date -u`), the output of `uname -a`, the output of `nproc` and `free -g`,
and whether `sudo -n true` works. Commit it and push your branch. Change nothing else.
BRIEF
)
echo "job: $id   (follow along: agentctl logs $id --follow)"

show_failure() {
  local rc=$1
  echo; echo "Runner log:"; agentctl logs "$id" --runner | tail -40
  echo; echo "Agent log:";  agentctl logs "$id" --tail 40
  [[ $rc -eq 124 ]] && echo "Still running. A blocked network request may be waiting for approval: sbx policy approval ls"
  return 0
}
real_result() {   # result file for run N exists and is the worker's, not our placeholder
  local state; state=$( . "${AGENT_POOL_CONFIG:-/etc/agent-pool/config}" 2>/dev/null; echo "${STATE_DIR:-/var/lib/agent-pool}")
  local f="$state/jobs/$id/result.$1.md"
  [[ -s "$f" ]] && ! grep -q '^(worker wrote no result.md' "$f"
}

step "Waiting (up to 15 min)"
rc=0; agentctl wait "$id" --timeout 900 || rc=$?
if (( rc != 0 )); then show_failure "$rc"; fail "job did not finish successfully (exit $rc)"; fi
real_result 1 || fail "run 1 finished but has no real result.md"
if [[ "$harness" == agy ]]; then
  sb="ap-$id"
  if sbx exec "$sb" env | grep -qE '^(CLAUDE_CODE_OAUTH_TOKEN=.+|GEMINI_API_KEY=(AIza|ya29\.))'; then
    fail "real token/API key leaked into agy sandbox env"
  fi
  if sbx exec "$sb" cat /home/agent/.gemini/antigravity-cli/antigravity-oauth-token 2>/dev/null | grep -qE 'ya29\.|1//'; then
    fail "real Google OAuth token found in antigravity-oauth-token inside agy sandbox"
  fi
fi

step "Followup (resumes the stopped sandbox and the conversation)"
agentctl followup "$id" <<'MSG' >/dev/null
Append the output of `df -h /` to agent-pool-smoke.md, commit and push.
MSG
rc=0; agentctl wait "$id" --timeout 900 || rc=$?
if (( rc != 0 )); then show_failure "$rc"; fail "followup did not finish successfully (exit $rc)"; fi
real_result 2 || fail "followup finished but run 2 has no real result.md (stale-result bug?)"

echo; echo "SMOKE OK (start + followup). Clean up the job and its GitHub branch with:"
echo "  agentctl delete $id --remote-branch"
