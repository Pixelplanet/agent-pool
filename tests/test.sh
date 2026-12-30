#!/usr/bin/env bash
# End-to-end test of agentctl + agentctl-ssh + ap against fake sbx/claude/ssh.
# Runs anywhere with bash, git, jq. No Docker needed.  Usage: tests/test.sh
#
# TEST_ONLY="61" (or "10,29 61" — commas and/or spaces) runs only the listed sections; the common
# setup below still runs, and the end prints the totals plus how many sections were skipped.
# A section is the block under its `echo "N. title"` line (1..67, 99). Without TEST_ONLY nothing
# changes: same checks, same count. The helpers sections share (gate, jqq, ...) are defined in the
# setup, so they are always there; but a section may rely on state an earlier one created (jobs,
# config snapshots, shell variables) — list those sections together, e.g. TEST_ONLY="1,3".
# Verified to run alone: 5, 12, 23, 29, 40, 54, 61 (Vibe), 63, 64, 65. Section 55 needs 54 (it reads $DC set
# there): run them as TEST_ONLY="54,55"; section 56 aborts alone (it needs earlier state). A section
# that dies under TEST_ONLY says so on stderr and names the likely cause. See CONTRIBUTING.md, "Running the tests".
set -euo pipefail
ROOT="${AGENT_POOL_TEST_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

# --- TEST_ONLY: rebuild this script with only the selected sections, then exec it ---------------
if [[ -n "${TEST_ONLY:-}" ]]; then
  if [[ -z "${_TEST_ONLY_APPLIED:-}" ]]; then
    # Only section numbers, commas and spaces are allowed: the value is echoed into the generated
    # script below, so anything else (quotes, $(...), backticks) is refused here, not escaped.
    [[ "$TEST_ONLY" =~ ^[0-9,\ ]+$ ]] || { echo "test.sh: TEST_ONLY: only section numbers, commas and spaces are allowed (got '$TEST_ONLY')" >&2; exit 2; }
    sel=" $(printf '%s' "$TEST_ONLY" | tr ', ' ' ' | tr -s ' ') "
    # Every requested number must be a section header of this script, and at least one number must
    # be given: a selector that matches nothing must not end in a green "passed 0, failed 0".
    [[ "$sel" =~ [0-9] ]] || { echo "test.sh: TEST_ONLY: no section number given (got '$TEST_ONLY')" >&2; exit 2; }
    missing=""
    for n in $sel; do
      grep -qE "^echo \"$n\\. " "$0" || missing="$missing $n"
    done
    [[ -z "$missing" ]] || { echo "test.sh: TEST_ONLY: no such section:$missing (sections: $(grep -oE '^echo \"[0-9]+' "$0" | grep -oE '[0-9]+' | sort -n | uniq | tr '\n' ' '))" >&2; exit 2; }
    f=$(mktemp "${TMPDIR:-/tmp}/agentpool-test-only.XXXXXX")
    awk -v sel="$sel" -v only="$TEST_ONLY" '
      BEGIN { keep=1; total=0; skipped=0 }
      /^echo "[0-9]+\. / {
        match($0, /^echo "[0-9]+/); n = substr($0, 7, RLENGTH - 6); total++
        if (index(sel, " " n " ")) { keep=1; seen[n]=1; print; printf "cur=%s\n", n } else { keep=0; skipped++ }
        next
      }
      /^echo; echo "passed/ {
        print "trap - ERR"   # the exit code of the summary itself is not a section abort
        printf "echo \"sections skipped: %d of %d (TEST_ONLY=%s)\"\n", skipped, total, only
        keep=1; print; next
      }
      keep { print }
      END {
        m = split(substr(sel, 2, length(sel) - 2), want, " ")
        for (i = 1; i <= m; i++) if (want[i] != "" && !seen[want[i]])
          printf "test.sh: TEST_ONLY: no section %s\n", want[i] > "/dev/stderr"
      }' "$0" > "$f"
    export _TEST_ONLY_APPLIED=1 _TEST_ONLY_FILE="$f" AGENT_POOL_TEST_ROOT="$ROOT"
    exec bash "$f" "$@"
  fi
  [[ -z "${_TEST_ONLY_FILE:-}" ]] || { rm -f "$_TEST_ONLY_FILE"; _TEST_ONLY_FILE=; }
  # A section that dies under TEST_ONLY (set -e) says which one and the likely cause: sections may
  # need state an earlier one created. Installed only for filtered runs; a full run aborts as before.
  # (No set -E: the trap must not fire inside command substitutions, where failures are often handled.)
  trap 'rc=$?; echo "test.sh: section ${cur:-?} aborted (exit $rc) under TEST_ONLY: it may need state an earlier section created — run the full suite, or list the sections it needs together (see the header comment)" >&2; exit $rc' ERR
fi
# The suite may run inside a pool VM (e.g. a codex or claude job testing agent-pool itself): drop the
# VM's own agent and build-cache settings so they can't leak into the fake harnesses under test.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep -E '^(CODEX_|OPENAI_|MISTRAL_|VIBE_|ANTHROPIC_|CLAUDE_CODE_|RUSTC_WRAPPER$|SCCACHE_)' || true)
T=$(mktemp -d)
# Kill only the runners of THIS test run (their pids are in our own state dir), never
# real job runners on the host or other processes that mention "agentctl _run".
kill_test_runners() {
  local m pid id
  for m in "$T"/state/jobs/*/meta.json; do
    [[ -f "$m" ]] || continue
    pid=$(jq -r '.runner_pid // empty' "$m" 2>/dev/null) || continue
    id=$(jq -r .id "$m" 2>/dev/null) || continue
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline" | grep -q "agentctl _run $id" || continue
    pkill -KILL -s "$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  done
}
# Any runner or memwatch of THIS test run still alive? Scoped to our own state dir: a bare
# pgrep -f 'agentctl _run' would also match other test runs or real pool jobs on the host and
# wait for them (up to the full timeout) for no reason.
test_runners_busy() {
  local m pid id
  for m in "$T"/state/jobs/*/meta.json; do
    [[ -f "$m" ]] || continue
    id=$(jq -r .id "$m" 2>/dev/null) || continue
    pid=$(jq -r '.runner_pid // empty' "$m" 2>/dev/null) || continue
    if [[ "$pid" =~ ^[0-9]+$ ]] && tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline" | grep -q "agentctl _run $id"; then return 0; fi
    pgrep -f "agentctl _memwatch $id " >/dev/null 2>&1 && return 0
  done
  return 1
}
trap 'kill_test_runners; rm -rf "$T"' EXIT
# A full run stopped by set -e names the line (otherwise the suite just ends, without a summary).
[[ -n "${TEST_ONLY:-}" ]] || trap 'echo "test.sh: aborted at line $LINENO (exit $?): set -e stopped the suite before the summary" >&2' ERR
pass=0; fail=0
ok()   { echo "  ok   $*"; pass=$((pass+1)); }
bad()  { echo "  FAIL $*"; fail=$((fail+1)); }
check() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
nope()  { local d=$1; shift; if "$@"; then bad "$d"; else ok "$d"; fi; }
is()    { [[ "$1" == "$2" ]]; }
matches() { [[ "$1" =~ $2 ]]; }

export AGENT_POOL_ROOT="$ROOT"
export FAKE_SBX_DIR="$T/sbx" FAKE_REMOTES="$T/remotes"
export SBX="$ROOT/tests/fake-bin/sbx"
export PATH="$ROOT/tests/fake-bin:$ROOT/client:$PATH"
export AGENT_POOL_CONFIG="$T/config"
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$FAKE_REMOTES/.insteadOf" GIT_CONFIG_VALUE_0="https://github.com/"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export FAKE_SSH_OWNER=laptop
unset AGENT_POOL_OWNER
mkdir -p "$FAKE_SBX_DIR" "$FAKE_REMOTES/test"
cat > "$AGENT_POOL_CONFIG" <<EOF
POOL_CPUS=3
POOL_MEM_GB=8
PROFILE_small="1 2"
PROFILE_medium="2 4"
PROFILE_large="4 10"
# the sizes these tests were written for (the defaults are bigger)
PROFILE_huge="8 20"
PROFILE_review=""
DEFAULT_PROFILE=medium
STATE_DIR=$T/state
CLAUDE_ENV_FILE=$T/claude.env
JOB_TTL_DAYS=7
# never real systemd-run in tests (section 30 switches to a fake one explicitly)
RUNNER_SPAWN=setsid
HOST_MEMINFO=$T/meminfo
HOST_LOADAVG=$T/loadavg
HOST_NCPU=4
HOST_MAX_LOAD_PCT=85
AUTO_RESUME=off
# provider catalog fetches never leave the machine in tests (section 58)
PROVIDER_HTTP_CMD=$ROOT/tests/fake-bin/fake-curl
PROVIDER_RESOLVE_CMD=$ROOT/tests/fake-bin/fake-resolve
EOF
echo "CLAUDE_CODE_OAUTH_TOKEN=fake" > "$T/claude.env"
# fake_host <free GB> <load1>: what agentctl's live host check sees
fake_host() { printf 'MemTotal: 67108864 kB\nMemAvailable: %d kB\n' "$(( $1 * 1048576 ))" > "$T/meminfo"; echo "$2 0.00 0.00 1/100 1" > "$T/loadavg"; }
fake_host 64 0.10
AC="$ROOT/bin/agentctl"
J="$T/state/jobs"
st() { "$AC" status "$1" | jq -r .status; }
mf() { "$AC" status "$1" | jq -r "$2"; }
wait_status() { local i; for i in $(seq 1 60); do [[ "$(st "$1")" == "$2" ]] && return 0; sleep 0.5; done; return 1; }

# Helpers every section may use (defined here so a section run alone via TEST_ONLY has them).
# runner_gone ID: wait (up to 10 s) until the job's runner has really exited. `ap wait` returns as soon as
# the status is final, but the runner still stops the sandbox and clears .runner_pid after that; a
# followup sent in that window is deferred, and the next `ap wait` returns at once (flaky checks).
runner_gone() { local i p; for i in $(seq 1 40); do p=$("$AC" status "$1" 2>/dev/null | jq -r '.runner_pid // empty'); { [[ -z "$p" ]] || ! kill -0 "$p" 2>/dev/null; } && return 0; sleep 0.25; done; return 1; }
gate() { SSH_ORIGINAL_COMMAND="$1" "$ROOT/bin/agentctl-ssh" "${2-laptop}" </dev/null >/dev/null 2>&1; }
jqq() { jq -e "$@" >/dev/null; }

# --- a GitHub-like remote and a local clone with uncommitted work ---
git init -q --bare "$FAKE_REMOTES/test/proj.git"
git clone -q "https://github.com/test/proj.git" "$T/proj" 2>/dev/null
cd "$T/proj"
echo hello > README.md; git add README.md; git commit -qm init; git push -q origin HEAD:main 2>/dev/null
echo "local edit" >> README.md          # uncommitted change to a tracked file
echo "secret-ish" > local-only.txt      # untracked file

echo "1. start from local state, wait, result"
id1=$(echo "Do the thing" | ap start --profile small 2>/dev/null)
check "job id format" matches "$id1" '^j-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
out=$(ap wait "$id1" --timeout 60) && rc=0 || rc=$?
check "wait exit 0" is "$rc" 0
check "status done" is "$(st "$id1")" done
check "worker saw uncommitted edit" grep -q "saw-edit=yes" <<<"$out"
check "untracked file NOT sent by default" grep -q "saw-untracked=no" <<<"$out"
check "owner comes from ssh key" is "$(mf "$id1" .owner)" laptop
check "label is project name" is "$(mf "$id1" .label)" proj
check "branch pushed" is "$(mf "$id1" .branch_pushed)" true
check "branch on remote" git ls-remote --exit-code origin "agent/$id1"
check "session id recorded" test -n "$(mf "$id1" '.session_id // empty')"
check "sandbox stopped after run" is "$(cat "$FAKE_SBX_DIR/ap-$id1/state")" stopped
check "logs rendered" grep -q '\[tool\] Bash make test' <<<"$(ap logs "$id1")"
check "no temp refs left" test -z "$(git for-each-ref refs/agent-pool)"
check "user's index untouched" test -z "$(git diff --cached --name-only)"
f=$(ap fetch "$id1"); check "ap fetch" grep -q "fetched origin/agent/$id1" <<<"$f"
check "cost recorded" is "$(mf "$id1" .cost_usd)" 0.12

echo "2. --include-untracked"
idU=$(echo "with untracked" | ap start --profile small --include-untracked 2>/dev/null)
check "untracked sent when asked" grep -q "saw-untracked=yes" <<<"$(ap wait "$idU" --timeout 60)"

echo "3. followups: correct message each time, resume, history, no stale result, no double cost"
sid=$(mf "$id1" .session_id)
mkdir -p "$T/busy"; ( cd "$T/busy" && touch a b c d e )   # regression: ls in a non-empty cwd
( cd "$T/busy" && echo "followup one" | "$AC" followup "$id1" >/dev/null )
ap wait "$id1" --timeout 60 >/dev/null
check "followup 1 used --resume" grep -q "resume=$sid" "$J/$id1/result.md"
check "followup 1 got its message" grep -q "prompt=followup one" "$J/$id1/result.md"
check "followup prompt asks for a fresh result.md" grep -q "This is run 2 of this job.*write a fresh /home/agent/job/result.md" "$FAKE_SBX_DIR/ap-$id1/home/agent/prompts.log"
nope "first run prompt has no followup note" grep -q "This is run 1 of this job" "$FAKE_SBX_DIR/ap-$id1/home/agent/prompts.log"
( cd "$T/busy" && echo "followup two" | "$AC" followup "$id1" >/dev/null )
ap wait "$id1" --timeout 60 >/dev/null
check "followup 2 got ITS message" grep -q "prompt=followup two" "$J/$id1/result.md"
check "per-run results kept" test -f "$J/$id1/result.1.md" -a -f "$J/$id1/result.2.md" -a -f "$J/$id1/result.3.md"
echo "NORESULT NOEVENT" | ap followup "$id1" >/dev/null
ap wait "$id1" --timeout 60 >/dev/null || true
check "missing result not replaced by old one" grep -q "wrote no result.md in run 4" "$J/$id1/result.md"
check "run without result event = failed" is "$(st "$id1")" failed
check "cost not double counted" is "$(mf "$id1" .cost_usd)" 0.36
nope "followup --profile refused" bash -c "echo x | ap followup $id1 --profile large >/dev/null 2>&1"

echo "4. concurrent followups: only one accepted"
{ echo "race A SLEEP=2" | ap followup "$id1" >/dev/null 2>&1 & echo "race B SLEEP=2" | ap followup "$id1" >/dev/null 2>&1 & wait; } || true
sleep 1
check "exactly one runner" is "$(pgrep -fc "agentctl _run $id1" || true)" 1
ap wait "$id1" --timeout 60 >/dev/null || true
check "one followup recorded" is "$(mf "$id1" .followups)" 4

echo "5. capacity: second medium job queues while first runs"
idA=$(echo "SLEEP=4 task A" | ap start --profile medium 2>/dev/null)
wait_status "$idA" running
idB=$(echo "task B" | ap start --profile medium 2>/dev/null)
sleep 2
check "B queued while A runs (3 cpu pool)" is "$(st "$idB")" queued
check "capacity shows usage" grep -q "cpu 2/3" <<<"$(ap capacity)"
ap wait "$idB" --timeout 60 >/dev/null
check "A and B done" is "$(st "$idA")$(st "$idB")" donedone
check "B started after A finished" test "$(mf "$idB" .started_at)" -ge "$(mf "$idA" .finished_at)"

echo "6. input validation"
nope "profile larger than pool rejected" bash -c 'echo big | ap start --profile large >/dev/null 2>&1'
nope "--timeout 0 rejected" bash -c 'echo x | ap start --timeout 0 >/dev/null 2>&1'
nope "--owner over ssh rejected" bash -c 'echo x | ssh agent-pool agentctl start --repo test/proj --owner evil --brief - >/dev/null 2>&1'

echo "7. failure"
idF=$(echo "please FAIL" | ap start --profile small 2>/dev/null)
ap wait "$idF" --timeout 60 >/dev/null && rc=0 || rc=$?
check "wait exit 1 on failure" is "$rc" 1
check "status failed" is "$(st "$idF")" failed

echo "8. stop a running job"
idS=$(echo "SLEEP=30 slow" | ap start --profile small 2>/dev/null)
wait_status "$idS" running
ap stop "$idS" >/dev/null
check "running job stopped" is "$(st "$idS")" stopped
nope "runner gone" pgrep -f "agentctl _run $idS"

echo "9. ownership"
nope "other key cannot delete"   bash -c "FAKE_SSH_OWNER=other ap delete $id1 >/dev/null 2>&1"
nope "other key cannot followup" bash -c "echo hi | FAKE_SSH_OWNER=other ap followup $id1 >/dev/null 2>&1"
nope "other key cannot stop"     bash -c "FAKE_SSH_OWNER=other ap stop $idB >/dev/null 2>&1"
check "other key can still read" bash -c "FAKE_SSH_OWNER=other ap result $id1 >/dev/null"
check "job survived" test -d "$J/$id1"
ap delete "$id1" >/dev/null
check "owner deletes job" test ! -d "$J/$id1" -a ! -d "$FAKE_SBX_DIR/ap-$id1"
nope "wait on deleted job fails fast" timeout 10 "$AC" wait "$id1"
check "ap list shows only own jobs" is "$(FAKE_SSH_OWNER=nobody ap list --mine | tail -n +2 | wc -l)" 0

echo "10. ssh gate rejects dangerous commands"
nope "rejects shell"         gate "bash -i"
nope "rejects _run"          gate "agentctl _run $idA"
nope "rejects gc"            gate "agentctl gc"
nope "rejects metachar"      gate "agentctl list;id"
nope "rejects subshell"      gate 'agentctl status $(id)'
nope "rejects --brief-file"  gate "agentctl start --repo a/b --brief-file /etc/passwd"
nope "rejects --brief FILE"  gate "agentctl start --repo a/b --brief /etc/passwd"
nope "rejects --force"       gate "agentctl delete $idA --force"
nope "rejects key w/o owner" gate "agentctl capacity" ""
check "allows capacity"      gate "agentctl capacity"

echo "11. gc deletes old finished jobs, keeps recent"
jq '.finished_at=1' "$J/$idF/meta.json" > "$T/m" && mv "$T/m" "$J/$idF/meta.json"
"$AC" gc >/dev/null
check "old job gc'd" test ! -d "$J/$idF"
check "recent job kept" test -d "$J/$idB"

echo "12. dead runner is reaped and its sandbox stopped"
idD=$(echo "SLEEP=30 x" | ap start --profile small 2>/dev/null)
wait_status "$idD" running
pkill -KILL -s "$(mf "$idD" .runner_pid)" || true
sleep 1; "$AC" list >/dev/null
check "dead job marked failed" is "$(st "$idD")" failed
check "its sandbox stopped" is "$(cat "$FAKE_SBX_DIR/ap-$idD/state")" stopped

echo "13. live host headroom"
fake_host 9 0.10                         # 9 GB free - 2 GB small job < 8 GB to keep free
idH=$(echo "task H" | ap start --profile small 2>/dev/null)
sleep 2
check "queued while host memory is low" is "$(st "$idH")" queued
check "waiting_for names host memory" matches "$(mf "$idH" .waiting_for)" '^host memory'
check "list shows queued(host-memory)" grep -q "queued(host-memory)" <<<"$("$AC" list)"
check "capacity says small would queue" grep -q "small: 1 cpu, 2 GB  (would queue: host memory" <<<"$(ap capacity)"
check "capacity --json starts_now=false" is "$("$AC" capacity --json | jq -r '.profiles.small.starts_now')" false
check "runner.log notes the wait" grep -q "waiting: host memory" "$J/$idH/runner.log"
fake_host 64 0.10
ap wait "$idH" --timeout 60 >/dev/null
check "starts once memory is back" is "$(st "$idH")" done
check "waiting_for cleared" is "$(mf "$idH" .waiting_for)" null
fake_host 64 3.90                        # 3.9 + 1 cpu > 85% of 4 cpus
idL=$(echo "task L" | ap start --profile small 2>/dev/null)
sleep 2
check "queued while host load is high" matches "$(st "$idL"):$(mf "$idL" .waiting_for)" '^queued:host load'
fake_host 64 0.10
ap wait "$idL" --timeout 60 >/dev/null
check "starts once load drops" is "$(st "$idL")" done
fake_host 11 0.10                        # first fits (11-2=9); second must count the first's fresh reservation
idR1=$(echo "SLEEP=6 r1" | ap start --profile small 2>/dev/null)
wait_status "$idR1" running
idR2=$(echo "r2" | ap start --profile small 2>/dev/null)
sleep 2
check "just-started job's RAM counted" matches "$(st "$idR2"):$(mf "$idR2" .waiting_for)" '^queued:host memory: 11 GB available - 2 GB just reserved'
fake_host 64 0.10
ap wait "$idR2" --timeout 60 >/dev/null; ap wait "$idR1" --timeout 60 >/dev/null || true
check "both done" is "$(st "$idR1")$(st "$idR2")" donedone
check "capacity shows host line" grep -q "^host: 64 GB RAM available (keeps 8 GB free), load 0.10/4 cores" <<<"$(ap capacity)"
echo "HOST_MIN_FREE_MEM_GB=0" >> "$AGENT_POOL_CONFIG"
fake_host 1 0.10
check "HOST_MIN_FREE_MEM_GB=0 disables the memory check" is "$("$AC" capacity --json | jq -r '.profiles.small.starts_now')" true

echo "14. agentpool-docker-login works from a terminal and verifies the login"
if command -v script >/dev/null; then
  L="$T/sbxlogin"; mkdir -p "$L" "$T/run"; chmod 700 "$T/run"
  DL="$ROOT/bin/agentpool-docker-login"
  login_env=(env FAKE_SBX_DIR="$L" FAKE_SBX_REQUIRE_LOGIN=1 XDG_RUNTIME_DIR="$T/run" AGENTPOOL_ALLOW_ROOT=1)
  # Sanity: the fake reproduces the sbx bug (plain --password-stdin at a terminal fails).
  nope "fake sbx reproduces tty bug" "${login_env[@]}" script -qec "printf tok | sbx login --username me --password-stdin" /dev/null
  check "helper logs in from a pty" "${login_env[@]}" script -qec "printf 'tok-123\n' | $DL me --token-stdin" /dev/null
  check "token stored by sbx" is "$(cat "$L/login" 2>/dev/null)" tok-123
  check "no temp token left behind" test -z "$(ls -A "$T/run")"
  rm -f "$L/login"
  out=$("${login_env[@]}" FAKE_SBX_NO_DAEMON=1 bash -c "printf tok | $DL me --token-stdin" 2>&1) && rc=0 || rc=$?
  nope  "silent no-op login: non-zero exit" is "$rc" 0
  check "silent no-op login: explained" grep -q 'was not stored' <<<"$out"
  out=$("${login_env[@]}" bash -c "printf bad-token | $DL me --token-stdin" 2>&1) && rc=0 || rc=$?
  nope  "rejected token: non-zero exit" is "$rc" 0
  check "rejected token: explained" grep -q 'rejected the credentials' <<<"$out"
  nope "empty token refused" "${login_env[@]}" bash -c "printf '' | $DL me --token-stdin 2>/dev/null"
  nope "bad docker id refused" "${login_env[@]}" bash -c "printf tok | $DL 'me;id' --token-stdin 2>/dev/null"
else
  echo "  skip (no 'script' command)"
fi

echo "15. delete --remote-branch removes agent/<id> on GitHub via the sandbox"
idR=$(echo "push something" | ap start --profile small 2>/dev/null)
ap wait "$idR" --timeout 60 >/dev/null
check "branch pushed first" git ls-remote --exit-code origin "agent/$idR"
nope "other key cannot delete branch" bash -c "FAKE_SSH_OWNER=other ap delete $idR --remote-branch >/dev/null 2>&1"
check "branch still there" git ls-remote --exit-code origin "agent/$idR"
out=$(ap delete "$idR" --remote-branch)
check "reports branch deletion" grep -q "deleted remote branch agent/$idR" <<<"$out"
nope "branch gone from remote" git ls-remote --exit-code origin "agent/$idR"
check "job gone" test ! -d "$J/$idR"
check "main untouched" git ls-remote --exit-code origin main
# A job that never pushed: --remote-branch is a no-op, not an error.
idN=$(echo "please FAIL" | ap start --profile small 2>/dev/null)
ap wait "$idN" --timeout 60 >/dev/null || true
check "no branch: delete still works" bash -c "ap delete $idN --remote-branch | grep -qE 'does not exist|never pushed'"
# If GitHub can't be reached, the job is kept (its sandbox holds the only credentials).
idX=$(echo "push then lose network" | ap start --profile small 2>/dev/null)
ap wait "$idX" --timeout 60 >/dev/null
mv "$FAKE_REMOTES/test/proj.git" "$T/proj.git.away"
nope "unreachable remote: delete refused" bash -c "ap delete $idX --remote-branch >/dev/null 2>&1"
check "unreachable remote: job kept" test -d "$J/$idX"
mv "$T/proj.git.away" "$FAKE_REMOTES/test/proj.git"
check "retry works" bash -c "ap delete $idX --remote-branch | grep -q 'deleted remote branch'"

echo "16. merge-claude-config: additive, idempotent, keeps hooks, dry-run"
MC="$ROOT/bin/merge-claude-config"; CD="$T/claude-root"; mkdir -p "$CD"
cat > "$CD/settings.json" <<'JSON'
{
  "model": "opus",
  "permissions": {
    "allow": ["Bash(ls *)", "Bash(ssh agent-pool agentctl list*)"],
    "deny": ["Bash(rm -rf /*)"]
  },
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "/root/bin/docker-guard"}]}
    ]
  }
}
JSON
printf '# Root notes\nKeep this.\n' > "$CD/CLAUDE.md"
cp "$CD/settings.json" "$T/settings.orig"; cp "$CD/CLAUDE.md" "$T/claude.orig"
merge() { "$MC" --claude-dir "$CD" --settings "$ROOT/host/settings.snippet.json" --claude-md "$ROOT/host/CLAUDE.md.snippet" "$@"; }

out=$(merge --dry-run)
check "dry run shows a diff" grep -q '^+.*agentctl start' <<<"$out"
check "dry run writes nothing" cmp -s "$CD/settings.json" "$T/settings.orig"
check "dry run leaves CLAUDE.md alone" cmp -s "$CD/CLAUDE.md" "$T/claude.orig"

merge >/dev/null
S="$CD/settings.json"
check "pool allow rules added" jq -e '.permissions.allow | index("Bash(ssh agent-pool agentctl start *)")' "$S"
check "existing allow kept first" is "$(jq -r '.permissions.allow[0]' "$S")" "Bash(ls *)"
check "no duplicate allow entries" is "$(jq '.permissions.allow | length' "$S")" "$(jq '.permissions.allow | unique | length' "$S")"
check "existing deny kept" is "$(jq -c '.permissions.deny' "$S")" '["Bash(rm -rf /*)"]'
check "hook kept unchanged" is "$(jq -c '.hooks' "$S")" "$(jq -c '.hooks' "$T/settings.orig")"
check "other keys kept" is "$(jq -r .model "$S")" opus
nope "default snippet adds no docker deny" jq -e '.permissions.deny | index("Bash(docker *)")' "$S"
check "backup written" bash -c "ls '$CD'/settings.json.agent-pool-bak.* >/dev/null"
check "CLAUDE.md block appended" grep -q 'agent-pool:begin' "$CD/CLAUDE.md"
check "CLAUDE.md original text kept" grep -q 'Keep this.' "$CD/CLAUDE.md"

cp "$S" "$T/s1"; cp "$CD/CLAUDE.md" "$T/c1"
out=$(merge)
check "rerun: settings unchanged" cmp -s "$S" "$T/s1"
check "rerun: CLAUDE.md unchanged" cmp -s "$CD/CLAUDE.md" "$T/c1"
check "rerun: reports up to date" grep -q 'already up to date' <<<"$out"
check "rerun: one block only" is "$(grep -c 'agent-pool:begin' "$CD/CLAUDE.md")" 1
check "rerun dry-run: nothing to change" grep -q 'nothing to change' <<<"$(merge --dry-run)"

# Updated snippet text replaces the block in place.
sed 's/You can hand/You may hand/' "$ROOT/host/CLAUDE.md.snippet" > "$T/snip2"
"$MC" --claude-dir "$CD" --claude-md "$T/snip2" >/dev/null
check "block updated in place" grep -q 'You may hand' "$CD/CLAUDE.md"
nope  "old block text gone" grep -q 'You can hand' "$CD/CLAUDE.md"
check "still one block" is "$(grep -c 'agent-pool:begin' "$CD/CLAUDE.md")" 1
check "text before block kept" is "$(head -1 "$CD/CLAUDE.md")" "# Root notes"

# Conflicting scalar is kept and reported; strict snippet is opt-in.
echo '{"model":"haiku"}' > "$T/conf.json"
err=$("$MC" --claude-dir "$CD" --settings "$T/conf.json" 2>&1 >/dev/null)
check "conflict reported" grep -q 'keeping existing value for model' <<<"$err"
check "conflict keeps existing" is "$(jq -r .model "$S")" opus
"$MC" --claude-dir "$CD" --settings "$ROOT/host/settings.strict.snippet.json" >/dev/null
check "strict adds deny rules" jq -e '.permissions.deny | index("Bash(docker *)")' "$S"
check "strict keeps existing deny" jq -e '.permissions.deny | index("Bash(rm -rf /*)")' "$S"

# Broken JSON: refuse, change nothing.
mkdir -p "$T/bad"; printf '{ "a": 1, // comment\n}' > "$T/bad/settings.json"
cp "$T/bad/settings.json" "$T/bad.orig"
nope  "invalid settings.json refused" "$MC" --claude-dir "$T/bad" --settings "$ROOT/host/settings.snippet.json" 2>/dev/null
check "invalid settings.json untouched" cmp -s "$T/bad/settings.json" "$T/bad.orig"
# Missing files are created.
"$MC" --claude-dir "$T/fresh" --settings "$ROOT/client/claude/settings.snippet.json" --claude-md "$ROOT/client/claude/CLAUDE.md.snippet" >/dev/null
check "creates settings.json" jq -e '.permissions.allow | length > 0' "$T/fresh/settings.json"
check "creates CLAUDE.md" grep -q 'agent-pool:end' "$T/fresh/CLAUDE.md"

echo "17. huge profile (8 cpu / 20 GB)"
cap=$(ap capacity)
check "huge listed, after large" grep -q "large: 4 cpu, 10 GB" <<<"$(sed -n '/large:/,$p' <<<"$cap")"
check "profiles listed smallest first" is "$(grep -oE '^  [a-z]+:' <<<"$cap" | tr -d ' :' | paste -sd,)" "small,medium,large,huge"
err=$(echo big | ap start --profile huge 2>&1 >/dev/null) || true
check "huge refused on a pool too small for it" grep -q "larger than the pool" <<<"$err"
cp "$AGENT_POOL_CONFIG" "$T/config.before-huge"
echo 'PROFILE_huge=""' >> "$AGENT_POOL_CONFIG"
check "PROFILE_huge=\"\" disables it" bash -c "! '$AC' capacity | grep -q huge"
nope "disabled profile refused" bash -c "echo x | ap start --profile huge >/dev/null 2>&1"
cp "$T/config.before-huge" "$AGENT_POOL_CONFIG"
# Real server sizing: pool 10 cpu / 24 GB, 20 threads, lots of free RAM.
printf 'POOL_CPUS=10\nPOOL_MEM_GB=24\nHOST_NCPU=20\nHOST_MIN_FREE_MEM_GB=8\n' >> "$AGENT_POOL_CONFIG"
fake_host 48 1.00
idHu=$(echo "SLEEP=8 very large task" | ap start --profile huge 2>/dev/null)
wait_status "$idHu" running
idM1=$(echo "SLEEP=4 medium alongside" | ap start --profile medium 2>/dev/null)
wait_status "$idM1" running
check "huge + medium run together" is "$(st "$idHu")$(st "$idM1")" runningrunning
idM2=$(echo "second medium" | ap start --profile medium 2>/dev/null)
sleep 2
check "second medium waits for the pool" matches "$(st "$idM2"):$(mf "$idM2" .waiting_for)" '^queued:pool budget'
check "capacity --json: huge would not start now" is "$("$AC" capacity --json | jq -r '.profiles.huge.starts_now')" false
check "huge VM created with 8 cpus / 20g" grep -q "create --name ap-$idHu --cpus 8 --memory 20g" "$FAKE_SBX_DIR/calls.log"
ap wait "$idM2" --timeout 60 >/dev/null; ap wait "$idHu" --timeout 60 >/dev/null
check "all three done" is "$(st "$idHu")$(st "$idM1")$(st "$idM2")" donedonedone
fake_host 25 1.00                       # 25 - 20 < 8 GB to keep free
check "huge needs real free RAM too" matches "$("$AC" capacity --json | jq -r '.profiles.huge.blocked_by')" '^host memory'
fake_host 64 0.10
cp "$T/config.before-huge" "$AGENT_POOL_CONFIG"

echo "18. ap ssh handling: batch mode without a terminal, ssh override, auth hint"
export FAKE_SSH_LOG="$T/ssh.log"; : > "$FAKE_SSH_LOG"
ap capacity >/dev/null
check "no terminal: BatchMode=yes" grep -q "^ssh .*BatchMode=yes" "$FAKE_SSH_LOG"
check "connect timeout set" grep -q "ConnectTimeout=15" "$FAKE_SSH_LOG"
if command -v script >/dev/null; then
  : > "$FAKE_SSH_LOG"
  script -qec "ap capacity >/dev/null" /dev/null >/dev/null 2>&1 || true
  nope "terminal: ssh may prompt (no BatchMode)" grep -q "BatchMode" "$FAKE_SSH_LOG"
fi
mkdir -p "$T/winssh"; cp "$ROOT/tests/fake-bin/ssh" "$T/winssh/ssh.exe"
: > "$FAKE_SSH_LOG"
AGENT_POOL_SSH_BIN="$T/winssh/ssh.exe" ap capacity >/dev/null
check "AGENT_POOL_SSH_BIN is used" grep -q "^ssh.exe " "$FAKE_SSH_LOG"
out=$(FAKE_SSH_AUTH_FAIL=1 ap capacity 2>&1) && rc=0 || rc=$?
check "auth failure: exit 255" is "$rc" 255
check "auth failure: explains ssh-agent" grep -q "ssh-agent" <<<"$out"
check "auth failure: mentions Windows ssh.exe" grep -q "AGENT_POOL_SSH_BIN=/c/Windows/System32/OpenSSH/ssh.exe" <<<"$out"
out=$(echo brief | FAKE_SSH_AUTH_FAIL=1 ap start --profile small 2>&1) && rc=0 || rc=$?
check "start fails fast too" is "$rc" 255
check "no temp refs left after failed start" test -z "$(git for-each-ref refs/agent-pool)"
unset FAKE_SSH_LOG

echo "19. client/install-claude.sh sets up a project (and updates it idempotently)"
IC="$ROOT/client/install-claude.sh"; FH="$T/fakehome"; mkdir -p "$FH/.local/bin"
P="$T/projX"; git init -q "$P"; printf '# Project X\nOur rules.\n' > "$P/CLAUDE.md"
inst() { HOME="$FH" PATH="$FH/.local/bin:$PATH" "$IC" "$@"; }
out=$(inst --project "$P" --dry-run)
check "dry run lists the subagent" grep -q "subagent: would create" <<<"$out"
check "dry run writes nothing" test ! -e "$P/.claude" -a ! -e "$FH/.local/bin/ap"
check "dry run keeps CLAUDE.md" is "$(cat "$P/CLAUDE.md")" "$(printf '# Project X\nOur rules.')"
inst --project "$P" >/dev/null
check "subagent installed in project" grep -q "^name: remote-worker" "$P/.claude/agents/remote-worker.md"
check "subagent stamped with revision" grep -q "from agent-pool $(git -C "$ROOT" rev-parse --short HEAD)" "$P/.claude/agents/remote-worker.md"
check "CLAUDE.md block added, rules kept" bash -c "grep -q 'agent-pool:begin' '$P/CLAUDE.md' && grep -q 'Our rules.' '$P/CLAUDE.md'"
check "ap permissions in settings.local.json" jq -e '.permissions.allow | index("Bash(ap start *)")' "$P/.claude/settings.local.json"
check "settings.local.json git-ignored" git -C "$P" check-ignore -q .claude/settings.local.json
check "ap installed on PATH dir" test -x "$FH/.local/bin/ap"
check "nothing else in user config" test ! -e "$FH/.claude"
cp -r "$P" "$T/projX.after1"
out=$(inst --project "$P")
check "rerun: all up to date" bash -c "! grep -qE 'installed|updated|created|would' <<<'$out'"
check "rerun: files unchanged" diff -r "$P" "$T/projX.after1"
check "rerun: one exclude line" is "$(grep -c settings.local.json "$P/.git/info/exclude")" 1
check "rerun dry-run: up to date" grep -q "everything is up to date" <<<"$(inst --project "$P" --dry-run)"
# A changed subagent upstream gets updated; a revision-only change does not.
sed -i 's/^<!-- installed by agent-pool.*/<!-- installed by agent-pool\/client\/install-claude.sh from agent-pool oldrev; rerun it to update -->/' "$P/.claude/agents/remote-worker.md"
check "revision-only difference: up to date" grep -q "subagent: up to date" <<<"$(inst --project "$P")"
echo "local tweak" >> "$P/.claude/agents/remote-worker.md"
check "changed subagent: updated" grep -q "subagent: installed" <<<"$(inst --project "$P")"
nope "local tweak replaced" grep -q "local tweak" "$P/.claude/agents/remote-worker.md"
# .claude/CLAUDE.md is used when the project keeps its CLAUDE.md there.
P2="$T/projY"; git init -q "$P2"; mkdir -p "$P2/.claude"; echo "# Y" > "$P2/.claude/CLAUDE.md"
inst --project "$P2" --no-ap >/dev/null
check "uses .claude/CLAUDE.md if that's where it lives" bash -c "grep -q 'agent-pool:begin' '$P2/.claude/CLAUDE.md' && test ! -e '$P2/CLAUDE.md'"
nope "refuses the agent-pool repo itself" inst --project "$ROOT" --no-ap --dry-run
# --user installs into ~/.claude instead.
inst --user --no-ap >/dev/null
check "user mode: subagent in ~/.claude/agents" test -f "$FH/.claude/agents/remote-worker.md"
check "user mode: block in ~/.claude/CLAUDE.md" grep -q 'agent-pool:begin' "$FH/.claude/CLAUDE.md"
check "user mode: permissions in ~/.claude/settings.json" jq -e '.permissions.allow | length > 0' "$FH/.claude/settings.json"

echo "20. ap finds Windows' OpenSSH by itself in Git Bash"
mkdir -p "$T/mingw"; printf '#!/bin/sh\necho MINGW64_NT-10.0-22631\n' > "$T/mingw/uname"; chmod +x "$T/mingw/uname"
export FAKE_SSH_LOG="$T/ssh2.log"
# usage: which_ssh [uname-dir] VAR=value...  -> prints the ssh program ap ran
which_ssh() {
  local p=$PATH; if [[ "${1:-}" == mingw ]]; then p="$T/mingw:$PATH"; shift; fi
  : > "$FAKE_SSH_LOG"
  env -u SSH_AUTH_SOCK -u AGENT_POOL_SSH_BIN PATH="$p" AGENT_POOL_WIN_SSH="$T/winssh/ssh.exe" "$@" ap capacity >/dev/null 2>&1 || true
  awk '{print $1}' "$FAKE_SSH_LOG"
}
check "Git Bash, no agent socket: uses Windows ssh.exe" is "$(which_ssh mingw)" ssh.exe
check "Git Bash with SSH_AUTH_SOCK: keeps Git Bash ssh" is "$(which_ssh mingw SSH_AUTH_SOCK=/tmp/agent.sock)" ssh
check "AGENT_POOL_SSH_BIN still wins" is "$(which_ssh mingw AGENT_POOL_SSH_BIN=ssh)" ssh
check "no Windows ssh.exe: falls back to ssh" is "$(which_ssh mingw AGENT_POOL_WIN_SSH="$T/nope.exe")" ssh
check "Linux: plain ssh" is "$(which_ssh)" ssh
out=$(env -u SSH_AUTH_SOCK -u AGENT_POOL_SSH_BIN PATH="$T/mingw:$PATH" AGENT_POOL_WIN_SSH="$T/winssh/ssh.exe" FAKE_SSH_AUTH_FAIL=1 ap capacity 2>&1) || true
check "hint names the auto-detected ssh" grep -q "auto-detected Windows OpenSSH" <<<"$out"
unset FAKE_SSH_LOG

echo "21. ap start with core.autocrlf=true: no CRLF warnings, no extra snapshot commit"
git clone -q -b main "https://github.com/test/proj.git" "$T/crlf" 2>/dev/null
( cd "$T/crlf" && git config core.autocrlf true
  for i in $(seq 1 30); do printf 'line\n' > "f$i.txt"; done
  git add . 2>/dev/null && git commit -qm "lf files" && git push -q origin HEAD:main 2>/dev/null )
err=$(cd "$T/crlf" && echo "clean tree" | ap start --profile small 2>&1 >"$T/crlf.id")
idC=$(cat "$T/crlf.id")
nope  "no 'LF will be replaced' warnings" grep -q "will be replaced by CRLF" <<<"$err"
check "clean checkout: snapshot is HEAD itself" is "$(git bundle list-heads "$J/$idC/input/repo.bundle" | awk '{print $1}')" "$(git -C "$T/crlf" rev-parse HEAD)"
( cd "$T/crlf" && printf 'line\nchanged\n' > f1.txt )
err=$(cd "$T/crlf" && echo "dirty tree" | ap start --profile small 2>&1 >"$T/crlf.id2")
idC2=$(cat "$T/crlf.id2")
nope  "dirty tree: still no warnings" grep -q "will be replaced by CRLF" <<<"$err"
nope  "dirty tree: snapshot is a new commit" is "$(git bundle list-heads "$J/$idC2/input/repo.bundle" | awk '{print $1}')" "$(git -C "$T/crlf" rev-parse HEAD)"
check "user's autocrlf setting untouched" is "$(git -C "$T/crlf" config core.autocrlf)" true
ap wait "$idC" --timeout 60 >/dev/null || true; ap wait "$idC2" --timeout 60 >/dev/null || true

echo "22. merge-claude-config without jq: Python backend gives the same result"
for be in jq python; do
  D="$T/be-$be"; mkdir -p "$D"; cp "$T/settings.orig" "$D/settings.json"
  MERGE_CLAUDE_CONFIG_JSON=$be "$MC" --claude-dir "$D" --settings "$ROOT/host/settings.snippet.json" >/dev/null
done
check "python output == jq output (byte for byte)" cmp -s "$T/be-jq/settings.json" "$T/be-python/settings.json"
PYM() { MERGE_CLAUDE_CONFIG_JSON=python "$MC" "$@"; }
cp "$T/be-python/settings.json" "$T/pyafter"
PYM --claude-dir "$T/be-python" --settings "$ROOT/host/settings.snippet.json" >/dev/null
check "python: rerun changes nothing" cmp -s "$T/be-python/settings.json" "$T/pyafter"
check "python: hook kept" is "$(jq -c .hooks "$T/be-python/settings.json")" "$(jq -c .hooks "$T/settings.orig")"
err=$(PYM --claude-dir "$T/be-python" --settings "$T/conf.json" 2>&1 >/dev/null)
check "python: conflict reported" grep -q 'keeping existing value for model' <<<"$err"
nope  "python: invalid JSON refused" PYM --claude-dir "$T/bad" --settings "$ROOT/host/settings.snippet.json" 2>/dev/null
check "python: invalid JSON untouched" cmp -s "$T/bad/settings.json" "$T/bad.orig"
PYM --claude-dir "$T/py-fresh" --settings "$ROOT/client/claude/settings.snippet.json" --claude-md "$ROOT/client/claude/CLAUDE.md.snippet" >/dev/null
check "python: creates settings.json" jq -e '.permissions.allow | length > 0' "$T/py-fresh/settings.json"
check "python: creates missing CLAUDE.md" grep -q 'agent-pool:end' "$T/py-fresh/CLAUDE.md"
check "python: LF line endings" bash -c "! grep -q $'\r' '$T/py-fresh/settings.json'"
# Neither jq nor Python: settings refused untouched, CLAUDE.md still works.
nope  "no backend: settings refused" env MERGE_CLAUDE_CONFIG_JSON=none "$MC" --claude-dir "$T/none" --settings "$ROOT/client/claude/settings.snippet.json" 2>/dev/null
check "no backend: CLAUDE.md alone works" env MERGE_CLAUDE_CONFIG_JSON=none "$MC" --claude-dir "$T/none" --claude-md "$ROOT/client/claude/CLAUDE.md.snippet"
P3="$T/projZ"; git init -q "$P3"
out=$(MERGE_CLAUDE_CONFIG_JSON=none HOME="$FH" "$IC" --project "$P3" --no-ap 2>&1)
check "installer without backend: CLAUDE.md created" grep -q 'agent-pool:begin' "$P3/CLAUDE.md"
check "installer without backend: lists rules to add" grep -q 'Bash(ap start \*)' <<<"$out"
check "installer without backend: subagent installed" test -f "$P3/.claude/agents/remote-worker.md"
check "snippet says use the Bash tool" grep -q "not PowerShell" "$P3/CLAUDE.md"

echo "23. per-job model and effort"
idMo=$(echo "use opus" | ap start --profile small --model opus --effort high 2>/dev/null)
ap wait "$idMo" --timeout 60 >/dev/null
check "model stored" is "$(mf "$idMo" .model)" opus
check "effort stored" is "$(mf "$idMo" .effort)" high
check "claude got --model/--effort" grep -q "model=opus effort=high" "$FAKE_SBX_DIR/ap-$idMo/home/agent/claude-args.log"
check "model used recorded from init" is "$(mf "$idMo" .model_used)" opus
check "effort used recorded" is "$(mf "$idMo" .effort_used)" high
check "list shows model/effort" grep -q "$idMo.*opus/high" <<<"$(ap list)"
check "result shows model" grep -q "^model: opus | effort: high" <<<"$(ap result "$idMo")"
check "logs show init model" grep -q "^\[init\] model=opus" <<<"$(ap logs "$idMo")"
echo "switch to sonnet" | ap followup "$idMo" --model sonnet >/dev/null
ap wait "$idMo" --timeout 60 >/dev/null
check "followup --model passed" grep -q "model=sonnet effort=high" "$FAKE_SBX_DIR/ap-$idMo/home/agent/claude-args.log"
check "models used lists both" is "$(mf "$idMo" '.models_used | join(",")')" "opus,sonnet"
idDf=$(echo "default model" | ap start --profile small 2>/dev/null)
ap wait "$idDf" --timeout 60 >/dev/null
check "no model: no --model passed" grep -q "model=none effort=none" "$FAKE_SBX_DIR/ap-$idDf/home/agent/claude-args.log"
check "no model: reported model recorded" is "$(mf "$idDf" .model_used)" claude-default-model
nope "invalid effort rejected" bash -c "echo x | ap start --profile small --effort turbo >/dev/null 2>&1"
nope "invalid model name rejected" bash -c "echo x | ap start --profile small --model 'op;us' >/dev/null 2>&1"
cp "$AGENT_POOL_CONFIG" "$T/config.before-models"
printf 'WORKER_MODELS="opus sonnet"\nWORKER_MODEL=sonnet\nWORKER_EFFORT=medium\n' >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small --model haiku 2>&1 >/dev/null) || true
check "allow-list rejects other models" grep -q "disallowed model 'haiku' (allowed: opus sonnet)" <<<"$err"
nope "allow-list rejects followup model too" bash -c "echo x | ap followup $idMo --model haiku >/dev/null 2>&1"
idSv=$(echo "server defaults" | ap start --profile small 2>/dev/null)
ap wait "$idSv" --timeout 60 >/dev/null
check "server default model/effort used" grep -q "model=sonnet effort=medium" "$FAKE_SBX_DIR/ap-$idSv/home/agent/claude-args.log"
cp "$T/config.before-models" "$AGENT_POOL_CONFIG"
idNe=$(echo "old claude" | FAKE_CLAUDE_NO_EFFORT=1 ap start --profile small --effort max 2>/dev/null)
ap wait "$idNe" --timeout 60 >/dev/null
check "unsupported effort not passed" grep -q "effort=none" "$FAKE_SBX_DIR/ap-$idNe/home/agent/claude-args.log"
check "unsupported effort explained" grep -q "does not support --effort" <<<"$(ap result "$idNe")"

echo "24. bootstrap: base packages + apt retries"
idAp=$(echo "needs a compiler" | FAKE_APT_FAIL_ONCE=1 ap start --profile small 2>/dev/null)
ap wait "$idAp" --timeout 60 >/dev/null
SBH="$FAKE_SBX_DIR/ap-$idAp/home/agent"
check "base packages installed" bash -c "grep -qx build-essential '$SBH/installed' && grep -qx pkg-config '$SBH/installed'"
check "mirror hiccup retried" is "$(grep -c 'apt-get.*install' "$SBH/apt.log")" 2
check "apt retries configured for the VM" grep -q 'Acquire::Retries "5"' "$FAKE_SBX_DIR/ap-$idAp/etc/apt/apt.conf.d/80-agent-pool-retries"
check "job still done" is "$(st "$idAp")" done
check "commits get the default e-mail agent-pool@localhost (no noreply.github.com address)" bash -c "HOME='$SBH' git config --global user.email | grep -qx agent-pool@localhost && HOME='$SBH' git config --global user.name | grep -qx agent-pool"
printf 'WORKER_GIT_EMAIL="bot@example.invalid"\n' >> "$AGENT_POOL_CONFIG"
idGe=$(echo "own e-mail" | ap start --profile small 2>/dev/null); ap wait "$idGe" --timeout 60 >/dev/null
check "WORKER_GIT_EMAIL sets the commit e-mail" bash -c "HOME='$FAKE_SBX_DIR/ap-$idGe/home/agent' git config --global user.email | grep -qx bot@example.invalid"
cp "$T/config.before-models" "$AGENT_POOL_CONFIG"
printf 'WORKER_APT_PACKAGES=""\n' >> "$AGENT_POOL_CONFIG"
idNp=$(echo "no packages" | ap start --profile small 2>/dev/null)
ap wait "$idNp" --timeout 60 >/dev/null
check "WORKER_APT_PACKAGES empty: no apt install" bash -c "! grep -q install '$FAKE_SBX_DIR/ap-$idNp/home/agent/apt.log' 2>/dev/null"
cp "$T/config.before-models" "$AGENT_POOL_CONFIG"

echo "25. start report, run limits, timeouts, per-run model and tokens"
# A1: stdout is just the id, the report goes to stderr.
out=$(echo "report me" | ap start --profile small --model sonnet --effort high 2>"$T/rep.err")
check "stdout is only the job id" matches "$out" '^j-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
check "summary line" grep -qE "^$out \| small 1 cpu / 2 GB \| sonnet/high \| limit 3h \| (running|done)" "$T/rep.err"
check "pool line" grep -qE "^pool: cpu [0-9]+/3 mem [0-9]+/8 GB, running [0-9]+, queued [0-9]+" "$T/rep.err"
ap wait "$out" --timeout 60 >/dev/null
idA=$(echo "SLEEP=6 holder" | ap start --profile medium 2>/dev/null); wait_status "$idA" running
idB=$(echo "waits" | ap start --profile medium 2>"$T/rep2.err")
check "queued job: state with reason" grep -q "| queued: pool budget" "$T/rep2.err"
check "queued job: when it starts" grep -q "starts when 1 cpu / 0 GB more are free; running now: $idA (medium)" "$T/rep2.err"
ap wait "$idB" --timeout 60 >/dev/null
# A2: default vs maximum run limit.
check "capacity shows run limits" grep -q "^run limit: default 3h, max 12h" <<<"$(ap capacity)"
check "capacity --json run limits" is "$("$AC" capacity --json | jq -c .run_limit_secs)" '{"default":10800,"max":43200}'
idT=$(echo "long job" | ap start --profile small --timeout 25200 2>/dev/null)
check "7h limit accepted" is "$(mf "$idT" .timeout_secs)" 25200
ap wait "$idT" --timeout 60 >/dev/null
err=$(echo x | ap start --profile small --timeout 50000 2>&1 >/dev/null) || true
check "above max refused, names max" grep -q "12h max" <<<"$err"
check "worker told its deadline" grep -q "this run may take 7h; it is stopped at [0-9][0-9]:[0-9][0-9] UTC" "$FAKE_SBX_DIR/ap-$idT/home/agent/system-prompt.txt"
# A3/A4: timeouts. Short limits for the test: min 2 s, 2 s wrap-up reserve.
cp "$AGENT_POOL_CONFIG" "$T/config.before-timeouts"
printf 'JOB_MIN_TIMEOUT_SECS=2\nWRAPUP_SECS=2\n' >> "$AGENT_POOL_CONFIG"
idW=$(echo "SLEEP=30 too slow" | ap start --profile small --timeout 10 2>/dev/null)
ap wait "$idW" --timeout 60 >/dev/null && rc=0 || rc=$?
check "timed out: wait exit 1" is "$rc" 1
check "status timed_out (not failed)" is "$(st "$idW")" timed_out
check "wrap-up turn ran" is "$(mf "$idW" '.run_log[-1].wrapup')" true
check "wrap-up got the time-limit message" grep -q "Your time limit is reached" "$FAKE_SBX_DIR/ap-$idW/home/agent/prompts.log"
check "wrap-up wrote a real result.md" grep -q "did the thing" "$J/$idW/result.md"
check "tokens kept: stream part + wrap-up" is "$(mf "$idW" '.tokens_total | "\(.input) \(.output) \(.cache_write) \(.cache_read)"')" "1313 85050 121200 4105000"
check "cost of the wrap-up kept" is "$(mf "$idW" .cost_usd)" 0.12
r=$(ap result "$idW")
check "result explains timeout + followup" grep -q "hit its time limit.*ap followup $idW" <<<"$(tr '\n' ' ' <<<"$r")"
idX=$(echo "SLEEP=30 no wrap-up" | ap start --profile small --timeout 5 2>/dev/null)
ap wait "$idX" --timeout 60 >/dev/null || true
check "short limit: timed_out without wrap-up" is "$(st "$idX"):$(mf "$idX" '.run_log[-1].wrapup // false')" "timed_out:false"
check "placeholder says time limit" grep -q "hit its time limit before the worker wrote result.md" "$J/$idX/result.md"
check "partial tokens from the stream" grep -q "in 13 out 50 cache-w 1.2k cache-r 5k | turns 2 (partial, from stream)" <<<"$(ap result "$idX")"
echo "finish it" | ap followup "$idX" --timeout 60 >/dev/null
ap wait "$idX" --timeout 60 >/dev/null
check "followup after timeout finishes the job" is "$(st "$idX")" done
check "followup --timeout stored" is "$(mf "$idX" .timeout_secs)" 60
cp "$T/config.before-timeouts" "$AGENT_POOL_CONFIG"
# A5: model column follows the current run; arrow while a model switch is queued.
idO=$(echo "opus first" | ap start --profile small --model opus 2>/dev/null); ap wait "$idO" --timeout 60 >/dev/null
idH=$(echo "SLEEP=6 fill pool" | ap start --profile medium 2>/dev/null); wait_status "$idH" running
idF=$(echo "SLEEP=6 fill more" | ap start --profile small 2>/dev/null); wait_status "$idF" running
echo "cheaper now" | ap followup "$idO" --model sonnet >/dev/null 2>&1
check "queued switch shows opus→sonnet" grep -q "$idO.*opus→sonnet" <<<"$(ap list)"
ap wait "$idO" --timeout 60 >/dev/null
check "after the run: sonnet" bash -c "ap list | grep '$idO' | grep -q ' sonnet ' && ! ap list | grep '$idO' | grep -q opus"
# A6: per-run tokens in result and --json.
r=$(ap result "$idO")
check "result lists run 1" grep -q "run 1 start: done | opus | in 1.3k out 85k cache-w 120k cache-r 4.1M | turns 3 | 2m | \$0.12" <<<"$r"
check "result lists run 2" grep -q "run 2 followup: done | sonnet |" <<<"$r"
check "result total" grep -q "total: in 2.6k out 170k cache-w 240k cache-r 8.2M | turns 6" <<<"$r"
j=$(ap result "$idO" --json)
check "--json per-run usage" is "$(jq -c '[.runs[].usage.output]' <<<"$j")" "[85000,85000]"
check "--json totals" is "$(jq .tokens_total.cache_read <<<"$j")" 8200000
check "--json runs carry model" is "$(jq -c '[.runs[].model]' <<<"$j")" '["opus","sonnet"]'
ap wait "$idH" --timeout 60 >/dev/null; ap wait "$idF" --timeout 60 >/dev/null

echo "26. dependencies, conditions, placeholders, followups that wait"
fin() { local i; for i in $(seq 1 120); do is_fin "$(st "$1")" && return 0; sleep 0.5; done; return 1; }
is_fin() { case "$1" in done|failed|stopped|timed_out|cancelled|skipped) return 0;; esac; return 1; }
idA=$(echo "SLEEP=4 build A" | ap start --profile small 2>/dev/null); wait_status "$idA" running
idB=$(echo "after A" | ap start --profile small --after "$idA" 2>"$T/dep.err")
check "dependent job waits" is "$(st "$idB")" waiting
check "report says what it waits for" grep -q "| waiting: after $idA" "$T/dep.err"
check "list shows waiting(after-…)" grep -q "$idB *waiting(after-$idA)" <<<"$(ap list)"
check "waiting job takes no budget" grep -q "^cpu 1/3" <<<"$(ap capacity)"
fin "$idB"
check "released and done after A" is "$(st "$idA")$(st "$idB")" donedone
check "started after A finished" test "$(mf "$idB" .started_at)" -ge "$(mf "$idA" .finished_at)"
idF=$(echo "please FAIL" | ap start --profile small 2>/dev/null)
idC=$(echo "never" | ap start --profile small --after "$idF" 2>/dev/null)
idD=$(echo "runs anyway" | ap start --profile small --after "$idF" --after-any 2>/dev/null)
fin "$idC"; fin "$idD"
check "failed predecessor cancels" is "$(st "$idC")" cancelled
check "cancel reason named" grep -q "cancelled: $idF ended failed" <<<"$(mf "$idC" .error)"
check "--after-any runs anyway" is "$(st "$idD")" done
# Conditions on a review's FINDINGS line.
idR=$(echo "review REVIEW_FINDINGS:none" | ap start --profile small 2>/dev/null); fin "$idR"
idS=$(echo "fix" | ap start --profile small --after "$idR" --if "findings($idR) > 0" 2>/dev/null); fin "$idS"
check "--if false: skipped (not failed)" is "$(st "$idS")" skipped
check "wait on skipped exits 0" ap wait "$idS" --timeout 10
idT=$(echo "ok" | ap start --profile small --after "$idR" --if "findings($idR) == 0 and status($idR) == done" 2>/dev/null); fin "$idT"
check "--if true (and): runs" is "$(st "$idT")" done
idU=$(echo "x" | ap start --profile small --after "$idA" --if "findings($idA) > 0" 2>/dev/null); fin "$idU"
check "no FINDINGS line: cancelled with reason" bash -c "[[ '$(st "$idU")' == cancelled ]] && grep -q 'no FINDINGS: line' <<<'$(mf "$idU" .error)'"
nope "--if without --after refused" bash -c "echo x | ap start --profile small --if 'findings(j-20260101-000000-0000) > 0' >/dev/null 2>&1"
nope "--after unknown job refused" bash -c "echo x | ap start --profile small --after j-20260101-000000-0000 >/dev/null 2>&1"
# Placeholders and --base-job.
idV=$(printf 'branch={{branch:%s}} base={{base:%s}}\nRESULT<<{{result:%s}}>>\nDIFF<<{{diffstat:%s}}>>\n' "$idA" "$idA" "$idA" "$idA" \
      | ap start --profile small --base-job "$idA" 2>/dev/null); fin "$idV"
P="$FAKE_SBX_DIR/ap-$idV/home/agent/prompts.log"
check "{{branch:}} filled" grep -q "branch=agent/$idA " "$P"
check "{{base:}} filled with A's start commit" grep -q "base=$(mf "$idA" .base_commit)" "$P"
check "{{result:}} filled" grep -q "did the thing" "$P"
check "{{diffstat:}} filled" grep -q "work.txt" "$P"
check "--base-job: started from A's pushed branch" git -C "$FAKE_SBX_DIR/ap-$idV/home/agent/workspace/repo" merge-base --is-ancestor "$(git ls-remote origin "agent/$idA" | cut -f1)" HEAD
check "--base-job: base described" grep -q "the result of job $idA" <<<"$(mf "$idV" .base_desc)"
idW=$(echo "x {{result:j-20260101-000000-dead}}" | ap start --profile small --after "$idA" 2>/dev/null); fin "$idW"
check "unfillable placeholder: failed with message" bash -c "[[ '$(st "$idW")' == failed ]] && grep -q 'no such job' <<<'$(mf "$idW" .error)'"
# A followup that waits for a review, in the same (warm) sandbox.
idR2=$(echo "review REVIEW_FINDINGS:2 (high 1, medium 1, low 0)" | ap start --profile small 2>/dev/null); fin "$idR2"
printf 'fix these: {{result:%s}}\n' "$idR2" > "$T/fixmsg"
ap followup "$idA" --after "$idR2" --if "findings_high($idR2) > 0" --message-file "$T/fixmsg" >/dev/null 2>"$T/fu.err"
check "deferred followup reported" grep -q "followup 1 queued on this job | waiting: after $idR2" "$T/fu.err"
for i in $(seq 1 60); do [[ "$(mf "$idA" '.followup_queue[0].status')" == done ]] && break; sleep 0.5; done
check "followup ran after the review" is "$(mf "$idA" '.followup_queue[0].status')" done
check "followup got the review's result" grep -q "fix these:.*FINDINGS: 2 (high 1" <<<"$(tr '\n' ' ' < "$FAKE_SBX_DIR/ap-$idA/home/agent/prompts.log")"
check "same sandbox, run 2" is "$(mf "$idA" .runs)" 2

echo "27. chains"
mkdir -p "$T/proj/briefs"
cat > "$T/proj/briefs/build.md" <<'EOF'
Build the feature.
EOF
cat > "$T/proj/chain.yaml" <<'EOF'
name: test-chain
steps:
  build:
    profile: small
    model: sonnet
    brief_file: briefs/build.md
  review:
    after: build
    base_job: build
    profile: small
    model: haiku
    brief: |
      Review {{base:build}}..{{branch:build}} (read only).
      REVIEW_FINDINGS:2 (high 1, medium 1, low 0)
  fix:
    followup_of: build
    after: review
    if: findings(review) > 0
    model: haiku
    message: |
      An independent reviewer found: {{result:review}}
  rereview:
    after: fix
    base_job: build
    if: findings_high(review) > 0
    profile: small
    brief: |
      Re-review. REVIEW_FINDINGS:none
  celebrate:
    after: review
    if: findings(review) == 0
    profile: small
    brief: never runs
EOF
( cd "$T/proj" && git add briefs chain.yaml && git commit -qm "chain files" )
cid=$(cd "$T/proj" && ap chain start chain.yaml 2>"$T/chain.err")
check "chain id printed" matches "$cid" '^c-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
check "chain report: one line per step" is "$(grep -c ' | ' "$T/chain.err")" 5
check "chain report: fix is a followup" grep -qE "^fix \| followup of j-.* \| same sandbox \(small 1 cpu / 2 GB\) \| haiku \| limit 3h \| (waiting: after j-|queued|running|done)" "$T/chain.err"
check "chain report: build keeps its own model" grep -q "^build | j-.* | small 1 cpu / 2 GB | sonnet | limit 3h" "$T/chain.err"
check "chain report: pool line" grep -q "^pool: cpu .*, waiting [0-9]" "$T/chain.err"
for i in $(seq 1 120); do
  states=$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')
  [[ "$states" =~ (waiting|queued|running|starting|pending) ]] || break; sleep 0.5
done
check "chain finished: build,review,fix,rereview done; celebrate skipped" is "$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | join(" ")')" \
  "build=done review=done fix=done rereview=done celebrate=skipped"
cs=$(ap chain status "$cid")
check "status table shows findings" grep -q "review .* 2 (high 1, medium 1, low 0)" <<<"$cs"
check "status shows why skipped" grep -q "celebrate: skipped: condition false: findings(j-" <<<"$cs"
bj=$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step=="build") | .job')
rj=$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step=="rereview") | .job')
check "brief_file sent with the chain" grep -q "Build the feature." "$FAKE_SBX_DIR/ap-$bj/home/agent/prompts.log"
check "fix ran in build's sandbox with the review" grep -q "An independent reviewer found:" "$FAKE_SBX_DIR/ap-$bj/home/agent/prompts.log"
check "rereview saw the fix commit" is "$(git -C "$FAKE_SBX_DIR/ap-$rj/home/agent/workspace/repo" log --oneline | grep -c 'fake work')" 3
check "chain logs per step" grep -q "^\[init\] model=haiku" <<<"$(ap chain logs "$cid" review)"
check "chain list" grep -q "$cid *test-chain" <<<"$(ap chain list)"
nope "other key can't delete the chain" bash -c "FAKE_SSH_OWNER=other ap chain delete $cid >/dev/null 2>&1"
ap chain delete "$cid" >/dev/null
check "chain delete removes its jobs" test ! -d "$J/$bj" -a ! -d "$J/$rj"
printf 'steps:\n  a:\n    brief: x\n    color: red\n' > "$T/proj/bad.yaml"
err=$(cd "$T/proj" && ap chain start bad.yaml 2>&1 >/dev/null) || true
check "unknown key rejected" grep -q "step a: unknown key color" <<<"$err"
printf 'steps:\n  a:\n    after: b\n    brief: x\n  b:\n    after: a\n    brief: y\n' > "$T/proj/cycle.yaml"
err=$(cd "$T/proj" && ap chain start cycle.yaml 2>&1 >/dev/null) || true
check "cycle rejected" grep -q "in a circle" <<<"$err"
check "nothing created by rejected chains" is "$(ap chain list | grep -c '^c-')" 0

echo "28. waiting jobs survive their runner dying (server restart)"
echo "RESPAWN_GRACE_SECS=1" >> "$AGENT_POOL_CONFIG"
idA=$(echo "SLEEP=5 first" | ap start --profile small 2>/dev/null); wait_status "$idA" running
idB=$(echo "second" | ap start --profile small --after "$idA" 2>/dev/null); sleep 1
oldpid=$(mf "$idB" .runner_pid)
pkill -KILL -s "$oldpid" || true; sleep 2
"$AC" tick; sleep 1
check "a new runner took over (tick / reaper)" bash -c "[[ '$(mf "$idB" .runner_pid)' != '$oldpid' ]] && pgrep -f 'agentctl _run $idB' >/dev/null"
fin "$idB"
check "resumed job ran after its predecessor" is "$(st "$idB")" done
nope "tick is admin-only over ssh" bash -c "SSH_ORIGINAL_COMMAND='agentctl tick' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"
nope "--chain rejected over ssh" bash -c "SSH_ORIGINAL_COMMAND='agentctl start --chain c-1 --brief -' '$ROOT/bin/agentctl-ssh' laptop </dev/null >/dev/null 2>&1"

echo "29. dashboard: snapshot, vmstat, collector"
cp "$AGENT_POOL_CONFIG" "$T/config.before-dash"
printf 'POOL_CPUS=10\nPOOL_MEM_GB=24\nHOST_NCPU=20\nHOST_MIN_FREE_MEM_GB=8\n' >> "$AGENT_POOL_CONFIG"
fake_host 48 1.00
# Without --desc, the brief's first line is the job's description (in the snapshot); the rest stays private.
idS1=$(printf 'Snapshot test job\nSECRET-BRIEF-TEXT SLEEP=30\n' | ap start --profile large --timeout 3600 2>/dev/null); wait_status "$idS1" running
idS2=$(echo "SLEEP=30 second" | ap start --profile medium --timeout 1800 2>/dev/null); wait_status "$idS2" running
idQ=$(echo "big one" | ap start --profile huge 2>/dev/null); sleep 2
: > "$FAKE_SBX_DIR/calls.log"
"$AC" snapshot --json > "$T/snap.json"; snap=$(cat "$T/snap.json")
check "snapshot is JSON with schema 1" is "$(jq .schema <<<"$snap")" 1
check "snapshot has all sections" is "$(jq -c 'keys' <<<"$snap")" '["apdash_secrets","capacity","chains","codex","dashboard_write","disk","generated_at","history","host","jobs","models","provider_hosts_allowed","provider_hosts_dashboard","provider_wires_allowed","providers","providers_registry_error","providers_rev","providers_updated_at","providers_updated_by","sandboxes","schema","usage","version","vibe","vms","warnings"]'
check "snapshot: disk free and total" jq -e '.disk.total_gb > 0 and .disk.free_gb >= 0' "$T/snap.json"
nope "no brief text in snapshot" grep -q SECRET-BRIEF-TEXT "$T/snap.json"
check "snapshot: only the brief's first line, as the derived description" is "$(jq -r --arg i "$idS1" '.jobs[] | select(.id == $i) | "\(.description)|\(.description_auto)"' "$T/snap.json")" "Snapshot test job|true"
nope "no result text in snapshot" grep -q 'did the thing' "$T/snap.json"
check "allowlist: no runner_pid / pending_msg / session_id / followup bodies" \
  is "$(jq '[.jobs[] | keys[] | select(IN("runner_pid","pending_msg","session_id","log_offset","base_commit","followup_queue"))] | length' <<<"$snap")" 0
check "only 'sbx ls' was called (with --no-input)" is "$(sort -u "$FAKE_SBX_DIR/calls.log")" "sbx --no-input ls --json"
check "sandboxes from sbx ls" jq -e --arg n "ap-$idS1" '.sandboxes | map(.name) | index($n)' "$T/snap.json"
eta=$(jq --arg q "$idQ" '.jobs[] | select(.id == $q) | .eta.no_later_than' <<<"$snap")
dl=$(jq --arg j "$idS1" '.jobs[] | select(.id == $j) | .deadline' <<<"$snap")
check "queued huge: position 1" is "$(jq --arg q "$idQ" '.jobs[] | select(.id == $q) | .queue_position' <<<"$snap")" 1
check "queued huge: ETA = the large job's deadline (frees enough)" is "$eta" "$dl"
idQ2=$(echo "after the huge one" | ap start --profile huge 2>/dev/null); sleep 2
"$AC" snapshot --json > "$T/snap2.json"
eta2=$(jq --arg q "$idQ2" '.jobs[] | select(.id == $q) | .eta.no_later_than' "$T/snap2.json")
check "job behind the huge one: ETA after the huge one's own limit" test "$eta2" -ge "$((dl + 10800))"
check "ETA labelled as an estimate" grep -q "^estimate" <<<"$(jq -r --arg q "$idQ2" '.jobs[] | select(.id == $q) | .eta.basis' "$T/snap2.json")"
# A queued job that can never fit (pool shrunk below it) must not delay the jobs behind it.
echo "POOL_CPUS=7" >> "$AGENT_POOL_CONFIG"
idM=$(echo "medium behind" | ap start --profile medium 2>/dev/null); sleep 2
"$AC" snapshot --json > "$T/snap3.json"
dl2=$(jq --arg j "$idS2" '.jobs[] | select(.id == $j) | .deadline' "$T/snap3.json")
check "impossible job ahead: its ETA is unknown" is "$(jq --arg q "$idQ" '.jobs[] | select(.id == $q) | .eta.no_later_than' "$T/snap3.json")" null
check "impossible job ahead: the medium job's ETA isn't pushed back" is "$(jq --arg q "$idM" '.jobs[] | select(.id == $q) | .eta.no_later_than' "$T/snap3.json")" "$dl2"
"$AC" stop "$idM" >/dev/null; echo "POOL_CPUS=10" >> "$AGENT_POOL_CONFIG"
"$AC" stop "$idQ2" >/dev/null
# snapshot never reaps: a dead runner stays as it is
pkill -KILL -s "$(mf "$idS2" .runner_pid)" || true; sleep 1
before=$(stat -c %Y "$J/$idS2/meta.json"); "$AC" snapshot --json >/dev/null
check "snapshot leaves a dead-runner job alone" bash -c "[[ '$(jq -r .status "$J/$idS2/meta.json")' == running && '$(stat -c %Y "$J/$idS2/meta.json")' == '$before' ]]"
nope "snapshot spawned no runner" pgrep -f "agentctl _run $idS2"
nope "snapshot is admin-only over ssh" bash -c "SSH_ORIGINAL_COMMAND='agentctl snapshot --json' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"
nope "snapshot refuses remote callers" bash -c "AGENT_POOL_OWNER=laptop '$AC' snapshot --json >/dev/null 2>&1"
# static guarantee: the read-only paths contain no mutating calls
ropol='models_json|target_json|catalog_names|policy_load|pins_json|cfg_allows|_cfg_allows_in'
ro=$(awk '/^(cmd_snapshot|capacity_json|chain_status_json|codex_status_json|vibe_status_json|sched_holds|'"$ropol"')\(\) \{/,/^\}/' "$AC"; cat "$ROOT/bin/agentpool-vmstat")
nope "read-only code has no sbx exec/stop/rm/create/start, reap, spawn or mset" \
  grep -qE '("\$SBX"|sbx_qt?( [0-9]+)?) (exec|stop|rm|create|start|run|secret|policy)|reap_dead|spawn_runner|(^|[^_])mset |_mset |locked |reg_commit|provider_apply' <<<"$ro"
check "the model policy reading code is part of that check" grep -q "^models_json() {" <<<"$ro"
nope "the model policy reading code writes no files" grep -qE '>> *"|> *"\$|(^|[ ;(])(mv|cp|rm|tee|mkdir|chmod|touch) |policy_write|_policy_commit|agy_models_refresh|codex_models_refresh|vibe_models_refresh|codex_hold_set|provider_models_refresh|providers_refresh_tick|provider_http_get' \
  <<<"$(awk '/^('"$ropol"')\(\) \{/,/^\}/' "$AC")"
# vmstat on a fake /proc: two VMs (one with a child), another uid's look-alike, the sbx daemon
VP="$T/vproc"; vmk() { local root=$1 pid=$2 ppid=$3 uid=$4 ticks=$5 start=$6 rss=$7 pss=$8; shift 8
  mkdir -p "$root/$pid"; printf 'Uid:\t%s\t%s\t%s\t%s\nVmRSS:\t%s kB\n' "$uid" "$uid" "$uid" "$uid" "$rss" > "$root/$pid/status"
  echo "$pid (x y) S $ppid 0 0 0 0 0 0 0 0 0 $((ticks/2)) $((ticks-ticks/2)) 0 0 20 0 1 0 $start 0" > "$root/$pid/stat"
  printf 'Pss: %s kB\n' "$pss" > "$root/$pid/smaps_rollup"; printf '%s\0' "$@" > "$root/$pid/cmdline"; }
for r in a b; do mkdir -p "$VP/$r"; echo "btime 1700000000" > "$VP/$r/stat"; done
vmk "$VP/a" 10 1 1002 0 100 1024 1000 /usr/bin/sbx daemon start
vmk "$VP/a" 20 10 1002 1000 5000 2097152 2000000 /usr/libexec/docker-docklet -id aaa -socket unix:///s/v-7/shim.sock
vmk "$VP/a" 21 20 1002 100 5001 1048576 1000000 /usr/libexec/helper
vmk "$VP/a" 30 1 0 0 9 9999999 9 /usr/libexec/docker-docklet -id root
vmk "$VP/b" 10 1 1002 0 100 1024 1000 /usr/bin/sbx daemon start
vmk "$VP/b" 20 10 1002 1150 5000 2097152 2000000 /usr/libexec/docker-docklet -id aaa -socket unix:///s/v-7/shim.sock
vmk "$VP/b" 21 20 1002 150 5001 1048576 1000000 /usr/libexec/helper
vs=$(AGENTPOOL_PROC="$VP/a" AGENTPOOL_PROC2="$VP/b" AGENTPOOL_VM_UID=1002 AGENTPOOL_CGROOT="$T/nocg" AGENTPOOL_CLK_TCK=100 "$ROOT/bin/agentpool-vmstat")
check "vmstat: one VM (other uid ignored)" is "$(jq '.vms | length' <<<"$vs")" 1
check "vmstat: RSS summed over the subtree" is "$(jq '.vms[0].rss_mib' <<<"$vs")" 3072
check "vmstat: CPU % from two samples" is "$(jq '.vms[0].cpu_pct == 200' <<<"$vs")" true
check "vmstat: vnum and start time" is "$(jq -r '.vms[0] | "\(.vnum) \(.started_at)"' <<<"$vs")" "v-7 1700000050"
mkdir -p "$T/loc"
if command -v localedef >/dev/null && localedef -i de_DE -f UTF-8 "$T/loc/de_DE.UTF-8" 2>/dev/null; then
  vs=$(LOCPATH="$T/loc" LC_ALL=de_DE.UTF-8 LANG=de_DE.UTF-8 "$ROOT/bin/agentpool-vmstat")
  check "vmstat: valid JSON under a comma-decimal locale" jq -e '.interval_s > 0' <<<"$vs"
else
  echo "  skip vmstat locale test (no localedef / de_DE definition)"
fi
check "vmstat: fails soft on an empty /proc" is "$(AGENTPOOL_PROC="$T/empty" AGENTPOOL_PROC2="$T/empty" "$ROOT/bin/agentpool-vmstat" | jq -c '[.vms, .totals.vm_count]')" '[[],0]'
# collector
DD="$T/dash"; mkdir -p "$DD"
AGENTPOOL_DASH_DIR="$DD" "$ROOT/bin/agentpool-dash-collect" --once
check "collector writes snapshot.json" is "$(jq .schema "$DD/snapshot.json")" 1
check "snapshot file mode 0640" is "$(stat -c %a "$DD/snapshot.json")" 640
printf '#!/bin/sh\necho "state dir unreadable" >&2; exit 2\n' > "$T/badctl"; chmod +x "$T/badctl"
AGENTPOOL_DASH_DIR="$DD" AGENTPOOL_AGENTCTL="$T/badctl" "$ROOT/bin/agentpool-dash-collect" --once 2>/dev/null
check "on failure: last snapshot kept, marked stale" is "$(jq -r '"\(.stale) \(.schema)"' "$DD/snapshot.json")" "true 1"
check "on failure: reason recorded" grep -q "state dir unreadable" <<<"$(jq -r .last_error "$DD/snapshot.json")"
DF="$T/dashfull"; mkdir -p "$DF/snapshot.json.tmp"   # a directory where the temp file should go: writes fail
err=$(AGENTPOOL_DASH_DIR="$DF" "$ROOT/bin/agentpool-dash-collect" --once 2>&1 >/dev/null)
check "write failure is reported once, clearly" bash -c "[[ \$(grep -c . <<<'$err') -le 1 ]] && grep -q 'could not write the snapshot' <<<'$err'"
"$AC" stop "$idS1" >/dev/null; "$AC" stop "$idQ" >/dev/null; "$AC" list >/dev/null
# The sbx kit builder VM: known infrastructure, named in the snapshot, not "(not matched to a job)".
# The docklet -id is a container id, not the sandbox id sbx ls shows (as on the real server), so the
# builder is named by elimination: the one unmatched VM while sbx-kit-builder is the one running
# sandbox no running job owns. Anything ambiguous gets no note.
mkdir -p "$FAKE_SBX_DIR/sbx-kit-builder/home/agent"
echo running > "$FAKE_SBX_DIR/sbx-kit-builder/state"; echo "1 2" > "$FAKE_SBX_DIR/sbx-kit-builder/size"
echo shell > "$FAKE_SBX_DIR/sbx-kit-builder/agent"; echo "ea6f37cd-370d-47b0-ac45-9c6c554cdbcd" > "$FAKE_SBX_DIR/sbx-kit-builder/id"
kbsnap() {   # kbsnap NAME VM...: a snapshot whose /proc holds the given docklet ids
  local d="$T/vprock-$1" r i; shift
  for r in a b; do mkdir -p "$d/$r"; echo "btime 1700000000" > "$d/$r/stat"
    vmk "$d/$r" 10 1 "$(id -u)" 0 100 1024 1000 /usr/bin/sbx daemon start
    i=20; for v in "$@"; do vmk "$d/$r" "$i" 10 "$(id -u)" "$([[ $r == a ]] && echo 1000 || echo 1150)" 5000 2097152 2000000 /usr/libexec/docker-docklet -id "$v" -socket "unix:///s/v-$i/shim.sock"; i=$((i+10)); done
  done
  AGENTPOOL_PROC="$d/a" AGENTPOOL_PROC2="$d/b" AGENTPOOL_CGROOT="$T/nocg" AGENTPOOL_CLK_TCK=100 "$AC" snapshot --json
}
KBN='sbx kit builder (builds local kits, e.g. the agy kit; its cache)'
check "snapshot: the one unmatched VM is named the sbx kit builder (docklet id = a container hash, as on the server)" is \
  "$(kbsnap one 4fba9d5798716d7f8953a323c0418299500ef4f3d4496852dc7aff6c338112b9 | jq -c '[.vms.list[] | {job, attribution, note}]')" \
  "[{\"job\":null,\"attribution\":\"none\",\"note\":\"$KBN\"}]"
check "snapshot: two unmatched VMs: ambiguous, neither gets the kit builder note" is \
  "$(kbsnap two aaaa bbbb | jq -c '[.vms.list[] | select(.note != null)] | length')" 0
echo stopped > "$FAKE_SBX_DIR/sbx-kit-builder/state"
check "snapshot: kit builder stopped: an unmatched VM gets no note" is \
  "$(kbsnap stopped cccc | jq -c '[.vms.list[] | select(.note != null)] | length')" 0
rm -rf "$FAKE_SBX_DIR/sbx-kit-builder"
cp "$T/config.before-dash" "$AGENT_POOL_CONFIG"; fake_host 64 0.10

echo "30. runners as their own systemd user units (fake systemd-run)"
export FAKE_SYSTEMD_UNITS="$T/units"; : > "$FAKE_SYSTEMD_UNITS"
mkdir -p "$T/xdg"; python3 -c "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])" "$T/xdg/bus"
sd() { env PATH="$ROOT/tests/fake-systemd:$PATH" XDG_RUNTIME_DIR="$T/xdg" AGENT_POOL_RUNNER_SPAWN=auto "$@"; }
idU=$(echo "SLEEP=3 in a unit" | sd ap start --profile small 2>/dev/null)
wait_status "$idU" running
check "runner started as a transient unit" grep -q "^agent-pool-run-$idU-[0-9a-f]\{8\} " "$FAKE_SYSTEMD_UNITS"
check "unit name recorded on the job" matches "$(mf "$idU" .runner_unit)" "^agent-pool-run-$idU-"
check "runner claimed the job with its pid" bash -c "pgrep -f 'agentctl _run $idU' | grep -qx '$(mf "$idU" .runner_pid)'"
fin "$idU"
check "job ran to done in the unit" is "$(st "$idU")" done
check "runner output went to runner.log" grep -q "running claude" "$J/$idU/runner.log"
idK=$(echo "SLEEP=30 stop me" | sd ap start --profile small 2>/dev/null); wait_status "$idK" running
sd ap stop "$idK" >/dev/null
check "stop kills the runner's unit" grep -q "kill agent-pool-run-$idK-" "$FAKE_SYSTEMD_UNITS.log"
check "stopped" is "$(st "$idK")" stopped
idX=$(echo "fallback" | FAKE_SYSTEMD_FAIL=1 sd ap start --profile small 2>/dev/null); fin "$idX"
check "systemd-run failure: falls back to a detached runner" bash -c "[[ '$(st "$idX")' == done && '$(mf "$idX" .runner_unit)' == null ]] && grep -q 'systemd-run failed' '$J/$idX/runner.log'"
# a runner with an outdated token never runs the job
idO=$(echo "SLEEP=3 owned" | ap start --profile small 2>/dev/null); wait_status "$idO" running
"$AC" _run "$idO" deadbeef >/dev/null 2>&1 || true
check "outdated token: second runner exits" is "$(pgrep -fc "agentctl _run $idO" || true)" 1
fin "$idO"
unset FAKE_SYSTEMD_UNITS

echo "31. a followup sent while the previous run is still stopping its VM"
idR=$(echo "quick" | FAKE_SBX_STOP_DELAY=4 ap start --profile small 2>/dev/null)
for i in $(seq 1 60); do [[ "$(st "$idR")" == done ]] && break; sleep 0.2; done
err=$(echo "and one more thing" | ap followup "$idR" 2>&1 >/dev/null)
check "queued behind the exiting runner" grep -q "starts as soon as the previous run has finished stopping" <<<"$err"
for i in $(seq 1 80); do [[ "$(mf "$idR" '.followup_queue[-1].status')" == done ]] && break; sleep 0.5; done
check "followup ran" is "$(mf "$idR" '.followup_queue[-1].status'):$(mf "$idR" .runs)" "done:2"
check "job ends done, not 'runner aborted'" is "$(st "$idR"):$(mf "$idR" '.error // "none"')" "done:none"
check "followup got its message" grep -q "and one more thing" "$FAKE_SBX_DIR/ap-$idR/home/agent/prompts.log"

echo "32. scheduler: order by unit, backfill that never delays the head, host-blocked head"
# Made-up job states in their own state dir, read through `agentctl _plan` (no reaping, no runners).
SD="$T/sched"; mkdir -p "$SD/jobs"
cat > "$T/config.sched" <<EOF
POOL_CPUS=10
POOL_MEM_GB=24
PROFILE_small="1 2"
PROFILE_large="4 10"
PROFILE_huge="8 20"
STATE_DIR=$SD
HOST_MEMINFO=$T/meminfo
HOST_LOADAVG=$T/loadavg
HOST_NCPU=20
HOST_MIN_FREE_MEM_GB=8
HOST_MAX_LOAD_PCT=85
STARVATION_SECS=600
JOB_TIMEOUT_SECS=10800
EOF
NOW=$(date +%s)
# sj ID STATUS CPUS MEM LIMIT QUEUED_AGO [CHAIN] [STARTED_AGO]: one job's meta.json
sj() {
  local id=$1 st=$2 c=$3 m=$4 lim=$5 qago=$6 chain=${7:-} sago=${8:-}
  mkdir -p "$SD/jobs/$id"
  jq -n --arg id "$id" --arg st "$st" --argjson c "$c" --argjson m "$m" --argjson l "$lim" --argjson q "$((NOW - qago))" \
        --arg ch "$chain" --arg s "$sago" --argjson now "$NOW" '
    {id: $id, status: $st, cpus: $c, mem_gb: $m, timeout_secs: $l, queued_at: $q, created_at: $q, owner: "t",
     chain: (if $ch == "" then null else $ch end), runs: 0, run_log: []}
    | if $s != "" then ($now - ($s | tonumber)) as $t | .started_at = $t | .runs = 1
        | .run_log = [{run: 1, started_at: $t, deadline: ($t + $l)}] else . end' > "$SD/jobs/$id/meta.json"
}
plan() { AGENT_POOL_CONFIG="$T/config.sched" "$AC" _plan; }
pq() { jq -r --arg id "$1" ".queue[] | select(.id == \$id) | $2" <<<"$P"; }
fake_host 40 1.00

# 2026-11-29: two large builds run; two large builds of other chains queue; a 1 h review of a chain
# that has started gets ready. It starts at once in the free 2 cpu / 4 GB; the builds keep their order.
sj j-20000101-000001-000a running 4 10 18000 7200 c-20000101-000000-0001 7200
sj j-20000101-000001-000b running 4 10 21600 7200 c-20000101-000000-0002 7200
sj j-20000101-000001-000c queued 4 10 18000 7100 c-20000101-000000-0003
sj j-20000101-000001-000d queued 4 10 18000 7000 c-20000101-000000-0004
sj j-20000101-000001-000e queued 1 2 3600 60 c-20000101-000000-0001
P=$(plan)
check "review of a started chain starts at once" is "$(pq j-20000101-000001-000e .starts_now)" true
check "it goes first in the queue" is "$(pq j-20000101-000001-000e .position)" 1
check "first waiting build is the head, waits for the pool" is "$(jq -r .head <<<"$P"):$(pq j-20000101-000001-000c .waiting_for)" "j-20000101-000001-000c:pool budget"
check "head's estimate = when the first build reaches its limit" is "$(pq j-20000101-000001-000c .eta)" "$((NOW - 7200 + 18000))"
check "second build: after the other one's limit" is "$(pq j-20000101-000001-000d .eta)" "$((NOW - 7200 + 21600))"
# A standalone small job with a long limit fits beside the head at its shadow time: may start.
sj j-20000101-000001-000f queued 1 2 18000 30
P=$(plan)
check "backfill: long small job that fits beside the head starts" is "$(pq j-20000101-000001-000f .starts_now)" true
rm -rf "$SD/jobs"/*

# Head (huge) needs everything that frees at +1 h. A short job (ends before that) may pass; a long
# one that fits now would delay the head and must wait.
sj j-20000101-000002-000a running 4 10 7200 3600 "" 3600
sj j-20000101-000002-000b running 2 4 18000 600 "" 600
sj j-20000101-000002-000c queued 8 20 10800 1200
sj j-20000101-000002-000d queued 1 2 1800 300
sj j-20000101-000002-000e queued 1 2 18000 200
P=$(plan)
check "huge head waits for the pool" is "$(jq -r .head <<<"$P")" j-20000101-000002-000c
check "short job ending before the head's start backfills" is "$(pq j-20000101-000002-000d .starts_now)" true
check "long job that would delay the head waits" is "$(pq j-20000101-000002-000e .starts_now)" false
check "its reason names the head" grep -q "behind j-20000101-000002-000c.*would delay it" <<<"$(pq j-20000101-000002-000e .waiting_for)"
check "the head is not pushed back by the backfilled job" is "$(pq j-20000101-000002-000c .eta)" "$((NOW - 3600 + 7200))"
rm -rf "$SD/jobs"/*

# The oldest unit goes first: a chain that started before a standalone job was queued is ahead of
# it; a chain that started after it is behind it.
sj j-20000101-000003-000a running 4 10 18000 600 c-20000101-000000-0005 7200
sj j-20000101-000003-000b queued 8 20 10800 3000
sj j-20000101-000003-000c queued 4 10 3600 10 c-20000101-000000-0005
P=$(plan)
check "step of a chain started earlier goes ahead of an older standalone job" is "$(pq j-20000101-000003-000c .position)" 1
jq --argjson t "$((NOW - 1000))" '.run_log[0].started_at = $t' "$SD/jobs/j-20000101-000003-000a/meta.json" > "$T/m" && mv "$T/m" "$SD/jobs/j-20000101-000003-000a/meta.json"
P=$(plan)
check "step of a chain started later stays behind it" is "$(pq j-20000101-000003-000b .position)" 1
rm -rf "$SD/jobs"/*

# Head waits for the server's RAM (20 GB free, keeps 8, needs 10 + what the small one takes).
fake_host 20 1.00
sj j-20000101-000004-000a queued 4 10 10800 120
sj j-20000101-000004-000b queued 1 2 3600 60
P=$(plan)
check "fits: large job alone starts" is "$(pq j-20000101-000004-000a .starts_now)" true
fake_host 17 1.00
P=$(plan)
check "host-blocked head waits for host memory" matches "$(pq j-20000101-000004-000a .waiting_for)" '^host memory'
check "young host-blocked head: a small job may pass" is "$(pq j-20000101-000004-000b .starts_now)" true
check "host-blocked head has no estimate" is "$(pq j-20000101-000004-000a .eta)" null
jq --argjson t "$((NOW - 1200))" '.queued_at = $t' "$SD/jobs/j-20000101-000004-000a/meta.json" > "$T/m" && mv "$T/m" "$SD/jobs/j-20000101-000004-000a/meta.json"
P=$(plan)
check "after STARVATION_SECS: the small job leaves room for it" is "$(pq j-20000101-000004-000b .starts_now)" false
check "and says why" grep -q "waits for the server's RAM or CPU load" <<<"$(pq j-20000101-000004-000b .waiting_for)"
rm -rf "$SD/jobs"/*
fake_host 64 0.10
nope "_plan is not reachable over ssh" bash -c "SSH_ORIGINAL_COMMAND='agentctl _plan' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"

echo "33. followup --fresh: same sandbox, new conversation, previous result.md as context"
cd "$T/proj"
idFr=$(echo "first build" | ap start --profile small 2>/dev/null); ap wait "$idFr" --timeout 60 >/dev/null
sidFr=$(mf "$idFr" .session_id)
echo "fix it fresh" | ap followup "$idFr" --fresh >/dev/null 2>&1; ap wait "$idFr" --timeout 60 >/dev/null
check "fresh followup ran to done" is "$(st "$idFr")" done
check "it did not resume the old conversation" grep -q "resume=none" "$J/$idFr/result.md"
check "its prompt carries the previous run's result.md" bash -c "grep -q \"previous run's result.md\" '$FAKE_SBX_DIR/ap-$idFr/home/agent/prompts.log' && grep -q 'prompt=first build' '$FAKE_SBX_DIR/ap-$idFr/home/agent/prompts.log'"
check "same sandbox: created once" is "$(grep -c "create --name ap-$idFr " "$FAKE_SBX_DIR/calls.log")" 1
check "run log marks the run fresh" is "$(mf "$idFr" '.run_log[1].fresh')" true
check "result shows the fresh session" grep -q "run 2 followup (fresh session)" <<<"$(ap result "$idFr")"
sidFr2=$(mf "$idFr" .session_id)
check "a new session id was recorded" bash -c "[[ -n '$sidFr2' && '$sidFr2' != '$sidFr' ]]"
echo "and once more" | ap followup "$idFr" >/dev/null 2>&1; ap wait "$idFr" --timeout 60 >/dev/null
check "next plain followup resumes the fresh session" grep -q "resume=$sidFr2" "$J/$idFr/result.md"
printf 'steps:\n  build:\n    fresh: true\n    brief: x\n' > "$T/fresh-bad.yaml"
err=$(ap chain start "$T/fresh-bad.yaml" 2>&1 >/dev/null) || true
check "chain: fresh on a job step is refused" grep -q "fresh is only for followup steps" <<<"$err"

echo "34. ap retries dropped ssh connections; retries never do the work twice"
cd "$T/proj"
njobs() { ls "$J" | wc -l; }
n0=$(njobs)
out=$(echo "SLEEP=1 reset before" | FAKE_SSH_RESET_BEFORE="$T/reset1" ap start --profile small 2>"$T/retry.err")
check "reset before the command: start succeeds" matches "$out" '^j-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
check "it says it retried" grep -q "retrying (2/3)" "$T/retry.err"
check "one job created" is "$(njobs)" "$((n0 + 1))"
n0=$(njobs)
out=$(echo "SLEEP=1 reset after" | FAKE_SSH_RESET_AFTER="$T/reset2" ap start --profile small 2>"$T/retry.err")
check "reset after the server did it: still one job" is "$(njobs)" "$((n0 + 1))"
check "the retry prints that job's id" test -d "$J/$out"
check "and says it wasn't repeated" grep -q "already done" "$T/retry.err"
ap wait "$out" --timeout 60 >/dev/null
nf=$(mf "$out" .followups)
echo "more work" | FAKE_SSH_RESET_AFTER="$T/reset3" ap followup "$out" >/dev/null 2>&1
check "followup after a reset: queued once" is "$(mf "$out" .followups)" "$((nf + 1))"
ap wait "$out" --timeout 60 >/dev/null
nc=$(ls "$T/state/chains" | wc -l)
printf 'name: retry\nsteps:\n  only:\n    profile: small\n    brief: SLEEP=1 chain step\n' > "$T/retry-chain.yaml"
cid=$(FAKE_SSH_RESET_AFTER="$T/reset4" ap chain start "$T/retry-chain.yaml" 2>/dev/null)
check "chain start after a reset: one chain" is "$(ls "$T/state/chains" | wc -l)" "$((nc + 1))"
check "the retry prints its id" test -f "$T/state/chains/$cid.json"
export FAKE_SSH_LOG="$T/ssh-retry.log"; : > "$FAKE_SSH_LOG"
FAKE_SSH_AUTH_FAIL=1 ap capacity >/dev/null 2>&1 || true
check "login failures are not retried" is "$(wc -l < "$FAKE_SSH_LOG")" 1
unset FAKE_SSH_LOG
"$AC" stop "$(jq -r '.steps[0].job' "$T/state/chains/$cid.json")" >/dev/null 2>&1 || true

echo "35. chain tools: check, brief_files, wait, report, results, fetch; result --run/--all"
cd "$T/proj"
mkdir -p briefs
echo "Shared context: COMMON-CTX" > briefs/common.md
cat > t35.yaml <<'EOF'
name: t35
steps:
  build:
    profile: small
    brief_files: [briefs/common.md]
    brief: SLEEP=3 Build it.
  review:
    after: build
    base_job: build
    profile: small
    brief: Review it. REVIEW_FINDINGS:1 (high 1, medium 0, low 0)
  fix:
    followup_of: build
    after: review
    if: findings(review) > 0
    fresh: true
    message: |
      Fix this: {{result:review}}
  rereview:
    after: fix
    base_job: build
    if: findings_high(review) > 0
    profile: small
    brief: Re-review. REVIEW_FINDINGS:none
EOF
git add briefs t35.yaml && git commit -qm "t35 chain"
nc=$(ap chain list | grep -c '^c-' || true)
out=$(ap chain check t35.yaml 2>&1)
check "check: file OK, 4 steps" grep -q "flow file OK: 4 steps (nothing was started)" <<<"$out"
check "check: shows the fresh followup" grep -q "^fix | followup of build (fresh session) | same sandbox | .* | after build, review if findings(review) > 0" <<<"$out"
check "check: started nothing" is "$(ap chain list | grep -c '^c-' || true)" "$nc"
printf 'steps:\n  a:\n    profile: tiny\n    brief: see {{result:nope}}\n  b:\n    after: a\n    if: findings(a) > 0\n    brief: y\n' > bad35.yaml
out=$(ap chain check bad35.yaml 2>&1) || true
check "check: unknown profile" grep -q "step a: unknown profile 'tiny'" <<<"$out"
check "check: placeholder naming no step" grep -q "{{result:nope}} names no step" <<<"$out"
printf 'steps:\n  a:\n    brief: build\n  b:\n    after: a\n    if: findings(a) > 0\n    brief: y\n' > warn35.yaml
out=$(ap chain check warn35.yaml 2>&1)
check "check: warns when a condition reads findings a brief doesn't ask for" grep -q "warning: step b: its condition reads the findings of a" <<<"$out"

cid=$(ap chain start t35.yaml 2>"$T/t35.err")
check "start table: a waiting job step shows its condition" grep -qE "^rereview \| j-.* \| waiting: after .* if findings_high\(j-" "$T/t35.err"
rc=0; ap chain wait "$cid" --timeout 1 >/dev/null 2>&1 || rc=$?
check "chain wait: 124 while it runs" is "$rc" 124
rc=0; wout=$(ap chain wait "$cid" --timeout 120 2>&1) || rc=$?
check "chain wait: 0 when all done or skipped" is "$rc" 0
check "chain wait: prints state changes" grep -qE "^[0-9]{2}:[0-9]{2} build: .*done" <<<"$wout"
check "chain wait: last line" grep -q "flow $cid done" <<<"$wout"
s=$(ap chain status "$cid" 2>/dev/null)
check "chain status goes to stdout" grep -q "^STEP" <<<"$s"
bj=$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step=="build") | .job')
check "brief_files come first in the brief" grep -q "COMMON-CTX" "$FAKE_SBX_DIR/ap-$bj/home/agent/prompts.log"
check "fresh: true in the chain: fix ran in a fresh session" is "$(mf "$bj" '.run_log[1].fresh')" true
rep=$(ap chain report "$cid")
check "report: table with ready/start/wait" grep -q "READY.*START.*END.*WAIT(m).*RUN(m)" <<<"$rep"
check "report: totals line" grep -q "^total: .* | waited .* min, ran .* min" <<<"$rep"
check "report: the re-review ran (the review had a high finding)" grep -qE "^rereview +done" <<<"$rep"
check "report --json: every step, ready time of the review = end of the build" \
  bash -c "ap chain report '$cid' --json | jq -e '(.steps | length) == 4 and (.steps[1].ready == .steps[0].end) and .total.output > 0' >/dev/null"
res=$(ap chain results "$cid")
check "results: every step with a header" is "$(grep -c '^===== ' <<<"$res")" 4
check "results: the review's findings" grep -q "FINDINGS: 1 (high 1" <<<"$res"
fo=$(ap chain fetch "$cid")
check "chain fetch: the pushed branches" grep -q "fetched origin/agent/$bj" <<<"$fo"
check "chain fetch: ref is there" git rev-parse -q --verify "refs/remotes/origin/agent/$bj" >/dev/null
ra=$(ap result "$bj" --all)
check "result --all: every run with a header" bash -c "grep -q '^===== run 1 (start, done) =====' <<<\"\$1\" && grep -q '^===== run 2 (followup, done) =====' <<<\"\$1\"" _ "$ra"
check "result --run 1: the build's own result" grep -q "prompt=Shared context" <<<"$(ap result "$bj" --run 1)"
check "result: says which run it shows" grep -q "(result of run 2; earlier runs: --run N or --all)" <<<"$(ap result "$bj")"
ap chain delete "$cid" >/dev/null

echo "36. providers (Anthropic-compatible endpoints), subagents and ultracode only when asked"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-prov"
cat >> "$AGENT_POOL_CONFIG" <<'EOF'
PROVIDER_testp_URL=https://api.testp.example/anthropic
PROVIDER_testp_MODELS="tp-big tp-small[1m]"
PROVIDER_testp_DEFAULT=tp-big
PROVIDER_testp_SMALL="tp-small[1m]"
PROVIDER_testp_ENV="PROVIDER_TEST_EXTRA=yes"
PROVIDER_testp_PRICES="tp-big=1,2,1,0.1"
EOF
idD=$(echo "plain job" | ap start --profile small 2>/dev/null); ap wait "$idD" --timeout 60 >/dev/null
check "default: the worker can't start subagents" grep -q "^disallowed=Agent" "$FAKE_SBX_DIR/ap-$idD/home/agent/claude-args.log"
check "default: Claude login, no provider" grep -q "env base=none auth=none" "$FAKE_SBX_DIR/ap-$idD/home/agent/claude-args.log"
check "default: VM gets the Claude login token file" grep -q "create --name ap-$idD .*--env-file" "$FAKE_SBX_DIR/calls.log"
idS=$(echo "may delegate" | ap start --profile small --subagents 2>/dev/null); ap wait "$idS" --timeout 60 >/dev/null
nope "--subagents: Agent tool kept" grep -q "^disallowed=" "$FAKE_SBX_DIR/ap-$idS/home/agent/claude-args.log"
idU=$(echo "big task" | ap start --profile small --ultracode 2>"$T/uc.err"); ap wait "$idU" --timeout 60 >/dev/null
check "--ultracode: started with the ultracode setting" grep -q '^settings={"ultracode": true}' "$FAKE_SBX_DIR/ap-$idU/home/agent/claude-args.log"
check "--ultracode: start line says so" grep -q "+ultracode" "$T/uc.err"

check "ap providers lists it" grep -q "^testp: https://api.testp.example/anthropic | default tp-big" <<<"$(ap providers)"
idP=$(echo "on another provider" | ap start --profile small --provider testp 2>"$T/prov.err"); ap wait "$idP" --timeout 60 >/dev/null
check "provider job ran" is "$(st "$idP")" done
check "start line names provider and model" grep -q "| testp:tp-big |" "$T/prov.err"
pl="$FAKE_SBX_DIR/ap-$idP/home/agent/claude-args.log"
check "worker uses the provider's endpoint" grep -q "env base=https://api.testp.example/anthropic" "$pl"
check "it only sees the key's placeholder" grep -q "auth=agentpool-provider-testp " "$pl"
check "background and subagent models point at the provider" grep -q "haiku=tp-small\[1m\] sub=tp-small\[1m\]" "$pl"
check "provider's extra env is passed" grep -q "extra=yes" "$pl"
check "default model chosen" grep -q "^model=tp-big" "$pl"
nope "provider VM gets no Claude login token" grep -q "create --name ap-$idP .*--env-file" "$FAKE_SBX_DIR/calls.log"
check "cost from the provider's price table" is "$(mf "$idP" .cost_usd)" 0.7013
check "result names the provider" grep -q "^model: testp: " <<<"$(ap result "$idP")"
echo "smaller model now" | ap followup "$idP" --model 'tp-small[1m]' >/dev/null 2>&1; ap wait "$idP" --timeout 60 >/dev/null
check "followup may switch to another of its models (brackets pass the ssh gate)" grep -q "^model=tp-small\[1m\]" "$pl"
nope "followup can't switch provider" bash -c "echo x | ap followup $idP --provider testp >/dev/null 2>&1"
nope "a model the provider doesn't offer is refused" bash -c "echo x | ap start --profile small --provider testp --model gpt-x >/dev/null 2>&1"
nope "an unknown provider is refused" bash -c "echo x | ap start --profile small --provider nope >/dev/null 2>&1"
echo "sk-secret" | "$AC" provider set-key testp >/dev/null
check "set-key: key stored in the sbx proxy for the provider's host" grep -q "^api.testp.example agentpool-provider-testp$" "$FAKE_SBX_DIR/secrets"
check "set-key: the host is allowed" grep -q "allow network api.testp.example" "$FAKE_SBX_DIR/policy"
nope "set-key over ssh is refused" bash -c "echo k | ap provider set-key testp >/dev/null 2>&1; SSH_ORIGINAL_COMMAND='agentctl provider set-key testp' '$ROOT/bin/agentctl-ssh' laptop </dev/null >/dev/null 2>&1"
printf 'steps:\n  review:\n    provider: testp\n    subagents: true\n    brief: look\n' > "$T/prov-chain.yaml"
check "chain check: provider and subagents on a step" grep -q "^review | new job | .* | testp:tp-big +subagents" <<<"$(ap chain check "$T/prov-chain.yaml" 2>&1)"
printf 'steps:\n  review:\n    provider: nope\n    brief: look\n' > "$T/prov-bad.yaml"
check "chain check: unknown provider" grep -q "unknown provider 'nope'" <<<"$(ap chain check "$T/prov-bad.yaml" 2>&1)"
cp "$T/config.before-prov" "$AGENT_POOL_CONFIG"

echo "37. a running followup step shows as running, not queued"
cd "$T/proj"
printf 'steps:
  build:
    profile: small
    brief: SLEEP=1 build
  fix:
    followup_of: build
    message: SLEEP=5 fixing
' > "$T/run37.yaml"
cid=$(ap chain start "$T/run37.yaml" 2>/dev/null)
fs=""; for i in $(seq 1 60); do
  fs=$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step == "fix") | .state')
  [[ "$fs" == running || "$fs" == done ]] && break; sleep 0.5
done
check "fix step reported as running while it runs" is "$fs" running
bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job')
check "its entry carries the run number while running" is "$(mf "$bj" '.followup_queue[0].run')" 2
ap chain wait "$cid" --timeout 60 >/dev/null
check "and done afterwards" is "$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step == "fix") | .state')" done
ap chain delete "$cid" >/dev/null

echo "38. memory per run; chain delete --remote-branch skips branches that were never pushed"
cd "$T/proj"
idM=$(echo "SLEEP=3 measure me" | ap start --profile small 2>/dev/null); ap wait "$idM" --timeout 60 >/dev/null
check "run records the guest's peak RAM" bash -c "[[ \$('$AC' status $idM | jq '.run_log[0].mem.peak_used_mib') -gt 0 ]]"
check "and its OOM kill count" is "$(mf "$idM" '.run_log[0].mem.oom_kills')" 0
check "result shows the peak" grep -qE "RAM peak [0-9.]+ of [0-9.]+ GiB" <<<"$(ap result "$idM")"
check "live figure cleared when the run ends" is "$(mf "$idM" .mem_now)" null
printf 'steps:
  build:
    profile: small
    brief: build
  review:
    after: build
    profile: small
    brief: FAIL before pushing
' > "$T/del38.yaml"
cid=$(ap chain start "$T/del38.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 60 >/dev/null || true
bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job'); rj=$(ap chain status "$cid" --json | jq -r '.steps[1].job')
check "precondition: review never pushed" is "$(mf "$rj" .branch_pushed)" false
check "chain report has a PEAK-RAM column" grep -q "PEAK-RAM" <<<"$(ap chain report "$cid")"
out=$(ap chain delete "$cid" --remote-branch 2>&1) && rc=0 || rc=$?
check "chain delete --remote-branch goes past the unpushed job" is "$rc:$out" "0:deleted flow $cid"
nope "the build's branch is gone from the remote" git ls-remote --exit-code origin "agent/$bj"
check "both jobs deleted" test ! -d "$J/$bj" -a ! -d "$J/$rj"

echo "39. commit guard: generated data can't be pushed by accident"
cd "$T/proj"
idG=$(echo "BIGFILE=6 generate scenes" | ap start --profile small 2>/dev/null); ap wait "$idG" --timeout 60 >/dev/null || true
check "a 6 MB file is refused at commit" grep -q "agent-pool: refused: this commit has files over 5 MB" "$J/$idG/log.jsonl" "$J/$idG/runner.log" 2>/dev/null ||   check "a 6 MB file is refused at commit (job failed)" is "$(st "$idG")" failed
nope "nothing was pushed" git ls-remote --exit-code origin "agent/$idG"
idA=$(echo "BIGFILE=6 data is the point" | ap start --profile small --allow-large-files 2>/dev/null); ap wait "$idA" --timeout 60 >/dev/null
check "--allow-large-files: committed and pushed" bash -c "[[ '$(st "$idA")' == done ]] && git ls-remote --exit-code origin 'agent/$idA' >/dev/null"
idV=$(echo "BIGFILE=6 NOVERIFY sneak past the commit hook" | ap start --profile small 2>/dev/null); ap wait "$idV" --timeout 60 >/dev/null || true
nope "--no-verify commit is still refused at push" git ls-remote --exit-code origin "agent/$idV"
idK=$(echo "small change" | ap start --profile small 2>/dev/null); ap wait "$idK" --timeout 60 >/dev/null
check "normal commits pass the guard" is "$(st "$idK")" done
check "the VM has the guard as its hooks" test -x "$FAKE_SBX_DIR/ap-$idK/home/agent/.agent-pool-hooks/pre-push"

echo "40. steps after a skipped step decide by their own condition; average CPU per run"
cd "$T/proj"
cat > "$T/skip40.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: build
  review:
    after: build
    profile: small
    brief: Review. REVIEW_FINDINGS:none
  rereview:
    after: review
    if: findings_high(review) > 0
    profile: small
    brief: Re-review. REVIEW_FINDINGS:none
  fix2:
    followup_of: build
    fresh: true
    after: rereview
    if: findings_high(rereview) > 0
    message: fix again
  rereview2:
    after: fix2
    if: findings_high(rereview) > 0
    profile: small
    brief: Re-review again. REVIEW_FINDINGS:none
  notes:
    after: rereview
    profile: small
    brief: write notes
EOF2
cid=$(ap chain start "$T/skip40.yaml" 2>/dev/null)
rc=0; ap chain wait "$cid" --timeout 120 >/dev/null 2>&1 || rc=$?
check "chain wait: a chain with skipped fix rounds is a success" is "$rc" 0
states=$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | join(" ")')
check "fix round after a skipped re-review: skipped, not cancelled" is "$states"   "build=done review=done rereview=skipped fix2=skipped rereview2=skipped notes=skipped"
check "reason: its own condition" grep -q "fix2: skipped: condition false: findings_high(j-" <<<"$(ap chain status "$cid")"
check "a step without a condition after a skipped one: skipped, saying why" grep -q "notes: skipped: j-.* was skipped" <<<"$(ap chain status "$cid")"
ap chain delete "$cid" >/dev/null
cp "$AGENT_POOL_CONFIG" "$T/config.before-cpu"; echo "MEM_SAMPLE_SECS=1" >> "$AGENT_POOL_CONFIG"
idC=$(echo "SLEEP=4 busy" | ap start --profile small 2>/dev/null); ap wait "$idC" --timeout 60 >/dev/null
check "run records its average CPU" matches "$(mf "$idC" '.run_log[0].mem.cpu_avg_pct')" '^[0-9]+$'
check "result shows it" grep -qE "CPU avg [0-9]+%" <<<"$(ap result "$idC")"
cp "$T/config.before-cpu" "$AGENT_POOL_CONFIG"

echo "41. compile cache (sccache): builds get the cache settings, stats per run; off by default"
cd "$T/proj"
idN=$(echo "no cache" | ap start --profile small 2>/dev/null); ap wait "$idN" --timeout 60 >/dev/null
check "off by default: no RUSTC_WRAPPER" grep -q "wrapper=none cache=none" "$FAKE_SBX_DIR/ap-$idN/home/agent/claude-args.log"
cp "$AGENT_POOL_CONFIG" "$T/config.before-sccache"
printf 'SCCACHE_REDIS_PASSWORD=pw-test\n' > "$T/sccache.env"
# a stand-in cache that accepts connections
python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 17999)); s.listen(50); time.sleep(600)' &
CACHE_PID=$!; sleep 1
printf 'WORKER_SCCACHE=on\nSCCACHE_ENV_FILE=%s\nSCCACHE_ADDR=127.0.0.1:17999\n' "$T/sccache.env" >> "$AGENT_POOL_CONFIG"
idY=$(echo "cargo build" | ap start --profile small 2>/dev/null); ap wait "$idY" --timeout 60 >/dev/null
check "on: cargo builds use sccache with the host's cache" grep -q "wrapper=sccache cache=redis://127.0.0.1:17999" "$FAKE_SBX_DIR/ap-$idY/home/agent/claude-args.log"
check "if the cache goes away, sccache compiles without it" grep -q "ignore_io=1" "$FAKE_SBX_DIR/ap-$idY/home/agent/claude-args.log"
check "the cache password reaches the builds" grep -q "cachepw=set" "$FAKE_SBX_DIR/ap-$idY/home/agent/claude-args.log"
check "incremental compilation off (it bypasses the cache)" grep -q "incremental=0" "$FAKE_SBX_DIR/ap-$idY/home/agent/claude-args.log"
check "bootstrap was told where to get sccache" grep -q "SCCACHE_URL=https://github.com/mozilla/sccache/releases/download/v0.20.1/" "$FAKE_SBX_DIR/calls.log"
check "hits and misses recorded per run" is "$(mf "$idY" '.run_log[0].sccache | "\(.hits)/\(.misses)"')" "7/2"
check "result shows them" grep -q "compile cache 7 hits / 2 misses" <<<"$(ap result "$idY")"
echo "SCCACHE_ADDR=127.0.0.1:1" >> "$AGENT_POOL_CONFIG"     # nothing listens there
idZ=$(echo "cargo build, cache down" | ap start --profile small 2>/dev/null); ap wait "$idZ" --timeout 60 >/dev/null
check "unreachable cache: builds run without sccache" grep -q "wrapper=none" "$FAKE_SBX_DIR/ap-$idZ/home/agent/claude-args.log"
check "and the run says so" grep -q "compile cache unreachable (built without it)" <<<"$(ap result "$idZ")"
kill "$CACHE_PID" 2>/dev/null
cp "$T/config.before-sccache" "$AGENT_POOL_CONFIG"

echo "42. script steps, chain resume (manual and automatic), chain set"
cd "$T/proj"
cat > "$T/s42.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: build it
  test:
    followup_of: build
    after: build
    run: echo "running tests"; echo "test_parse broke"; exit 3
  fix:
    followup_of: build
    after: test
    if: exit(test) != 0
    message: |
      Tests failed: {{result:test}}
  notes:
    after: test
    profile: small
    brief: never runs, test failed
  smoke:
    base_job: build
    profile: small
    run: ls README.md && exit 0
EOF2
cid=$(ap chain start "$T/s42.yaml" 2>"$T/s42.err")
check "start table: script steps say so" grep -q "^test | followup of .* | script |" "$T/s42.err"
rc=0; ap chain wait "$cid" --timeout 120 >/dev/null 2>&1 || rc=$?
st42=$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | join(" ")')
check "failing script: failed; fix runs on exit(); others cancelled; fresh script done" is "$st42" "build=done test=failed fix=done notes=cancelled smoke=done"
check "chain wait reports the failed gate" is "$rc" 1
bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job')
check "the fix got the script's output" grep -q "test_parse broke" "$FAKE_SBX_DIR/ap-$bj/home/agent/prompts.log"
check "script result has the exit code" grep -q "## Exit code: 3" <<<"$(ap chain results "$cid")"
check "script output in the logs" grep -q "^\[out\] test_parse broke" <<<"$(ap logs "$bj")"
check "a script run costs no model" is "$(mf "$bj" '[.run_log[] | select(.model_requested == "script")] | length')" 1
ap chain delete "$cid" >/dev/null

# chain start packs each step's directory with tar while the job start reads it: nothing may write into that
# directory meanwhile, or tar exits 1 ("file changed as we read it") and the start fails now and then.
# This tar waits until the reader is up, then notes any file that is not part of the step.
mkdir -p "$T/slowtar"; rtar=$(command -v tar)
cat > "$T/slowtar/tar" <<EOF2
#!/usr/bin/env bash
if [[ "\$1" == -C && "\$2" == */step-* && "\$3" == -cf ]]; then
  sleep 0.5; echo "packed \$(ls "\$2" | tr '\n' ' ')" >> "$T/slowtar.log"
fi
exec "$rtar" "\$@"
EOF2
chmod +x "$T/slowtar/tar"
printf 'steps:\n  build:\n    profile: small\n    brief: build it\n' > "$T/t42.yaml"
rc=0; cid=$(PATH="$T/slowtar:$PATH" ap chain start "$T/t42.yaml" 2>/dev/null) || rc=$?
check "chain start: writes nothing into a step's directory while it is packed" is "$rc:$(cat "$T/slowtar.log" 2>/dev/null)" "0:packed brief.md repo.bundle "
[[ -z "$cid" ]] || { ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null; }

cat > "$T/r42.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: FAILONCE build it
  review:
    after: build
    profile: small
    brief: review. REVIEW_FINDINGS:none
EOF2
cid=$(ap chain start "$T/r42.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true
check "precondition: build failed, review cancelled" is "$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "failed,cancelled"
out=$(ap chain resume "$cid")
check "resume names what it did" bash -c "grep -q '^build: resumed' <<<\"\$1\" && grep -q '^review: waiting again' <<<\"\$1\"" _ "$out"
rc=0; ap chain wait "$cid" --timeout 120 >/dev/null 2>&1 || rc=$?
check "after resume the chain succeeds" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done"
check "the build step continued as a followup in its sandbox" matches "$(ap chain status "$cid" --json | jq -r '.steps[0].ref')" '#f1$'
ap chain delete "$cid" >/dev/null

# A later step continues in the failed step's sandbox: the resumed step is a newer entry of the same
# job, and must run before the older entry that waits for it (they once waited for each other).
cat > "$T/q42.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: FAILONCE build it
  review:
    after: build
    profile: small
    brief: review. REVIEW_FINDINGS:none
  direct:
    followup_of: build
    after: build
    message: goes on
  fix:
    followup_of: build
    after: review
    message: fixes it
EOF2
cid=$(ap chain start "$T/q42.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true
check "precondition: build failed, its followups and the review cancelled" is "$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "failed,cancelled,cancelled,cancelled"
ap chain resume "$cid" >/dev/null
rc=0; ap chain wait "$cid" --timeout 90 >/dev/null 2>&1 || rc=$?
check "resume: the step runs before older followups in its sandbox that wait for it" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done,done,done"
ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null
# The same while the older followup already waits (here for another step that still runs).
cat > "$T/w42.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: FAILONCE build it
  slow:
    profile: small
    brief: SLEEP=12 slow
  fix:
    followup_of: build
    after: [build, slow]
    message: fixes it
EOF2
cid=$(ap chain start "$T/w42.yaml" 2>/dev/null); bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job')
for _i in $(seq 1 40); do [[ "$(mf "$bj" .current_entry)" == 1 ]] && break; sleep 0.25; done
check "precondition: build failed and its followup already waits" is "$(ap chain status "$cid" --json | jq -r '.steps[0].state'):$(mf "$bj" .status)" "failed:waiting"
ap chain resume "$cid" >/dev/null
rc=0; ap chain wait "$cid" --timeout 90 >/dev/null 2>&1 || rc=$?
check "resume: a followup that already waits lets the resumed step go first" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done,done"
ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null

echo "AUTO_RESUME=on" >> "$AGENT_POOL_CONFIG"
printf 'steps:\n  build:\n    profile: small\n    brief: SLEEP=8 build\n  review:\n    after: build\n    profile: small\n    model: sonnet\n    brief: review\n' > "$T/c42.yaml"
cid=$(ap chain start "$T/c42.yaml" 2>/dev/null)
rj=$(ap chain status "$cid" --json | jq -r '.steps[1].job')
check "chain set: change a waiting step's model" grep -q "haiku" <<<"$(ap chain set "$cid" review --model haiku)"
check "it is stored" is "$(mf "$rj" .model)" haiku
bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job'); wait_status "$bj" running
nope "chain set refuses a started step" bash -c "ap chain set $cid build --model haiku >/dev/null 2>&1"
# a server restart: the build's runner dies mid-run; the next look at the pool resumes it
pid=$(mf "$bj" .runner_pid); pkill -KILL -s "$pid" 2>/dev/null || kill -KILL "$pid"; sleep 1
ap list >/dev/null
check "auto-resume: interrupted step continues by itself" matches "$(ap chain status "$cid" --json | jq -r '.steps[0].ref')" '#f1$'
rc=0; ap chain wait "$cid" --timeout 120 >/dev/null 2>&1 || rc=$?
check "and the chain finishes" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done"
ap chain delete "$cid" >/dev/null

echo "43. loops (repeat) and chain notifications"
cd "$T/proj"
cat > "$T/l43.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: build it
  test:
    followup_of: build
    after: build
    run: n=$(grep -c "^run " work.txt); echo "runs $n"; [ "$n" -ge 2 ] || exit 3
  fix:
    followup_of: build
    after: test
    if: exit(test) != 0
    message: |
      Fix: {{result:test}}
repeat:
  steps: [test, fix]
  max: 2
  while: exit(test) != 0
EOF2
out=$(ap chain check "$T/l43.yaml" 2>&1)
check "repeat: rounds are unrolled" bash -c "grep -q '^test_2 | followup of build' <<<\"\$1\" && grep -q '^fix_3 | ' <<<\"\$1\"" _ "$out"
python3 -c 'import http.server as h
class H(h.BaseHTTPRequestHandler):
    def do_POST(self):
        n=int(self.headers.get("Content-Length",0)); open("'"$T"'/notify.txt","a").write(self.headers.get("Title","")+"\n"+self.rfile.read(n).decode()+"\n"); self.send_response(200); self.end_headers()
    def log_message(self,*a): pass
h.HTTPServer(("127.0.0.1",17998),H).serve_forever()' >/dev/null 2>&1 &
NPID=$!; sleep 1
cp "$AGENT_POOL_CONFIG" "$T/config.before-notify"; echo "NOTIFY_URL=http://127.0.0.1:17998/" >> "$AGENT_POOL_CONFIG"
cid=$(ap chain start "$T/l43.yaml" 2>/dev/null)
rc=0; ap chain wait "$cid" --timeout 180 >/dev/null 2>&1 || rc=$?
st43=$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | join(" ")')
check "loop: gate fails, fix, gate passes, later rounds skipped" is "$st43" "build=done test=failed fix=done test_2=done fix_2=skipped test_3=skipped fix_3=skipped"
check "chain wait: fixed in a later round = success" is "$rc" 0
"$AC" tick >/dev/null 2>&1
check "notification sent once the chain finished" grep -q "^flow $cid: done" "$T/notify.txt"
"$AC" tick >/dev/null 2>&1
check "only once" is "$(grep -c "^flow $cid:" "$T/notify.txt")" 1
kill "$NPID" 2>/dev/null; cp "$T/config.before-notify" "$AGENT_POOL_CONFIG"
ap chain delete "$cid" >/dev/null

echo "44. artifacts"
cd "$T/proj"
idA=$(ap start --profile small --run "mkdir -p dist/sub && echo built > dist/app.txt && echo deep > dist/sub/x.txt && echo no > dist/skip.log" \
      --artifacts "dist/*.txt dist/**/x.txt missing.bin" 2>"$T/art.err") || true
check "start with glob artifacts over ssh" matches "$idA" '^j-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
ap wait "$idA" --timeout 60 >/dev/null || true
check "patterns stored as a list" is "$(mf "$idA" '.artifacts | join(",")')" "dist/*.txt,dist/**/x.txt,missing.bin"
check "artifacts kept" grep -q "artifacts 2 files" <<<"$(ap result "$idA")"
ap artifacts "$idA" "$T/art" >/dev/null
check "artifacts fetched" grep -q built "$T/art/dist/app.txt"
check "globstar pattern fetched" grep -q deep "$T/art/dist/sub/x.txt"
nope "unmatched files not kept" test -e "$T/art/dist/skip.log"
echo "more" | ap followup "$idA" --run "echo v2 > dist/app.txt" >/dev/null 2>&1; ap wait "$idA" --timeout 60 >/dev/null || true
ap artifacts "$idA" "$T/art2" >/dev/null
check "latest run's artifacts by default" grep -q v2 "$T/art2/dist/app.txt"
ap artifacts "$idA" --run 1 "$T/art1" >/dev/null
check "--run 1 gives the first run's" grep -q built "$T/art1/dist/app.txt"
idN=$(ap start --profile small --run "true" --artifacts "nothing/*" 2>/dev/null); ap wait "$idN" --timeout 60 >/dev/null || true
check "no match: noted in result" grep -q "artifacts: no files matched" <<<"$(ap result "$idN")"
err=$("$AC" artifacts "$idN" 2>&1 >/dev/null) || true
check "no match: artifacts says none" grep -q "no artifacts for job" <<<"$err"
for badp in "../etc/passwd" "/etc/passwd" "-rf" "a/../../b" 'x;rm' '$(id)'; do
  err=$(ap start --profile small --run true --artifacts "$badp" 2>&1 >/dev/null) || true
  check "bad pattern refused: $badp" grep -q "bad pattern" <<<"$err"
done
cat > "$T/art-chain.yaml" <<'EOF'
name: arts
steps:
  build:
    profile: small
    run: mkdir -p out && echo chained > out/a.txt
    artifacts: [out/*.txt]
EOF
cid=$(ap chain start "$T/art-chain.yaml" 2>"$T/art-chain.err") || true
ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true
ap chain artifacts "$cid" build "$T/art3" >/dev/null || true
check "chain artifacts fetched" grep -q chained "$T/art3/out/a.txt"
cat > "$T/art-bad.yaml" <<'EOF'
steps:
  a:
    profile: small
    run: "true"
  b:
    followup_of: a
    run: "true"
    artifacts: [x]
EOF
err=$(ap chain start "$T/art-bad.yaml" 2>&1 >/dev/null) || true
check "chain: artifacts on a followup step refused" grep -q "a followup keeps its job" <<<"$err"
cat > "$T/art-skip.yaml" <<'EOF'
name: arts-skip
steps:
  build:
    profile: small
    run: mkdir -p out && echo first > out/a.txt
    artifacts: [out/*.txt]
  fix:
    followup_of: build
    if: exit(build) != 0
    run: echo second > out/a.txt
EOF
cid2=$(ap chain start "$T/art-skip.yaml" 2>/dev/null) || true
ap chain wait "$cid2" --timeout 60 >/dev/null 2>&1 || true
err=$(ap chain artifacts "$cid2" fix "$T/art4" 2>&1 >/dev/null) || true
check "chain artifacts: a step that never ran gives no other step's files" grep -q "has not run" <<<"$err"
nope "nothing unpacked for it" test -e "$T/art4/out/a.txt"
ap chain delete "$cid2" >/dev/null 2>&1 || true
idL=$(ap start --profile small --run "mkdir -p dist && echo outside > $T/outside.txt && ln -s $T/outside.txt dist/link.txt && ln -s /nonexistent dist/broken.txt" \
      --artifacts "dist" 2>/dev/null); ap wait "$idL" --timeout 60 >/dev/null || true
(cd "$T/proj" && ap artifacts "$idL" >/dev/null)
check "symlinks are stored as plain files" bash -c "[[ -f '$T/proj/artifacts/$idL/dist/link.txt' && ! -L '$T/proj/artifacts/$idL/dist/link.txt' ]]"
check "their content comes along" grep -q outside "$T/proj/artifacts/$idL/dist/link.txt"
nope "broken links are skipped" test -e "$T/proj/artifacts/$idL/dist/broken.txt"
check "default ./artifacts/ is git-excluded" grep -qxF '/artifacts/' "$T/proj/.git/info/exclude"
nope "so git doesn't see it as untracked" grep -q '^artifacts' <<<"$(cd "$T/proj" && git ls-files --others --exclude-standard)"
printf 'not a tar' > "$J/$idL/artifacts.9.tar"
err=$(cd "$T/proj" && ap artifacts "$idL" --run 9 "$T/art5" 2>&1 >/dev/null) || true
check "a broken download is not unpacked" grep -q "not a complete tar" <<<"$err"
ap chain delete "$cid" >/dev/null 2>&1 || true

echo "45. persistent job stats history, pruning, ap history, and snapshot integration"
HIST="$T/state/history.jsonl"
rm -f "$HIST"
# Finished standalone job with secret text in brief + result body + FINDINGS line
idH1=$(echo "SECRET_BRIEF_TOKEN_XYZ build" | ap start --profile small 2>/dev/null)
ap wait "$idH1" --timeout 60 >/dev/null
printf 'SECRET_RESULT_BODY\nFINDINGS: 1 (high 0, medium 1, low 0)\n' > "$J/$idH1/result.md"
idH2=$(echo "second archived job" | ap start --profile small --run "echo SECRET_SCRIPT_CMD >/dev/null" 2>/dev/null)
ap wait "$idH2" --timeout 60 >/dev/null

# Also start a chain so we verify chain_name & step archiving on chain delete
cat > "$T/hist-chain.yaml" <<'EOF'
name: hist-pipe
steps:
  build:
    profile: small
    brief: "build step"
  review:
    profile: small
    after: build
    brief: "FINDINGS=none"
EOF
cidH=$(ap chain start "$T/hist-chain.yaml" 2>/dev/null)
ap chain wait "$cidH" --timeout 60 >/dev/null 2>&1 || true

# Delete one job individually and delete the chain; stats must be archived
"$AC" delete "$idH1" >/dev/null
"$AC" chain delete "$cidH" >/dev/null
check "history.jsonl exists after delete" test -s "$HIST"
nope "job directory removed" test -d "$J/$idH1"
check "archived entry keeps id, status, findings, cost, tokens, run_log" \
  jq -se --arg id "$idH1" 'map(select(.id == $id)) | length == 1 and .[0].status == "done" and .[0].findings == "FINDINGS: 1 (high 0, medium 1, low 0)" and (.[0].cost_usd > 0) and ((.[0].run_log | length) >= 1)' "$HIST"
nope "privacy: no brief token in history.jsonl" grep -q SECRET_BRIEF_TOKEN_XYZ "$HIST"
nope "privacy: no result body in history.jsonl" grep -q SECRET_RESULT_BODY "$HIST"
check "allowlist: no runner_pid / pending_msg / session_id / log_offset / base_commit / followup_queue" \
  jq -se '([.[] | keys[]] | any(IN("runner_pid","pending_msg","session_id","log_offset","base_commit","followup_queue"))) | not' "$HIST"
check "chain delete archived chain_name and steps" \
  jq -se --arg cid "$cidH" 'map(select(.chain == $cid)) | length == 2 and all(.chain_name == "hist-pipe" and .step != null)' "$HIST"

# Delete the script job and verify .script is boolean true without raw command text
"$AC" delete "$idH2" >/dev/null
check "script step archived with boolean script flag only" \
  jq -se --arg id "$idH2" 'map(select(.id == $id)) | .[0].script == true' "$HIST"
nope "privacy: no raw script command in history.jsonl" grep -q SECRET_SCRIPT_CMD "$HIST"

# Corrupt line resilience + dedup + snapshot read-only check
printf 'NOT VALID JSON LINE\n\n' >> "$HIST"
hist_before=$(sha256sum "$HIST" | awk '{print $1}')
"$AC" snapshot --json > "$T/snap-hist.json"
hist_after=$(sha256sum "$HIST" | awk '{print $1}')
check "snapshot tolerates corrupt line and leaves history.jsonl untouched" is "$hist_before" "$hist_after"
check "snapshot history total_count includes deleted jobs" \
  jq -e --arg id "$idH1" '.history.total_count >= 4 and (.history.jobs | map(.id) | index($id) != null)' "$T/snap-hist.json"
check "snapshot history.summary computes last_24h, last_7d, all_time" \
  jq -e '.history.summary.all_time.jobs >= 4 and .history.summary.all_time.done >= 4 and .history.summary.last_24h.jobs >= 4' "$T/snap-hist.json"

# Live finished job isn't double-counted if its id also sits in history.jsonl
idH_live=$(echo "live finished for dedup" | ap start --profile small 2>/dev/null)
ap wait "$idH_live" --timeout 60 >/dev/null
jq -c --arg id "$idH_live" --argjson t "$(date +%s)" '. + {deleted_at: $t}' "$J/$idH_live/meta.json" >> "$HIST"
"$AC" snapshot --json > "$T/snap-dedup.json"
nope "live finished job excluded from history.jobs while on disk" \
  jq -e --arg id "$idH_live" '.history.jobs | map(.id) | index($id) != null' "$T/snap-dedup.json"

# ap history CLI + filters + SSH gate
check "ap history table runs cleanly" grep -q "$idH1" <<<"$(ap history)"
check "ap history --limit 1 returns 1 item" is "$("$AC" history --limit 1 --json | jq 'length')" 1
check "ap history --status done --json includes archived job" \
  jq -e --arg id "$idH1" 'any(.[]; .id == $id and .status == "done")' <<<"$("$AC" history --status done --json)"
check "ssh gate allows agentctl history --json" \
  bash -c "SSH_ORIGINAL_COMMAND='agentctl history --mine --json' '$ROOT/bin/agentctl-ssh' laptop | jq -e 'type == \"array\"' >/dev/null"
nope "ssh gate blocks agentctl history --owner other" \
  bash -c "SSH_ORIGINAL_COMMAND='agentctl history --owner bob --json' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"

# gc pruning by HISTORY_MAX_DAYS and HISTORY_MAX_ENTRIES + dedup
old_ts=$(( $(date +%s) - 100 * 86400 ))
jq -Rc --arg id "$idH1" 'fromjson? | objects | select(.id == $id)' "$HIST" >> "$HIST"
jq -cn --argjson ts "$old_ts" '{id:"j-20200101-000000-0001",status:"done",finished_at:$ts,deleted_at:$ts,runs:1,cost_usd:0}' >> "$HIST"
cp "$AGENT_POOL_CONFIG" "$T/config.before-hist"
printf 'HISTORY_MAX_DAYS=30\nHISTORY_MAX_ENTRIES=2\n' >> "$AGENT_POOL_CONFIG"
"$AC" gc >/dev/null
check "gc pruned old and excess entries down to 2" is "$(wc -l < "$HIST")" 2
nope "old entry pruned" grep -q "j-20200101-000000-0001" "$HIST"
check "gc dedup keeps unique job ids" jq -se '(map(.id) | length) == (map(.id) | unique | length)' "$HIST"

# HISTORY_ENABLED=off skips archiving
printf 'HISTORY_ENABLED=off\n' >> "$AGENT_POOL_CONFIG"
idH_off=$(echo "history disabled job" | ap start --profile small 2>/dev/null)
ap wait "$idH_off" --timeout 60 >/dev/null
"$AC" delete "$idH_off" >/dev/null
nope "HISTORY_ENABLED=off skips recording" grep -q "$idH_off" "$HIST"
cp "$T/config.before-hist" "$AGENT_POOL_CONFIG"
"$AC" delete "$idH_live" >/dev/null 2>&1 || true

echo "46. flows alias and reusable templates with --var"
cd "$T/proj"
tpl_out=$(ap flow templates)
check "ap flow templates lists built-in feature-flow" grep -q "feature-flow" <<<"$tpl_out"
check "template listing shows declared task parameter" grep -q "task" <<<"$tpl_out"
chk_ok=$(ap flow check feature-flow --var task="add widget" --var review_profile=small 2>&1) && rc=0 || rc=$?
check "ap flow check expands --var and defaults" bash -c "[[ $rc == 0 ]] && grep -q 'flow file OK' <<<\"$chk_ok\""
err=$(ap flow check feature-flow 2>&1 >/dev/null) || true
check "missing required --var refused before upload" grep -q "requires --var task=VALUE" <<<"$err"
mkdir -p "$T/proj/.agent-pool/templates"
cat > "$T/proj/.agent-pool/templates/b.md" <<'EOF2'
Do task for {{var:who|world}} on branch {{branch:build}}? No, on build!
EOF2
cat > "$T/proj/.agent-pool/templates/custom.yaml" <<'EOF2'
name: custom-{{var:who|world}}
steps:
  build:
    profile: small
    brief_file: b.md
  review:
    profile: small
    after: build
    base_job: build
    brief: "Review {{branch:build}}. FINDINGS=none"
EOF2
check "project template overrides/appears in ap flow templates" grep -qE "custom[[:space:]]+project" <<<"$(ap flow templates)"
cidF=$(ap flow start custom --var who=flows 2>/dev/null)
check "ap flow start creates flow id" matches "$cidF" '^c-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
ap flow wait "$cidF" --timeout 60 >/dev/null 2>&1 || true
check "ap flow status works" grep -q "custom-flows" <<<"$(ap flow status "$cidF")"
bjobF=$(ap flow status "$cidF" --json | jq -r '.steps[0].job')
check "expanded --var reached worker brief" grep -q "hello\|for flows" "$J/$bjobF/input/brief.md"
ap flow delete "$cidF" >/dev/null
check "ssh gate allows agentctl flow list" bash -c "SSH_ORIGINAL_COMMAND='agentctl flow list' '$ROOT/bin/agentctl-ssh' laptop >/dev/null"
nope "ssh gate rejects agentctl flow start without --package -" \
  bash -c "SSH_ORIGINAL_COMMAND='agentctl flow start --brief foo' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"
rm -rf "$T/proj/.agent-pool/templates"

echo "47. priority queue (--priority) and ap bump"
cp "$AGENT_POOL_CONFIG" "$T/config.before-pri"
printf 'POOL_CPUS=1\nPOOL_MEM_GB=2\n' >> "$AGENT_POOL_CONFIG"
idBlk=$(echo "SLEEP=20 blocker" | ap start --profile small 2>/dev/null); wait_status "$idBlk" running
idN1=$(echo "SLEEP=5 norm" | ap start --profile small --priority normal 2>/dev/null)
idL1=$(echo "SLEEP=5 low" | ap start --profile small --priority low 2>/dev/null)
idH1_p=$(echo "SLEEP=5 high" | ap start --profile small --priority high 2>/dev/null)
sleep 1
q_first=$("$AC" _plan | jq -r '.queue[0].id')
check "high priority job sorted to queue #1 ahead of normal and low" is "$q_first" "$idH1_p"
ap bump "$idL1" --priority high >/dev/null
q_order=$("$AC" _plan | jq -r '[.queue[].id] | join(" ")')
check "ap bump promotes low job ahead of normal" grep -qE "^($idH1_p $idL1|$idL1 $idH1_p) $idN1$" <<<"$q_order"
nope "other key cannot bump job" bash -c "AGENT_POOL_OWNER=other '$AC' bump '$idN1' >/dev/null 2>&1"
nope "cannot bump already running job" bash -c "'$AC' bump '$idBlk' >/dev/null 2>&1"
"$AC" stop "$idBlk" >/dev/null; "$AC" stop "$idN1" >/dev/null; "$AC" stop "$idL1" >/dev/null; "$AC" stop "$idH1_p" >/dev/null
cp "$T/config.before-pri" "$AGENT_POOL_CONFIG"

echo "48. stalled-worker watchdog"
cp "$AGENT_POOL_CONFIG" "$T/config.before-stall"
printf 'STALL_WARN_SECS=5\nSTALL_MAX_CPU_PCT=5\nSTALL_ACTION=warn\nMEM_SAMPLE_SECS=3600\n' >> "$AGENT_POOL_CONFIG"   # one sample; the test sets .mem_now
idW=$(echo "SLEEP=30 stall target" | ap start --profile small 2>/dev/null); wait_status "$idW" running
for _i in $(seq 1 40); do [[ -s "$J/$idW/log.jsonl" ]] && break; sleep 0.25; done
oldW=$(( $(date +%s) - 60 ))
jq --argjson t "$oldW" '.started_at = $t | .run_log[-1].started_at = $t | .mem_now = {used_mib: 100, total_mib: 2048, at: $t, cpu_pct: 1}' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
touch -d "@$oldW" "$J/$idW/log.jsonl" "$J/$idW/runner.log"
jq 'del(.mem_now)' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
"$AC" tick
check "no CPU sample (old runner, setup still running): unknown, not stalled" jq -e '.stalled_since == null' "$J/$idW/meta.json"
jq --argjson t "$(( oldW - 30 ))" '.mem_now = {used_mib: 100, total_mib: 2048, at: $t, cpu_pct: 1}' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
"$AC" tick
check "a CPU sample from before this run doesn't count" jq -e '.stalled_since == null' "$J/$idW/meta.json"
jq --argjson t "$oldW" '.mem_now = {used_mib: 100, total_mib: 2048, at: $t, cpu_pct: 1}' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
touch "$J/$idW/runner.log"
"$AC" tick
check "runner.log activity (provisioning, setup) is not idle" jq -e '.stalled_since == null' "$J/$idW/meta.json"
touch -d "@$oldW" "$J/$idW/runner.log"
"$AC" tick
check "watchdog sets stalled_since when log idle and CPU <= threshold" jq -e '.stalled_since != null' "$J/$idW/meta.json"
check "snapshot warnings include stalled job" jq -e --arg id "$idW" '.warnings | any(contains("may be stalled") and contains($id))' <<<"$("$AC" snapshot --json)"
jq --argjson t "$(date +%s)" '.mem_now = {used_mib: 100, total_mib: 2048, at: $t, cpu_pct: 85}' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
"$AC" tick
check "active CPU clears stalled_since" jq -e '.stalled_since == null' "$J/$idW/meta.json"
jq --argjson t "$(date +%s)" '.mem_now = {used_mib: 100, total_mib: 2048, at: $t, cpu_pct: 0}' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
touch -d "@$oldW" "$J/$idW/log.jsonl" "$J/$idW/runner.log"
printf 'STALL_ACTION=stop\n' >> "$AGENT_POOL_CONFIG"
"$AC" tick
check "STALL_ACTION=stop terminates persistently idle job" is "$(st "$idW")" stopped
jq --argjson t "$(date +%s)" '.stalled_since = $t | .stalled_reason = "x"' "$J/$idW/meta.json" > "$J/$idW/meta.tmp" && mv "$J/$idW/meta.tmp" "$J/$idW/meta.json"
"$AC" tick
check "a job that is no longer running loses the stall flag" jq -e '.stalled_since == null' "$J/$idW/meta.json"
cp "$T/config.before-stall" "$AGENT_POOL_CONFIG"

echo "49. historical p75 ETAs and dashboard insights"
rm -f "$HIST"
now49=$(date +%s)
for sfx in a1 a2 a3; do
  jq -cn --arg id "j-20261201-000001-00$sfx" --argjson sa "$((now49 - 1200))" --argjson fa "$((now49 - 1080))" \
    '{id:$id,owner:"laptop",repo:"test/proj",profile:"small",cpus:1,mem_gb:2,provider:null,model:"sonnet",status:"done",created_at:$sa,started_at:$sa,finished_at:$fa,deleted_at:$fa,runs:1,tokens_total:{input:100,output:2000,cache_read:5000},cost_usd:0.25,run_log:[{run:1,kind:"start",status:"done",model_used:"claude-sonnet-5-5",started_at:$sa,finished_at:$fa,usage:{output:2000,cost_usd:0.25},mem:{peak_used_mib:400,total_mib:2048,oom_kills:0,cpu_avg_pct:30}}]}' >> "$HIST"
done
for sfx in b1 b2; do
  jq -cn --arg id "j-20261201-000002-00$sfx" --argjson sa "$((now49 - 2400))" --argjson fa "$((now49 - 2000))" \
    '{id:$id,owner:"laptop",repo:"test/oversize",profile:"large",cpus:4,mem_gb:10,provider:"deepseek",model:"deepseek-flash",status:"done",created_at:$sa,started_at:$sa,finished_at:$fa,deleted_at:$fa,runs:1,tokens_total:{input:100,output:1000,cache_read:0},cost_usd:0.04,run_log:[{run:1,kind:"start",status:"done",model_used:"deepseek-flash",started_at:$sa,finished_at:$fa,usage:{output:1000,cost_usd:0.04},mem:{peak_used_mib:1200,total_mib:10240,oom_kills:0,cpu_avg_pct:15}}]}' >> "$HIST"
done
jq -cn --arg id "j-20261201-000003-00c1" --argjson sa "$((now49 - 3600))" --argjson fa "$((now49 - 3000))" \
  '{id:$id,owner:"laptop",repo:"test/oom",profile:"medium",cpus:2,mem_gb:4,provider:null,model:"opus",status:"done",created_at:$sa,started_at:$sa,finished_at:$fa,deleted_at:$fa,runs:1,tokens_total:{input:100,output:3000,cache_read:0},cost_usd:1.5,run_log:[{run:1,kind:"start",status:"done",model_used:"claude-opus-5-5",started_at:$sa,finished_at:$fa,usage:{output:3000,cost_usd:1.5},mem:{peak_used_mib:3900,total_mib:4096,oom_kills:1,cpu_avg_pct:90}}]}' >> "$HIST"
cp "$AGENT_POOL_CONFIG" "$T/config.before-eta"
printf 'POOL_CPUS=1\nPOOL_MEM_GB=2\n' >> "$AGENT_POOL_CONFIG"
idEtaRun=$(echo "SLEEP=20 eta run" | ap start --profile small 2>/dev/null); wait_status "$idEtaRun" running
idEtaQ=$(echo "SLEEP=5 eta queue" | ap start --profile small 2>/dev/null); sleep 1
snap49=$("$AC" snapshot --json)
check "snapshot top-level keys remain stable" is "$(jq -c 'keys' <<<"$snap49")" '["apdash_secrets","capacity","chains","codex","dashboard_write","disk","generated_at","history","host","jobs","models","provider_hosts_allowed","provider_hosts_dashboard","provider_wires_allowed","providers","providers_registry_error","providers_rev","providers_updated_at","providers_updated_by","sandboxes","schema","usage","version","vibe","vms","warnings"]'
check "insights flags oversized large -> medium" jq -e '.history.insights.sizing_hints | any(.repo == "test/oversize" and .kind == "oversized" and .suggested == "medium")' <<<"$snap49"
check "insights flags undersized/OOM medium -> large" jq -e '.history.insights.sizing_hints | any(.repo == "test/oom" and .kind == "undersized" and .suggested == "large")' <<<"$snap49"
check "insights aggregates by_repo and by_model" jq -e '(.history.insights.by_repo | length >= 3) and (.history.insights.by_model | length >= 3)' <<<"$snap49"
check "running job gets historical est_duration_s and est_finish_at < deadline" \
  jq -e --arg id "$idEtaRun" '.jobs[] | select(.id == $id) | (.est_duration_s != null and .est_duration_s > 0 and .est_samples >= 3 and .est_finish_at != null and .est_finish_at < .deadline)' <<<"$snap49"
check "queued job gets historical eta.likely earlier than no_later_than" \
  jq -e --arg id "$idEtaQ" '.jobs[] | select(.id == $id) | (.eta.likely != null and .eta.likely < .eta.no_later_than)' <<<"$snap49"
ro49=$(awk '/^(cmd_snapshot|capacity_json|chain_status_json)\(\) \{/,/^\}/' "$AC"; cat "$ROOT/bin/agentpool-vmstat")
nope "read-only guarantee still holds after ETA/insight additions" \
  grep -qE '"\$SBX" (exec|stop|rm|create|start|run)|reap_dead|spawn_runner|(^|[^_])mset |_mset |locked ' <<<"$ro49"
"$AC" stop "$idEtaRun" >/dev/null; "$AC" stop "$idEtaQ" >/dev/null
cp "$T/config.before-eta" "$AGENT_POOL_CONFIG"

echo "50. C/C++ sccache (WORKER_CCACHE) and shared HTTP package cache (WORKER_PKG_CACHE)"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-c50"
printf 'SCCACHE_REDIS_PASSWORD=pw50\n' > "$T/sccache50.env"
python3 -c 'import http.server as h
class H(h.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200 if self.path == "/healthz" else 404); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
h.ThreadingHTTPServer(("127.0.0.1", 17998), H).serve_forever()' &
CACHE50_PID=$!; sleep 1
printf 'WORKER_CCACHE=on\nSCCACHE_ENV_FILE=%s\nSCCACHE_ADDR=127.0.0.1:17998\nWORKER_PKG_CACHE=on\nPKG_CACHE_ADDR=127.0.0.1:17998\n' "$T/sccache50.env" >> "$AGENT_POOL_CONFIG"
idC50=$(ap start --profile small --run 'printf "CC=%s\nCXX=%s\nCMAKE=%s\nNPM=%s\nPIP=%s\nUV=%s\nTRUST=%s\n" "$CC" "$CXX" "$CMAKE_C_COMPILER_LAUNCHER" "$NPM_CONFIG_REGISTRY" "$PIP_INDEX_URL" "$UV_DEFAULT_INDEX" "$PIP_TRUSTED_HOST"' 2>/dev/null)
ap wait "$idC50" --timeout 60 >/dev/null
check "WORKER_CCACHE sets CC and CMAKE launcher" grep -q "CC=sccache gcc" "$J/$idC50/script.1.log"
check "WORKER_PKG_CACHE sets NPM/PIP/UV registry env" bash -c "grep -q 'NPM=http://127.0.0.1:17998/npm/' '$J/$idC50/script.1.log' && grep -q 'PIP=http://127.0.0.1:17998/pypi/' '$J/$idC50/script.1.log'"
check "pip trusts the plain-http cache host (else pip ignores the index)" grep -q "TRUST=127.0.0.1" "$J/$idC50/script.1.log"
check "pkg_cache.enabled recorded on run" jq -e '.run_log[0].pkg_cache.enabled == true' "$J/$idC50/meta.json"
printf 'PKG_CACHE_ADDR=127.0.0.1:1\n' >> "$AGENT_POOL_CONFIG"
idC50_down=$(ap start --profile small --run 'echo "NPM=${NPM_CONFIG_REGISTRY:-none}"' 2>/dev/null)
ap wait "$idC50_down" --timeout 60 >/dev/null
check "unreachable pkg cache fails soft and omits registry override" grep -q "NPM=none" "$J/$idC50_down/script.1.log"
check "pkg_cache.unreachable recorded on run" jq -e '.run_log[0].pkg_cache.unreachable == true' "$J/$idC50_down/meta.json"
kill "$CACHE50_PID" 2>/dev/null || true
cp "$T/config.before-c50" "$AGENT_POOL_CONFIG"

echo "51. Antigravity (agy) harness: login & apikey modes, followups, failures, ssh gate, cap, chains"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-agy"
nope "disabled by default: ap start --harness agy refused" bash -c 'echo x | ap start --profile small --harness agy >/dev/null 2>&1'
printf 'steps:\n  review:\n    harness: agy\n    brief: look\n' > "$T/agy-off.yaml"
nope "disabled by default: chain check with harness agy refused" bash -c "ap chain check '$T/agy-off.yaml' >/dev/null 2>&1"

cat >> "$AGENT_POOL_CONFIG" <<'EOF'
AGY_ENABLED=on
AGY_AUTH=login
AGY_SBX_AGENT=shell
AGY_SBX_KIT=/opt/agent-pool/kits/antigravity-mixin
AGY_KIT_ARGS="auth_method=consumer"
AGY_MODELS="gemini-4-hydrogen gemini-4-neon"
AGY_DEFAULT_MODEL=gemini-4-hydrogen
AGY_DEFAULT_EFFORT=medium
AGY_MODE=accept-edits
EOF
check "ap agy reports status" grep -q "enabled=on auth=login" <<<"$(ap agy)"
check "capacity shows agy when enabled" grep -q "^agy: enabled (auth login" <<<"$(ap capacity)"
check "capacity --json includes harnesses.agy" is "$("$AC" capacity --json | jq -r '.harnesses.agy.enabled')" true

idG=$(echo "build feature via agy" | ap start --profile small --harness agy 2>"$T/agy.err")
ap wait "$idG" --timeout 60 >/dev/null
check "agy job succeeded" is "$(st "$idG")" done
check "start report prefixes agy:" grep -q "| agy:gemini-4-hydrogen/medium |" "$T/agy.err"
check "agy VM created with kit, kit-arg, SSH_CONNECTION, no --env-file" bash -c "
  ca=\$(cat '$FAKE_SBX_DIR/ap-$idG/create-args')
  grep -q -- '--kit /opt/agent-pool/kits/antigravity-mixin' <<<\"\$ca\" &&
  grep -q -- '--kit-arg auth_method=consumer' <<<\"\$ca\" &&
  grep -q -- 'SSH_CONNECTION=sandbox 0 sandbox 0' <<<\"\$ca\" &&
  grep -q -- 'AGY_CLI_DISABLE_AUTO_UPDATE=true' <<<\"\$ca\" &&
  ! grep -q -- '--env-file' <<<\"\$ca\"
"
al="$FAKE_SBX_DIR/ap-$idG/home/agent/agy-args.log"
check "agy invoked with default model & effort, bypass, mode, stream-json" bash -c "
  grep -q 'model=gemini-4-hydrogen effort=medium conv=none mode=accept-edits' '$al' &&
  grep -q 'input_fmt=stream-json output_fmt=stream-json' '$al' &&
  grep -q 'claude_tok=none' '$al'
"
check "agy model list cached on the first turn (help on stderr, tab-separated list)" is \
  "$(jq -r '.models | join(" ")' "$T/state/agy-models.json")" \
  "gemini-4-neon-medium gemini-4-neon-high gemini-4-hydrogen-low gemini-4-carbon-high gemini-pro-orchestrator-neon"
agyFetched=$(jq .fetched_at "$T/state/agy-models.json")
check "agy received system instructions + brief on stream-json stdin" bash -c "
  grep -q 'Job ID: $idG' '$FAKE_SBX_DIR/ap-$idG/home/agent/prompts.log' &&
  grep -q 'build feature via agy' '$FAKE_SBX_DIR/ap-$idG/home/agent/prompts.log'
"
check "agy conversation_id stored as session_id" matches "$(mf "$idG" .session_id)" '^agy-sess-'
check "agy output tokens do not double-count thinking" is "$(mf "$idG" .tokens_total.output)" 600
check "agy cache_read recorded, cache_write 0" is "$(mf "$idG" .tokens_total.cache_read)/$(mf "$idG" .tokens_total.cache_write)" "9000/0"
check "agy login mode cost is 0 (null per run)" is "$(mf "$idG" .run_log[0].usage.cost_usd)" null
check "ap logs renders agy init/tool/say/end" bash -c "
  lg=\$(ap logs '$idG')
  grep -q '^\[init\] harness=agy session=agy-sess-' <<<\"\$lg\" &&
  grep -q '^\[tool\] run_command make test' <<<\"\$lg\" &&
  grep -q '^\[say\] working on it' <<<\"\$lg\" &&
  grep -q '^\[end\] SUCCESS turns=2' <<<\"\$lg\"
"
check "ap list shows agy: prefix" grep -q "agy:gemini-4-hydrogen/medium" <<<"$(ap list)"
check "ap result shows agy: prefix" grep -q "^model: agy: " <<<"$(ap result "$idG")"
check "ap result --json has harness=agy" is "$(ap result "$idG" --json | jq -r .harness)" agy
check "snapshot --json includes harness=agy" is "$("$AC" snapshot --json | jq -r --arg id "$idG" '.jobs[] | select(.id==$id) | .harness')" agy

gsid=$(mf "$idG" .session_id)
echo "warm follow" | ap followup "$idG" --model gemini-4-neon >/dev/null 2>&1
ap wait "$idG" --timeout 60 >/dev/null
check "agy warm followup passed --conversation" grep -q "model=gemini-4-neon .*conv=$gsid" "$al"
echo "fresh follow" | ap followup "$idG" --fresh >/dev/null 2>&1
ap wait "$idG" --timeout 60 >/dev/null
check "agy fresh followup started new conversation with instructions" bash -c "
  tail -1 '$al' | grep -q 'conv=none' &&
  grep -q 'This is run 3 of this job, started as a fresh conversation' '$FAKE_SBX_DIR/ap-$idG/home/agent/prompts.log'
"
nope "followup cannot switch harness" bash -c "echo x | ap followup $idG --harness claude >/dev/null 2>&1"
nope "followup validates agy model against AGY_MODELS" bash -c "echo x | ap followup $idG --model bogus >/dev/null 2>&1"

# apikey mode (service + custom) and AGY_PRICES
cat >> "$AGENT_POOL_CONFIG" <<'EOF'
AGY_AUTH=apikey
AGY_API_KEY_MODE=service
AGY_PRICES="gemini-4-hydrogen=1.0,4.0,0,0.25"
EOF
echo "gk-service-secret" | "$AC" agy set-key >/dev/null
check "set-key service stores google secret and allows host" bash -c "
  grep -q '^service google$' '$FAKE_SBX_DIR/secrets' &&
  grep -q 'allow network generativelanguage.googleapis.com' '$FAKE_SBX_DIR/policy'
"
idAK=$(echo "apikey job" | ap start --profile small --harness agy 2>/dev/null)
ap wait "$idAK" --timeout 60 >/dev/null
check "apikey service passes modelProvider=gemini" grep -q 'settings={"modelProvider":"gemini"}' "$FAKE_SBX_DIR/ap-$idAK/home/agent/agy-args.log"
check "apikey job computes cost from AGY_PRICES" is "$(mf "$idAK" .cost_usd)" 0.0062
check "agy model list not probed again within AGY_MODELS_CACHE_HOURS" is "$(jq .fetched_at "$T/state/agy-models.json")" "$agyFetched"

echo 'AGY_API_KEY_MODE=custom' >> "$AGENT_POOL_CONFIG"
echo "gk-custom-secret" | "$AC" agy set-key >/dev/null
check "set-key custom stores host+placeholder" grep -q '^generativelanguage.googleapis.com agentpool-agy-gemini$' "$FAKE_SBX_DIR/secrets"
idAKC=$(echo "apikey custom" | ap start --profile small --harness agy 2>/dev/null)
ap wait "$idAKC" --timeout 60 >/dev/null
check "apikey custom passes placeholder GEMINI_API_KEY" grep -q 'gemini_key=agentpool-agy-gemini' "$FAKE_SBX_DIR/ap-$idAKC/home/agent/agy-args.log"

# Failures & rejections
idAF=$(echo "please FAIL" | ap start --profile small --harness agy 2>/dev/null)
ap wait "$idAF" --timeout 60 >/dev/null || true
check "agy FAIL ends failed with error message" bash -c "[[ '$(st "$idAF")' == failed ]] && grep -q 'simulated agy failure' <<<'$(mf "$idAF" .error)'"

idAD=$(echo "trigger DENIED" | ap start --profile small --harness agy 2>/dev/null)
ap wait "$idAD" --timeout 60 >/dev/null || true
check "agy DENIED ends failed despite exit 0" bash -c "[[ '$(st "$idAD")' == failed ]] && grep -q 'permission denied: run_command' <<<'$(mf "$idAD" .error)'"

idAN=$(echo "NORESULT NOEVENT" | ap start --profile small --harness agy 2>/dev/null)
ap wait "$idAN" --timeout 60 >/dev/null || true
check "agy NOEVENT records partial stream usage and fails" is "$(st "$idAN")/$(mf "$idAN" .tokens_total.output)" "failed/200"

idAE=$(echo 'no effort' | FAKE_AGY_NO_EFFORT=1 ap start --profile small --harness agy --effort high 2>/dev/null)
ap wait "$idAE" --timeout 60 >/dev/null
check "agy without --effort records effort_note" grep -q "does not support --effort" <<<"$(mf "$idAE" .effort_note)"

nope "agy + --provider refused" bash -c "echo x | ap start --profile small --harness agy --provider nope >/dev/null 2>&1"
nope "agy + --subagents refused" bash -c "echo x | ap start --profile small --harness agy --subagents >/dev/null 2>&1"
nope "agy + --ultracode refused" bash -c "echo x | ap start --profile small --harness agy --ultracode >/dev/null 2>&1"
nope "unknown harness refused" bash -c "echo x | ap start --profile small --harness bogus >/dev/null 2>&1"
nope "disallowed agy model refused" bash -c "echo x | ap start --profile small --harness agy --model bogus >/dev/null 2>&1"

# SSH gate + allow-hosts
check "ssh gate allows agy status" gate "agentctl agy status"
nope "ssh gate rejects agy set-key" gate "agentctl agy set-key"
nope "ssh gate rejects agy allow-hosts" gate "agentctl agy allow-hosts"
echo 'AGY_AUTH=login' >> "$AGENT_POOL_CONFIG"
"$AC" agy allow-hosts >/dev/null
check "agy allow-hosts allows Google OAuth & Antigravity hosts" bash -c "
  grep -q 'allow network oauth2.googleapis.com' '$FAKE_SBX_DIR/policy' &&
  grep -q 'allow network cloudcode-pa.googleapis.com' '$FAKE_SBX_DIR/policy'
"

# AGY_MAX_JOBS=1 cap does not block claude jobs
echo 'AGY_MAX_JOBS=1' >> "$AGENT_POOL_CONFIG"
idM1=$(echo "SLEEP=4 agy cap 1" | ap start --profile small --harness agy 2>/dev/null)
wait_status "$idM1" running
idM2=$(echo "agy cap 2" | ap start --profile small --harness agy 2>"$T/m2.err")
sleep 2
check "2nd agy job queued by harness limit" matches "$(st "$idM2"):$(mf "$idM2" .waiting_for)" '^queued:harness limit'
idMC=$(echo "claude passes agy cap" | ap start --profile small 2>/dev/null)
ap wait "$idMC" --timeout 60 >/dev/null
check "claude job ran while 2nd agy job waited on AGY_MAX_JOBS" is "$(st "$idMC")" done
ap wait "$idM2" --timeout 60 >/dev/null
check "2nd agy job ran after 1st finished" is "$(st "$idM2")" done
echo 'AGY_MAX_JOBS=0' >> "$AGENT_POOL_CONFIG"

# Cross-vendor chain + chain check + chain set
cat > "$T/xvendor.yaml" <<'EOF'
name: xvendor
steps:
  build:
    profile: small
    model: sonnet
    brief: build it
  review:
    after: build
    base_job: build
    profile: small
    harness: agy
    brief: |
      REVIEW_FINDINGS: 1 (high 1, medium 0, low 0)
      End with FINDINGS:
  fix:
    followup_of: build
    fresh: true
    after: review
    if: findings(review) > 0
    message: fix it {{result:review}}
  agy_step:
    profile: small
    harness: agy
    brief: initial agy step
  agy_follow:
    followup_of: agy_step
    model: gemini-4-neon
    message: polish it
EOF
check "chain check shows agy: on agy steps and followups" bash -c "
  chk=\$(ap chain check '$T/xvendor.yaml' 2>&1)
  grep -q '^review | new job | .* | agy:gemini-4-hydrogen/medium' <<<\"\$chk\" &&
  grep -q '^agy_follow | followup of agy_step | .* | agy:gemini-4-neon/medium' <<<\"\$chk\"
"
cidX=$(ap chain start "$T/xvendor.yaml" 2>/dev/null)
ap chain wait "$cidX" --timeout 60 >/dev/null
check "cross-vendor chain finished" grep -q '^fix .* done' <<<"$(ap chain status "$cidX")"
check "cross-vendor chain status shows agy:" grep -q 'agy:gemini-4-neon' <<<"$(ap chain status "$cidX")"

cat > "$T/xset.yaml" <<'EOF'
steps:
  hold:
    profile: small
    run: "sleep 3"
  target:
    after: hold
    profile: small
    brief: waiting step
EOF
cidS=$(ap chain start "$T/xset.yaml" 2>/dev/null)
check "chain set can switch waiting step to --harness agy" grep -q "agy:gemini-4-hydrogen" <<<"$(ap chain set "$cidS" target --harness agy)"
ap chain stop "$cidS" >/dev/null 2>&1 || true
ap chain delete "$cidS" >/dev/null 2>&1 || true
ap chain delete "$cidX" >/dev/null 2>&1 || true

cp "$T/config.before-agy" "$AGENT_POOL_CONFIG"

echo "52. review fixes: --var quoting, priority on steps, history, agy switched off, chain set"
cd "$T/proj"
mkdir -p "$T/proj/.agent-pool/templates"
cat > "$T/proj/.agent-pool/templates/multi.yaml" <<'EOF'
name: "multi {{var:title|x}}"
steps:
  build:
    profile: small
    brief: |
      Task:
      {{var:task}}
      End.
EOF
cidV=$(ap flow start multi --var task=$'first line\npr: true\nlast line' --var title='say "hi"' 2>"$T/multi.err") || true
check "multi-line --var inside a block scalar and a quoted value give a valid flow" matches "$cidV" '^c-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
jV=$(jq -r '.steps[0].job // empty' "$T/state/chains/$cidV.json" 2>/dev/null)
check "the whole multi-line value is in the brief" bash -c "grep -q '^pr: true$' '$J/$jV/input/brief.md' && grep -q '^last line$' '$J/$jV/input/brief.md' && grep -q '^End.$' '$J/$jV/input/brief.md'"
nope "and did not become a key of the step" jq -e '.open_pr == true' "$J/$jV/meta.json"
check "a quoted value keeps its quotes" is "$(jq -r .name "$T/state/chains/$cidV.json")" 'multi say "hi"'
ap chain wait "$cidV" --timeout 60 >/dev/null 2>&1 || true
printf 'steps:
  b:
    profile: small
    brief_file: briefs/q.md
' > "$T/proj/.agent-pool/templates/bf.yaml"
mkdir -p "$T/proj/.agent-pool/templates/briefs"
printf 'Say "{{var:title}}" twice.
' > "$T/proj/.agent-pool/templates/briefs/q.md"
cidQ=$(ap flow start bf --var title='a "b" c' 2>/dev/null) || true
jQ=$(jq -r '.steps[0].job // empty' "$T/state/chains/$cidQ.json" 2>/dev/null)
check "a brief file gets the value as-is (no YAML escaping)" grep -qF 'Say "a "b" c" twice.' "$J/$jQ/input/brief.md"
ap chain wait "$cidQ" --timeout 60 >/dev/null 2>&1 || true
cat > "$T/pri-bad.yaml" <<'EOF'
steps:
  a:
    profile: small
    priority: urgent
    brief: x
EOF
err=$(ap flow check "$T/pri-bad.yaml" 2>&1 >/dev/null) || true
check "flow check catches an invalid priority" grep -q "invalid priority 'urgent'" <<<"$err"
cat > "$T/pri-fu.yaml" <<'EOF'
steps:
  a:
    profile: small
    brief: x
  b:
    followup_of: a
    priority: high
    message: y
EOF
err=$(ap flow check "$T/pri-fu.yaml" 2>&1 >/dev/null) || true
check "priority on a followup step is refused (it runs at its job's priority)" grep -q "a followup keeps its job" <<<"$err"
# History: a job deleted before it ever ran is not history; archived entries carry the harness.
hb=$(wc -l < "$T/state/history.jsonl" 2>/dev/null || echo 0)
idQ=$(echo "never runs" | ap start --profile small --after "$jV" --if "findings($jV) > 99" 2>/dev/null)
ap delete "$idQ" >/dev/null 2>&1 || true
check "a job that never ran is not archived" is "$(wc -l < "$T/state/history.jsonl" 2>/dev/null || echo 0)" "$hb"
ap chain delete "$cidV" >/dev/null 2>&1 || true
check "archived entries carry the harness" is "$(tail -1 "$T/state/history.jsonl" | jq -r .harness)" claude
printf '{"id":"partial' >> "$T/state/history.jsonl"
idH=$(ap start --profile small --run true 2>/dev/null); ap wait "$idH" --timeout 60 >/dev/null || true; ap delete "$idH" >/dev/null 2>&1 || true
check "a partial last line doesn't swallow the next entry" is "$(tail -1 "$T/state/history.jsonl" | jq -r .id)" "$idH"
# agy switched off after jobs exist: no more agy turns.
cp "$AGENT_POOL_CONFIG" "$T/config.before-52"
cat >> "$AGENT_POOL_CONFIG" <<'EOF'
AGY_ENABLED=on
AGY_AUTH=login
AGY_SBX_AGENT=shell
AGY_DEFAULT_MODEL=gemini-4-hydrogen
EOF
idO=$(echo "agy job" | ap start --profile small --harness agy 2>/dev/null); ap wait "$idO" --timeout 60 >/dev/null || true
cat > "$T/set-back.yaml" <<'EOF'
steps:
  hold:
    profile: small
    run: "sleep 3"
  target:
    after: hold
    profile: small
    harness: agy
    brief: waiting agy step
EOF
cidB=$(ap chain start "$T/set-back.yaml" 2>/dev/null)
rc=0; ap chain set "$cidB" target --harness claude >/dev/null 2>&1 || rc=$?
jB=$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidB.json")
check "chain set --harness claude on a waiting agy step works" bash -c "[[ $rc == 0 && \$(jq -r .harness '$J/$jB/meta.json') == claude ]]"
ap chain stop "$cidB" >/dev/null 2>&1 || true; ap chain delete "$cidB" >/dev/null 2>&1 || true
idHold=$(ap start --profile small --run "sleep 4" 2>/dev/null)
idO2=$(echo "queued agy job" | ap start --profile small --harness agy --after "$idHold" 2>/dev/null) || true
printf 'AGY_ENABLED=off\n' >> "$AGENT_POOL_CONFIG"
ap wait "$idO2" --timeout 60 >/dev/null 2>&1 || true
check "agy work queued before agy was switched off fails instead of running" is "$(mf "$idO2" .status)" failed
check "and says why" grep -q "harness agy is disabled" <<<"$(mf "$idO2" .error)"
check "it never ran a turn" is "$(mf "$idO2" '.run_log | length')" 0
check "and its run is not counted" is "$(mf "$idO2" .runs)" 0
err=$(echo "more" | ap followup "$idO" 2>&1 >/dev/null) || true
check "AGY_ENABLED=off refuses followups of agy jobs" grep -q "harness 'agy' is disabled" <<<"$err"
echo "script" | ap followup "$idO" --run true >/dev/null 2>&1; ap wait "$idO" --timeout 60 >/dev/null || true
check "script steps of an agy job still run (no model)" is "$(st "$idO")" done
ap delete "$idO2" >/dev/null 2>&1 || true
cp "$T/config.before-52" "$AGENT_POOL_CONFIG"
# chain set --harness with the step's current harness changes nothing.
cat > "$T/set-same.yaml" <<'EOF'
steps:
  hold:
    profile: small
    run: "sleep 3"
  target:
    after: hold
    profile: small
    model: sonnet
    brief: waiting step
EOF
cidT=$(ap chain start "$T/set-same.yaml" 2>/dev/null)
ap chain set "$cidT" target --harness claude >/dev/null 2>&1 || true
jT=$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidT.json")
check "chain set --harness claude on a claude step keeps its model" is "$(mf "$jT" .model)" sonnet
ap chain stop "$cidT" >/dev/null 2>&1 || true; ap chain delete "$cidT" >/dev/null 2>&1 || true

echo "53. model policy: ap models, init/set/rollback, enforcement, re-check before a run, dashboard inbox"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-pol"
PF="$T/state/model-policy.json"
cat >> "$AGENT_POOL_CONFIG" <<EOF
AGY_ENABLED=on
AGY_AUTH=login
AGY_SBX_AGENT=shell
AGY_MODELS=
AGY_DEFAULT_MODEL=gemini-4-hydrogen-low
PROVIDER_deepseek_URL=https://api.deepseek.example/anthropic
PROVIDER_deepseek_MODELS="deepseek-flash deepseek-flash[1m] deepseek-v4-pro deepseek-v4-pro[1m]"
PROVIDER_deepseek_DEFAULT="deepseek-flash[1m]"
PROVIDER_deepseek_SMALL=deepseek-v4-pro
APDASH_INBOX=$T/inbox/policy-request.json
APDASH_RESULT=$T/dashres/policy-result.json
EOF
mkdir -p "$T/inbox" "$T/dashres"
# Without a policy file nothing changes.
idN=$(echo "no policy" | ap start --profile small --provider deepseek --model deepseek-v4-pro 2>"$T/pol0.err"); ap wait "$idN" --timeout 60 >/dev/null
check "no policy: a config-allowed model runs as before" is "$(st "$idN")" done
nope "no policy: no [avoid] tag, no policy line" grep -qE '\[avoid\]|^policy:' "$T/pol0.err"
check "no policy: the provider job's SMALL model is used as before" grep -q "haiku=deepseek-v4-pro " "$FAKE_SBX_DIR/ap-$idN/home/agent/claude-args.log"
check "meta: model_source explicit, no policy_rev" is "$(mf "$idN" '"\(.model_source) \(.policy_rev)"')" "explicit null"
idN2=$(echo "default" | ap start --profile small --provider deepseek 2>/dev/null); ap wait "$idN2" --timeout 60 >/dev/null
check "no policy: the provider's config default" is "$(mf "$idN2" '"\(.model) \(.model_source)"')" "deepseek-flash[1m] default"
mj=$(ap models --json)
check "models --json: top-level shape" is "$(jq 'keys == ["agy_list_fetched_at","codex_list_fetched_at","enabled","pins","policy_error","rev","target_order","targets","updated_at","updated_by","vibe_list_fetched_at"] and .rev == null and .enabled' <<<"$mj")" true
check "models --json: one entry per target" is "$(jq -c '[.targets[].key]' <<<"$mj")" '["claude","agy","provider:deepseek"]'
check "models --json: target shape" is "$(jq '.targets[0] | keys == ["allowlist","avoid","blocked","catalog","default","enabled","key","label","locked","models","note","order","start","unlisted"]' <<<"$mj")" true
check "models --json: claude catalog = aliases" is "$(jq -c '[.targets[0].catalog[] | "\(.name):\(.source)"]' <<<"$mj")" '["sonnet:alias","haiku:alias","opus:alias"]'
check "models --json: provider default and start option" is "$(jq -r '.targets[2] | "\(.default)|\(.start)|\(.models | length)"' <<<"$mj")" "deepseek-flash[1m]|--provider deepseek|4"
check "ap models (text) without a policy" grep -q "no model policy" <<<"$(ap models)"
# ssh: reading allowed, changing refused
for c in "models" "models --json" "models list" "models list --json"; do
  check "ssh allows '$c'" bash -c "SSH_ORIGINAL_COMMAND='agentctl $c' '$ROOT/bin/agentctl-ssh' laptop >/dev/null 2>&1"
done
for c in "models init" "models set --stdin --base-rev 0" "models apply-inbox" "models rollback 1" "models log" "models list x"; do
  nope "ssh refuses '$c'" bash -c "SSH_ORIGINAL_COMMAND='agentctl $c' '$ROOT/bin/agentctl-ssh' laptop </dev/null >/dev/null 2>&1"
done
nope "a remote caller can't init" bash -c "AGENT_POOL_OWNER=laptop '$AC' models init >/dev/null 2>&1"
# The shipped starter (config/model-policy.example.json) is neutral and installs cleanly into an empty state dir.
mkdir -p "$T/starter-state"; sed "s#^STATE_DIR=.*#STATE_DIR=$T/starter-state#" "$AGENT_POOL_CONFIG" > "$T/starter-config"; echo "STATE_DIR=$T/starter-state" >> "$T/starter-config"
out=$(AGENT_POOL_CONFIG="$T/starter-config" "$AC" models init 2>&1) && rc=0 || rc=$?
check "models init (the starter): installs as rev 1" bash -c '[[ $1 == 0 ]] && grep -q "model policy rev 1 saved" <<<"$2"' _ "$rc" "$out"
check "the starter blocks and avoids nothing" is "$(jq -c '[.targets[] | (.avoid | length) + (.blocked | length)] | add' "$T/starter-state/model-policy.json")" 0
check "the starter says it is an example" jqq '[.targets[].note] | all(test("Example"))' "$T/starter-state/model-policy.json"
nope "models init --from a missing file is refused" bash -c "AGENT_POOL_CONFIG='$T/starter-config' '$AC' models init --from /nonexistent >/dev/null 2>&1"
rm -rf "$T/starter-state" "$T/starter-config"
# init (from the test policy: avoid opus, block deepseek-v4-pro, ... what the checks below enforce)
out=$("$AC" models init --from "$ROOT/tests/fixtures/model-policy.test.json" 2>&1); check "models init: rev 1" grep -q "model policy rev 1 saved" <<<"$out"
check "policy file mode 600, rev 1, by cli" is "$(stat -c %a "$PF") $(jq -r '"\(.rev) \(.updated_by)"' "$PF")" "600 1 cli"
nope "a second init is refused" bash -c "'$AC' models init >/dev/null 2>&1"
check "revision kept, log line written" bash -c "test -f '$T/state/model-policy.revs/rev-1.json' && grep -q '\"rev\":1' '$T/state/model-policy.log.jsonl'"
R="$T/dashres/policy-result.json"
check "init: result file with request_id null and the current policy" is "$(jq -c '[.request_id, .ok, .rev, .error, .current.rev, .current.updated_by, (.current.policy | keys)]' "$R")" '[null,true,1,null,1,"cli",["schema","target_order","targets"]]'
check "init: result's current policy is the policy file" is "$(jq -c '.current.policy.targets' "$R")" "$(jq -c '.targets' "$PF")"
check "init: result file mode 0640" is "$(stat -c %a "$R")" 640
mj=$(ap models --json)
check "models --json: rev and writer" is "$(jq -r '"\(.rev) \(.updated_by) \(.target_order | join(","))"' <<<"$mj")" "1 cli claude,agy,provider:deepseek"
check "claude: order and states" is "$(jq -c '[.targets[0].models[] | "\(.rank) \(.name) \(.state)"]' <<<"$mj")" '["1 sonnet ok","2 haiku ok","3 opus avoid"]'
check "claude default from the order" is "$(jq -r '.targets[0].default' <<<"$mj")" sonnet
check "agy default: first allowed, not-avoid model in the order" is "$(jq -r '.targets[1].default' <<<"$mj")" gemini-4-neon-medium
check "agy pattern rows show their matches" is "$(jq -r '.targets[1].models[] | select(.name == "gemini-4-hydrogen-*") | "\(.state) \(.matches)"' <<<"$mj")" "ok 1"
check "deepseek: pro blocked, flash first" is "$(jq -c '.targets[2] | [.default, ([.models[] | select(.state == "blocked") | .name] | sort)]' <<<"$mj")" '["deepseek-flash",["deepseek-v4-pro","deepseek-v4-pro[1m]"]]'
check "ap models (text): note, states, footer" bash -c "o=\$(ap models); grep -q 'owner note: opus only when really needed' <<<\"\$o\" && grep -q '3 opus avoid' <<<\"\$o\" && grep -q '^policy rev 1, updated .* by cli' <<<\"\$o\""
# enforcement at start
idP1=$(echo "x" | ap start --profile small 2>/dev/null)
check "start without --model: the policy default is stored" is "$(mf "$idP1" '"\(.model) \(.model_source) \(.policy_rev)"')" "sonnet default 1"
idP2=$(echo "x" | ap start --profile small --model opus 2>"$T/pol1.err")
check "avoid model accepted, start line tagged [avoid]" grep -q "| opus \[avoid\] | limit" "$T/pol1.err"
check "and a policy: line on stderr" grep -q "^policy: opus is 'avoid' (only when really needed): tell the user why" "$T/pol1.err"
idP3=$(echo "x" | ap start --profile small --model claude-opus-5-5 2>"$T/pol2.err")
check "claude family: avoid opus catches claude-opus-5-5" grep -q "claude-opus-5-5 \[avoid\]" "$T/pol2.err"
idP4=$(echo "x" | ap start --profile small --provider deepseek 2>"$T/pol3.err")
check "provider default from the order (not the config default)" grep -q "| deepseek:deepseek-flash | " "$T/pol3.err"
err=$(echo "x" | ap start --profile small --provider deepseek --model deepseek-v4-pro 2>&1 >/dev/null) || true
check "blocked model refused at start, alternatives listed" grep -q "model 'deepseek-v4-pro' is blocked by the owner's model policy for provider deepseek (use: deepseek-flash, deepseek-flash\[1m\]; see 'ap models')" <<<"$err"
idP5=$(echo "x" | ap start --profile small --harness agy --model gemini-4-carbon-high 2>"$T/pol4.err")
check "agy: carbon is avoid (pattern entry)" grep -q "agy:gemini-4-carbon-high \[avoid\]" "$T/pol4.err"
idP6=$(echo "x" | ap start --profile small --harness agy 2>/dev/null)
check "agy without --model: neon-medium from the order" is "$(mf "$idP6" .model)" gemini-4-neon-medium
for j in "$idP1" "$idP2" "$idP3" "$idP4" "$idP5" "$idP6"; do ap wait "$j" --timeout 60 >/dev/null || true; done
check "a blocked SMALL model is replaced by the provider's policy default" grep -q "haiku=deepseek-flash sub=deepseek-flash" "$FAKE_SBX_DIR/ap-$idP4/home/agent/claude-args.log"
err=$(echo "x" | ap followup "$idP4" --model deepseek-v4-pro 2>&1 >/dev/null) || true
check "blocked model refused at followup" grep -q "is blocked by the owner's model policy" <<<"$err"
# chains: lint and set
printf 'steps:\n  build:\n    provider: deepseek\n    model: deepseek-v4-pro\n    brief: b\n' > "$T/pol-bad.yaml"
check "chain check: blocked model is an error with alternatives" grep -q "step build: model 'deepseek-v4-pro' is blocked.*(use: deepseek-flash" <<<"$(ap chain check "$T/pol-bad.yaml" 2>&1)"
printf 'steps:\n  build:\n    model: opus\n    brief: b\n  rev:\n    after: build\n    harness: agy\n    brief: r\n' > "$T/pol-avoid.yaml"
co=$(ap chain check "$T/pol-avoid.yaml" 2>&1)
check "chain check: avoid model is a warning" grep -q "warning: step build: opus is 'avoid'" <<<"$co"
check "chain check: plan line tagged [avoid]" grep -q "^build | new job | .* | opus \[avoid\] |" <<<"$co"
check "chain check: default resolved from the policy" grep -q "^rev | new job | .* | agy:gemini-4-neon-medium |" <<<"$co"
printf 'steps:\n  hold:\n    profile: small\n    run: "sleep 3"\n  target:\n    after: hold\n    profile: small\n    brief: waiting step\n' > "$T/pol-set.yaml"
cidP=$(ap chain start "$T/pol-set.yaml" 2>/dev/null)
nope "chain set: blocked model refused" bash -c "ap chain set '$cidP' target --provider deepseek --model deepseek-v4-pro >/dev/null 2>&1"
ap chain set "$cidP" target --provider deepseek >/dev/null 2>&1 || true
jP=$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidP.json")
check "chain set: provider switch takes the policy default" is "$(mf "$jP" '"\(.provider) \(.model) \(.model_source)"')" "deepseek deepseek-flash default"
ap chain stop "$cidP" >/dev/null 2>&1 || true; ap chain delete "$cidP" >/dev/null 2>&1 || true
# chain set on a followup step: the model gate and the avoid flag of the queue entry
printf 'steps:\n  hold:\n    profile: small\n    run: "sleep 4"\n  b1:\n    after: hold\n    profile: small\n    brief: b1\n  f1:\n    followup_of: b1\n    message: f1\n  b2:\n    after: hold\n    profile: small\n    provider: deepseek\n    brief: b2\n  f2:\n    followup_of: b2\n    message: f2\n' > "$T/pol-fu.yaml"
cidF=$(ap chain start "$T/pol-fu.yaml" 2>/dev/null)
ap chain set "$cidF" f1 --model opus >/dev/null 2>&1 || true
jF1=$(jq -r '.steps[] | select(.name == "b1") | .job' "$T/state/chains/$cidF.json")
check "chain set on a followup: avoid model flagged in the queue entry" is "$(mf "$jF1" '.followup_queue[0] | "\(.model) \(.avoid)"')" "opus true"
nope "chain set on a followup: blocked model refused" bash -c "ap chain set '$cidF' f2 --model deepseek-v4-pro >/dev/null 2>&1"
ap chain stop "$cidF" >/dev/null 2>&1 || true; ap chain delete "$cidF" >/dev/null 2>&1 || true
# a '*' pattern is not a model name
printf 'steps:\n  build:\n    harness: agy\n    model: gemini-4-carbon-*\n    brief: b\n' > "$T/pol-star.yaml"
check "chain check: a '*' model is an error" grep -q "step build: invalid model 'gemini-4-carbon-\*'" <<<"$(ap chain check "$T/pol-star.yaml" 2>&1)"
# models set with base_rev
pset() { local f=$1 b=$2; shift 2; jq "$f" "$PF" | "$AC" models set --stdin --base-rev "$b" "$@"; }
out=$(pset '.targets.claude.note = "changed"' 1 --by tester 2>&1)
check "set with the current base_rev: rev 2" bash -c "grep -q 'rev 2 saved' <<<'$out' && [[ \$(jq -r '\"\(.rev) \(.updated_by) \(.targets.claude.note)\"' '$PF') == '2 tester changed' ]]"
check "set: result file carries rev 2 as current" is "$(jq -r '"\(.request_id) \(.ok) \(.rev) \(.current.rev) \(.current.updated_by) \(.current.policy.targets.claude.note)"' "$R")" "null true 2 2 tester changed"
rbefore=$(cat "$R")
err=$(pset '.targets.claude.note = "again"' 1 2>&1) || true
check "stale base_rev refused" grep -q "stale base revision 1 (the policy is at rev 2 now)" <<<"$err"
check "a refused CLI set leaves the result file alone" is "$(cat "$R")" "$rbefore"
err=$(pset '.targets["provider:deepseek"].order += ["deepseek-other"]' 2 2>&1) || true
check "widening beyond the config refused" grep -q "can't allow what the root config doesn't" <<<"$err"
err=$(pset '.targets.agy.order += ["gemini-*-x"]' 2 2>&1) || true
check "bad entry ('*' not at the end) refused" grep -q "invalid name 'gemini-\*-x'" <<<"$err"
err=$(pset '.targets.agy.order += ["a b"]' 2 2>&1) || true
check "entry with a space refused" grep -q "invalid characters" <<<"$err"
err=$(pset '.targets["provider:deepseek"].order = [] | .targets["provider:deepseek"].blocked += ["deepseek-flash"]' 2 2>&1) || true
check "last usable model guard" grep -q "provider:deepseek: no usable model would be left" <<<"$err"
err=$(pset ".targets.claude.note = \"$(printf 'x%.0s' $(seq 1 201))\"" 2 2>&1) || true
check "note over 200 characters refused" grep -q "at most 200 characters" <<<"$err"
err=$(pset '.targets.foo = {}' 2 2>&1) || true
check "unknown target refused" grep -q "unknown target foo" <<<"$err"
err=$(pset '.targets.claude = {order: [], avoid: [], blocked: ["sonnet","haiku","opus"], unlisted: "allow"}' 2 2>&1) || true
check "last usable model guard: claude families all blocked (no allowlist)" grep -q "claude: no usable model would be left" <<<"$err"
err=$(pset '.targets.agy = {order: [], avoid: [], blocked: ["gemini-*","claude-*"], unlisted: "allow"}' 2 2>&1) || true
check "last usable model guard: agy known models all blocked (no allowlist)" grep -q "agy: no usable model would be left" <<<"$err"
err=$(pset '.targets.claude.note = "a‮b"' 2 2>&1) || true
check "note with a bidi override refused" grep -q "note: printable characters only" <<<"$err"
err=$(pset '.targets.claude.note = "a\u009bb"' 2 2>&1) || true
check "note with a C1 control refused" grep -q "note: printable characters only" <<<"$err"
check "refused writes changed nothing" is "$(jq .rev "$PF")" 2
# pins can't be undone by the policy
cp "$AGENT_POOL_CONFIG" "$T/config.before-pins"
printf 'MODEL_PINNED_AVOID="agy:gemini-4-neon-medium"\nMODEL_PINNED_BLOCK="provider:deepseek:deepseek-flash"\n' >> "$AGENT_POOL_CONFIG"
mj=$(ap models --json)
check "pinned avoid: neon-medium avoid, default moves on" is "$(jq -r '.targets[1] | "\(.models[] | select(.name == "gemini-4-neon-medium") | .state) \(.default)"' <<<"$mj")" "avoid gemini-4-neon-high"
check "pins are shown as locked with the reason" grep -q "pinned block (MODEL_PINNED_BLOCK" <<<"$(jq -r '.targets[2].locked[].reason' <<<"$mj")"
check "pins listed at the top" is "$(jq -c '.pins' <<<"$mj")" '{"avoid":["agy:gemini-4-neon-medium"],"block":["provider:deepseek:deepseek-flash"]}'
check "locked rows carry their kind" is "$(jq -r '[(.targets[2].locked[] | select(.name == "deepseek-flash") | .kind), (.targets[1].locked[] | select(.name == "gemini-4-neon-medium") | .kind)] | join(" ")' <<<"$mj")" "pin_block pin_avoid"
check "allowlist flag per target" is "$(jq -r '[.targets[] | .allowlist] | map(tostring) | join(" ")' <<<"$mj")" "false false true"
idCase=$(echo x | ap start --profile small --harness agy --model GEMINI-4-NEON-MEDIUM 2>"$T/polcase.err"); ap wait "$idCase" --timeout 60 >/dev/null 2>&1 || true
check "pins match regardless of case" grep -q "GEMINI-4-NEON-MEDIUM \[avoid\]" "$T/polcase.err"
nope "pinned block wins over the policy's order" bash -c "echo x | ap start --profile small --provider deepseek --model deepseek-flash >/dev/null 2>&1"
pset '.targets["provider:deepseek"].blocked = []' 2 >/dev/null 2>&1
nope "a policy without the block still can't run it" bash -c "echo x | ap start --profile small --provider deepseek --model deepseek-flash >/dev/null 2>&1"
cp "$T/config.before-pins" "$AGENT_POOL_CONFIG"
# claude: subagents with opus blocked; no claude order; family entries with full names in the config
cl=$(jq -c .targets.claude "$PF"); r0=$(jq .rev "$PF")
pset '.targets.claude = {order: ["sonnet"], avoid: [], blocked: ["opus"], unlisted: "allow"}' "$r0" >/dev/null 2>&1
idSub=$(echo "delegate" | ap start --profile small --subagents --model sonnet 2>/dev/null); ap wait "$idSub" --timeout 60 >/dev/null 2>&1 || true
check "subagents: a blocked opus is pointed at the claude default" grep -q "ANTHROPIC_DEFAULT_OPUS_MODEL=sonnet" "$FAKE_SBX_DIR/calls.log"
pset '.targets.claude.order = []' "$((r0 + 1))" >/dev/null 2>&1
check "claude without an order, opus blocked: accepted" is "$(jq -c '[.rev, .targets.claude.order]' "$PF")" "[$((r0 + 2)),[]]"
echo "WORKER_MODEL=opus" >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small 2>&1 >/dev/null) || true
check "no claude order: a blocked WORKER_MODEL is refused at start" grep -q "no allowed default model for claude: the configured default opus is blocked" <<<"$err"
printf 'steps:\n  b:\n    brief: b\n' > "$T/pol-wm.yaml"
check "chain check: a blocked default is an error" grep -q "step b: no allowed default model for claude" <<<"$(ap chain check "$T/pol-wm.yaml" 2>&1)"
mv "$PF" "$T/policy.keep"
printf 'MODEL_PINNED_BLOCK="claude:opus"\n' >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small 2>&1 >/dev/null) || true
check "pins only: a pinned-block WORKER_MODEL is refused at start" grep -q "the configured default opus is blocked" <<<"$err"
mv "$T/policy.keep" "$PF"
echo "MODEL_POLICY=off" >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small --model opus 2>&1 >/dev/null) || true
check "MODEL_POLICY=off: root pins still apply" grep -q "model 'opus' is blocked" <<<"$err"
cp "$T/config.before-pins" "$AGENT_POOL_CONFIG"
printf 'WORKER_MODELS="claude-sonnet-5-5 claude-opus-5-5"\n' >> "$AGENT_POOL_CONFIG"
out=$(pset '.targets.claude = {order: ["sonnet","opus"], avoid: [], blocked: [], unlisted: "allow"}' "$((r0 + 2))" 2>&1) || true
check "family entries are within full-name WORKER_MODELS" grep -q "rev $((r0 + 3)) saved" <<<"$out"
check "and resolve to the configured full name" is "$(ap models --json | jq -r '.targets[0].default')" claude-sonnet-5-5
cp "$T/config.before-pins" "$AGENT_POOL_CONFIG"
pset ".targets.claude = $cl" "$((r0 + 3))" >/dev/null 2>&1
check "claude target restored" is "$(jq -c .targets.claude "$PF")" "$cl"
# re-check before a run
rev=$(jq .rev "$PF")
idHo=$(ap start --profile small --run "sleep 12" 2>/dev/null)
idEx=$(echo "explicit" | ap start --profile small --provider deepseek --model deepseek-flash --after "$idHo" 2>/dev/null)
idDf=$(echo "default" | ap start --profile small --after "$idHo" 2>/dev/null)
idFo=$(echo "base" | ap start --profile small --run true 2>/dev/null); ap wait "$idFo" --timeout 60 >/dev/null || true
echo "fix" | ap followup "$idFo" --after "$idHo" --model haiku >/dev/null 2>&1
check "default job starts with the policy default" is "$(mf "$idDf" .model)" sonnet
pset '.targets["provider:deepseek"].order -= ["deepseek-flash"] | .targets["provider:deepseek"].blocked += ["deepseek-flash"]
      | .targets.claude.order = ["sonnet","opus"] | .targets.claude.blocked = ["haiku"]' "$rev" >/dev/null
for j in "$idEx" "$idDf"; do ap wait "$j" --timeout 60 >/dev/null 2>&1 || true; done
ap wait "$idFo" --timeout 60 >/dev/null 2>&1 || true
check "explicit model blocked meanwhile: fails before the VM starts" is "$(st "$idEx")" failed
check "with the reason and the next allowed model" grep -q "model deepseek-flash blocked by owner policy rev $((rev + 1)); next allowed: deepseek-flash\[1m\]" <<<"$(mf "$idEx" .error)"
nope "no sandbox was created for it" test -d "$FAKE_SBX_DIR/ap-$idEx"
check "its run is not counted" is "$(mf "$idEx" .runs)" 0
check "a queued followup with a now-blocked model fails at release" bash -c "[[ \$(jq -r '.followup_queue[-1].status' '$J/$idFo/meta.json') == failed ]] && jq -r '.followup_queue[-1].reason' '$J/$idFo/meta.json' | grep -q 'model haiku blocked by owner policy'"
pset '.targets.claude.order = ["opus","sonnet"] | .targets.claude.avoid = [] | .targets.claude.blocked = []' "$((rev + 1))" >/dev/null
idHo2=$(ap start --profile small --run "sleep 8" 2>/dev/null)
idDf2=$(echo "default 2" | ap start --profile small --after "$idHo2" 2>/dev/null)
check "default job queued with opus" is "$(mf "$idDf2" .model)" opus
pset '.targets.claude.order = ["haiku","sonnet","opus"]' "$((rev + 2))" >/dev/null
ap wait "$idDf2" --timeout 60 >/dev/null || true
check "a default job is re-resolved to the current default" grep -q "^model=haiku" "$FAKE_SBX_DIR/ap-$idDf2/home/agent/claude-args.log"
check "and the change is logged" grep -q "default model opus -> haiku" "$J/$idDf2/runner.log"
# rollback and log
out=$("$AC" models rollback 1 2>&1)
check "rollback: a new revision with rev 1's content" bash -c "grep -q 'rollback to rev 1' <<<'$out' && [[ \$(jq -c '.targets.claude.order' '$PF') == '[\"sonnet\",\"haiku\",\"opus\"]' ]]"
check "rollback: result file has the new rev as current" is "$(jq -c '[.request_id, .ok, .rev == .current.rev, .current.rev, .current.policy.targets.claude.order]' "$R")" "[null,true,true,$(jq .rev "$PF"),[\"sonnet\",\"haiku\",\"opus\"]]"
check "models log lists the changes" grep -q "by tester" <<<"$("$AC" models log)"
nope "models log is admin-only" bash -c "AGENT_POOL_OWNER=laptop '$AC' models log >/dev/null 2>&1"
# rollback to a revision the root config no longer allows
cp "$AGENT_POOL_CONFIG" "$T/config.before-rb"
printf 'PROVIDER_deepseek_MODELS="deepseek-v4-pro deepseek-flash[1m]"\n' >> "$AGENT_POOL_CONFIG"
rbrev=$(jq .rev "$PF")
err=$("$AC" models rollback 1 2>&1) || true
check "rollback to a revision the config now disallows is refused" bash -c "grep -q \"can't allow what the root config doesn't\" <<<\"\$1\" && [[ \$(jq .rev '$PF') == $rbrev ]]" _ "$err"
cp "$T/config.before-rb" "$AGENT_POOL_CONFIG"
# dashboard inbox (apply-inbox)
rev=$(jq .rev "$PF")
R="$T/dashres/policy-result.json"
jq -n --argjson b "$rev" --slurpfile p "$PF" '{request_id: "00000000000000cc", base_rev: $b, policy: ($p[0] | .targets.claude.note = "x")}' > "$T/inbox/policy-request.json"
check "apply-inbox without APDASH_WRITE=on: refused (reported, exit 0)" "$AC" models apply-inbox 2>/dev/null
check "apply-inbox: Save off reported, inbox emptied, nothing applied" bash -c "jq -r .error '$R' | grep -q 'Save is disabled in the root config' && [[ ! -e '$T/inbox/policy-request.json' && \$(jq .rev '$PF') == $rev ]]"
echo "APDASH_WRITE=on" >> "$AGENT_POOL_CONFIG"
echo '{broken' > "$T/inbox/policy-request.json"
"$AC" models apply-inbox >/dev/null 2>&1 || true
check "apply-inbox: bad JSON refused" grep -q "expected JSON" <<<"$(jq -r .error "$R")"
jq -n --argjson b "$rev" --slurpfile p "$PF" '{request_id: "NOT-HEX", base_rev: $b, policy: $p[0]}' > "$T/inbox/policy-request.json"
"$AC" models apply-inbox >/dev/null 2>&1 || true
check "apply-inbox: bad request_id refused" is "$(jq -r '"\(.request_id) \(.error)"' "$R")" "null refused: request_id must be 16-64 hex characters"
jq -n --argjson b "$rev" --slurpfile p "$PF" '{request_id: "0123456789abcdef", base_rev: $b, policy: ($p[0] | .targets.claude.note = "from the page")}' > "$T/inbox/policy-request.json"
"$AC" models apply-inbox >/dev/null 2>&1
check "apply-inbox: applied, by dashboard" is "$(jq -r '"\(.rev) \(.updated_by) \(.targets.claude.note)"' "$PF")" "$((rev + 1)) dashboard from the page"
check "apply-inbox: result file" is "$(jq -c '{request_id, ok, rev, error}' "$R")" "{\"request_id\":\"0123456789abcdef\",\"ok\":true,\"rev\":$((rev + 1)),\"error\":null}"
check "apply-inbox: result carries the new policy as current" is "$(jq -r '"\(.current.rev) \(.current.updated_by) \(.current.policy.targets.claude.note) \(.current.policy.schema)"' "$R")" "$((rev + 1)) dashboard from the page 1"
check "apply-inbox: result mode 0640, inbox emptied" bash -c "[[ \$(stat -c %a '$R') == 640 && ! -e '$T/inbox/policy-request.json' ]]"
jq -n --argjson b "$rev" --slurpfile p "$PF" '{request_id: "00000000000000aa", base_rev: $b, policy: $p[0]}' > "$T/inbox/policy-request.json"
check "apply-inbox: stale rev refused (reported, exit 0)" "$AC" models apply-inbox 2>/dev/null
check "apply-inbox: stale reported in the result" is "$(jq -r '"\(.request_id) \(.ok) \(.error | test("stale"))"' "$R")" "00000000000000aa false true"
check "apply-inbox: a stale refusal carries the server's current policy" is "$(jq -c '[.rev, .current.rev, .current.policy.targets.claude.note]' "$R")" "[null,$((rev + 1)),\"from the page\"]"
check "apply-inbox: current policy is the policy file" is "$(jq -c '.current.policy | {target_order, targets}' "$R")" "$(jq -c '{target_order, targets}' "$PF")"
echo '{"request_id":"00000000000000bb","base_rev":1,"policy":{}}' > "$T/elsewhere.json"
ln -s "$T/elsewhere.json" "$T/inbox/policy-request.json"
check "apply-inbox: symlink refused (reported, exit 0)" "$AC" models apply-inbox 2>/dev/null
check "apply-inbox: symlink reason, target untouched" bash -c "jq -r .error '$R' | grep -q symlink && test -f '$T/elsewhere.json' && [[ ! -e '$T/inbox/policy-request.json' ]]"
head -c 40000 /dev/zero | tr '\0' ' ' > "$T/inbox/policy-request.json"
check "apply-inbox: oversize refused (reported, exit 0)" "$AC" models apply-inbox 2>/dev/null
check "apply-inbox: oversize reason" grep -q "larger than 32 KB" <<<"$(jq -r .error "$R")"
check "apply-inbox: nothing applied by the refused requests" is "$(jq .rev "$PF")" "$((rev + 1))"
check "apply-inbox: empty inbox is fine" is "$("$AC" models apply-inbox)" "inbox empty"
sed -i '/^APDASH_WRITE=on$/d' "$AGENT_POOL_CONFIG"
# snapshot: .models and .dashboard_write; still read-only
printf '{"fetched_at": 1796822000, "models": ["gemini-4-neon-medium", "gemini-4-carbon-high", "bad name"]}\n' > "$T/state/agy-models.json"
# No test runner of THIS run may be alive across the mark: a runner's start/exit takes the state
# lock and writes meta.json, which is not a write by the snapshot. (The lock file itself is always
# empty — locked() re-opens it with 9>"$LOCK" on every critical section — so its mtime only records
# the last flock and it is excluded from the find below; the check also asserts it stayed empty, so
# a snapshot that wrote into it would still be caught.)
for i in $(seq 1 120); do test_runners_busy || break; sleep 0.5; done
ap list >/dev/null; sleep 1; touch "$T/mark"; sleep 1
: > "$FAKE_SBX_DIR/calls.log"
"$AC" snapshot --json > "$T/snapP.json"
check "snapshot: .models has the policy" is "$(jq -r '"\(.models.rev) \(.models.agy_list_fetched_at)"' "$T/snapP.json")" "$((rev + 1)) 1796822000"
check "snapshot: .models is models --json" is "$(jq -c '.models | del(.targets)' "$T/snapP.json")" "$("$AC" models --json | jq -c 'del(.targets)')"
check "snapshot: live agy names in the catalog (bad ones dropped)" bash -c "jq -e '.models.targets[] | select(.key == \"agy\") | (.catalog | any(.name == \"gemini-4-carbon-high\" and .source == \"live\")) and (.catalog | all(.name != \"bad name\"))' '$T/snapP.json' >/dev/null"
check "snapshot: dashboard_write false by default" is "$(jq .dashboard_write "$T/snapP.json")" false
check "snapshot: still only 'sbx ls'" is "$(sort -u "$FAKE_SBX_DIR/calls.log")" "sbx --no-input ls --json"
check "snapshot and models wrote nothing (and the lock file stayed empty)" is "$(find "$T/state" -newer "$T/mark" -type f ! -name lock | wc -l):$(stat -c %s "$T/state/lock")" "0:0"
echo "APDASH_WRITE=on" >> "$AGENT_POOL_CONFIG"
check "snapshot: dashboard_write with APDASH_WRITE=on" is "$("$AC" snapshot --json | jq .dashboard_write)" true
# kill switch and a corrupt file
echo "MODEL_POLICY=off" >> "$AGENT_POOL_CONFIG"
idOff=$(echo "x" | ap start --profile small --model opus 2>"$T/pol5.err"); ap wait "$idOff" --timeout 60 >/dev/null || true
nope "MODEL_POLICY=off: no avoid tag" grep -q "\[avoid\]" "$T/pol5.err"
check "MODEL_POLICY=off: models --json says not enabled" is "$("$AC" models --json | jq .enabled)" false
cp "$T/config.before-pins" "$AGENT_POOL_CONFIG"
cp "$PF" "$T/policy.good"; echo "{broken" > "$PF"
err=$(echo "x" | ap start --profile small 2>&1 >/dev/null) || true
check "corrupt policy: start fails closed" grep -q "model policy unreadable" <<<"$err"
check "corrupt policy: ap models shows the error" grep -q "policy error: model policy unreadable" <<<"$(ap models)"
cp "$T/policy.good" "$PF"
# a CLI write after a dashboard Save keeps that request's outcome (the page may still be waiting)
cp "$AGENT_POOL_CONFIG" "$T/config.before-keep"
echo "APDASH_WRITE=on" >> "$AGENT_POOL_CONFIG"
rv=$(jq .rev "$PF")
jq -n --argjson b "$rv" --slurpfile p "$PF" '{request_id: "00000000000000dd", base_rev: $b, policy: ($p[0] | .targets.claude.note = "page save")}' > "$T/inbox/policy-request.json"
"$AC" models apply-inbox >/dev/null 2>&1
jq '.targets.claude.note = "cli after page"' "$PF" | "$AC" models set --stdin --base-rev "$((rv + 1))" >/dev/null 2>&1
check "CLI write after a Save: the Save's request_id, ok and rev stay, current is the CLI's rev" is "$(jq -c '[.request_id, .ok, .rev, .error, .current.rev, .current.policy.targets.claude.note]' "$R")" "[\"00000000000000dd\",true,$((rv + 1)),null,$((rv + 2)),\"cli after page\"]"
cp "$T/config.before-keep" "$AGENT_POOL_CONFIG"
rv=$(jq .rev "$PF")
# the result file is a convenience: a missing or read-only directory never fails a CLI write
cp "$AGENT_POOL_CONFIG" "$T/config.before-res"
echo "APDASH_RESULT=$T/no-such-dir/policy-result.json" >> "$AGENT_POOL_CONFIG"
out=$(jq '.targets.claude.note = "no dir"' "$PF" | "$AC" models set --stdin --base-rev "$rv" 2>&1) && rc=0 || rc=$?
check "set without the result directory: saved, exit 0, nothing created" bash -c "[[ $rc == 0 ]] && grep -q 'rev $((rv + 1)) saved' <<<\"\$1\" && [[ ! -e '$T/no-such-dir' ]]" _ "$out"
cp "$T/config.before-res" "$AGENT_POOL_CONFIG"
mkdir -p "$T/rodir"; chmod 555 "$T/rodir"
if [[ ! -w "$T/rodir" ]]; then
  echo "APDASH_RESULT=$T/rodir/policy-result.json" >> "$AGENT_POOL_CONFIG"
  out=$(jq '.targets.claude.note = "read-only"' "$PF" | "$AC" models set --stdin --base-rev "$((rv + 1))" 2>&1) && rc=0 || rc=$?
  check "set with a read-only result directory: saved, exit 0" bash -c "[[ $rc == 0 ]] && grep -q 'rev $((rv + 2)) saved' <<<\"\$1\" && [[ -z \$(ls -A '$T/rodir') ]]" _ "$out"
  cp "$T/config.before-res" "$AGENT_POOL_CONFIG"
else
  echo "  skip read-only result directory test (running as root)"
fi
chmod 755 "$T/rodir"
cp "$T/config.before-pol" "$AGENT_POOL_CONFIG"
rm -f "$PF"

echo "54. dashboard write path (static)"
DC="$ROOT/deploy/dashboard/conf/default.conf"; DT="$ROOT/deploy/dashboard/templates/apdash.conf.template"; DY="$ROOT/deploy/dashboard/compose.yml"
check "nginx: exactly two non-GET locations (policy Save + provider)" is "$(grep -c 'limit_except' "$DC")" "$(( $(grep -c 'limit_except GET { deny all; }' "$DC") + 2 ))"
check "nginx: the non-GET ones are PUT only" is "$(grep -c 'limit_except PUT { deny all; }' "$DC")" 2
check "nginx: dav_methods PUT, twice (one per write location)" is "$(grep -cE '^\s*dav_methods' "$DC"):$(grep -cE '^\s*dav_methods PUT;$' "$DC")" 2:2
check "nginx: each write location writes one fixed file" is "$(grep -c 'alias /inbox' "$DC"):$(grep -c 'alias /inbox/policy-request.json;' "$DC"):$(grep -c 'alias /inbox-secrets/request.json;' "$DC")" 2:1:1
check "nginx: create_full_put_path off" grep -qE '^\s*create_full_put_path off;$' "$DC"
check "nginx: guard key covers every guard" grep -qF 'map "$request_method:$apdash_write_on:$apdash_owner_set:$apdash_login_ok:$http_x_apdash_write:$http_sec_fetch_site:$apdash_origin_ok:$apdash_json" $apdash_put_denied' "$DC"
check "nginx: only the full match opens it" grep -qF '"PUT:1:1:1:1:same-origin:1:1" 0;' "$DC"
check "nginx: write guard defaults to deny" bash -c "grep -A1 'apdash_put_denied {' '$DC' | grep -q 'default 1;'"
check "nginx: refused at server level (before rate limit)" grep -qE '^\s*if \(\$apdash_put_refused\) \{ return 403; \}$' "$DC"
check "nginx: write location re-checks the guards" grep -qE '^\s*if \(\$apdash_put_denied\) \{ return 403; \}$' "$DC"
check "nginx: 32k body, 6r/m" bash -c "grep -qE '^\s*client_max_body_size 32k;' '$DC' && grep -q 'rate=6r/m' '$DC'"
check "nginx: owner login check active on all reads" is "$(grep -cE '^\s*if \(\$apdash_read_denied\) \{ return 403; \}$' "$DC")" 4
nope "nginx: no commented-out guards" grep -qE '^\s*#\s*if \(' "$DC"
check "template: write on only for exactly 'on'" grep -qF 'map "${APDASH_WRITE}" $apdash_write_on' "$DT"
check "template: empty or unrendered owner = not set" bash -c "grep -qF '\"\" 0;' '$DT' && grep -qF '\"~^\\$\{\" 0;' '$DT'"
check "template: login map defaults to deny" bash -c "grep -A1 'apdash_login_ok {' '$DT' | grep -q 'default 0;'"
nope "no logins hard-coded in nginx files" grep -qE '"[^"$ ]+@[^" ]+" +[01];' "$DC" "$DT"
check "compose: Save off by default" grep -qF 'APDASH_WRITE: ${APDASH_WRITE:-off}' "$DY"
check "compose: owner login only from the stack env" grep -qF 'APDASH_OWNER_LOGIN: ${APDASH_OWNER_LOGIN:-}' "$DY"
check "compose: envsubst limited to APDASH_*" grep -qF 'NGINX_ENVSUBST_FILTER: ^APDASH_' "$DY"
check "compose: exactly two rw mounts (policy inbox + tmpfs secrets inbox)" is "$(grep -cE ':rw$' "$DY"):$(grep -cE '^\s*- /var/lib/agent-pool-dash-inbox:/inbox:rw$' "$DY"):$(grep -cE '^\s*- /run/agent-pool-dash-secrets:/inbox-secrets:rw$' "$DY")" 2:1:1
check "compose: every other bind mount is ro" is "$(grep -E '^\s*- /[^ ]+:/[^ ]+$' "$DY" | grep -cvE ':(ro|rw)$')" 0
check "compose: still read-only rootfs, no caps" bash -c "grep -q 'read_only: true' '$DY' && grep -qF 'cap_drop: [ALL]' '$DY'"
check "policy unit runs agentctl models apply-inbox" grep -qx 'ExecStart=/opt/agent-pool/bin/agentctl models apply-inbox' "$ROOT/systemd/agent-pool-policy.service"
check "policy unit hardened" bash -c "grep -qx 'NoNewPrivileges=yes' '$ROOT/systemd/agent-pool-policy.service' && grep -qx 'MemoryMax=64M' '$ROOT/systemd/agent-pool-policy.service' && grep -qx 'RestrictAddressFamilies=AF_UNIX' '$ROOT/systemd/agent-pool-policy.service'"
check "policy path unit watches the inbox file" bash -c "grep -qx 'PathExists=/var/lib/agent-pool-dash-inbox/policy-request.json' '$ROOT/systemd/agent-pool-policy.path' && grep -qx 'Unit=agent-pool-policy.service' '$ROOT/systemd/agent-pool-policy.path'"
check "install.sh: inbox agentpool:apdash 2770" grep -qF 'install -d -o "$POOL_USER" -g apdash -m 2770 /var/lib/agent-pool-dash-inbox' "$ROOT/install.sh"
check "install.sh: path unit enabled only with APDASH_WRITE=on" bash -c "grep -A2 'if \[\[ \"\$DASH_WRITE\" == on \]\]' '$ROOT/install.sh' | grep -q 'enable --now agent-pool-policy.path'"
check "dashboard app.js: a noted VM shows its note as the name; other unmatched VMs keep '(not matched to a job)'" bash -c "
  grep -qF 'm.note || m.vnum' '$ROOT/deploy/dashboard/www/app.js' &&
  grep -qF 'm.note ? \"\" : m.attribution' '$ROOT/deploy/dashboard/www/app.js'"
# The grep above only sees strings. With node available, also render three VM rows through the real
# expressions of renderVms (extracted from app.js at run time, not copied here): a noted VM shows its
# note as the name and no "(not matched ...)" suffix; an unmatched VM without a note keeps the suffix.
cat > "$T/render-vms-check.js" <<'JS'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const lines = src.split('\n');
const nameLine = lines.find(l => l.includes('m.note || m.vnum'));
const attrLine = lines.find(l => l.includes('m.note ? "" : m.attribution'));
if (!nameLine || !attrLine) { console.error('renderVms expressions not found in app.js'); process.exit(3); }
const document = { createTextNode: t => ({ text: String(t) }) };
const el = (tag, cls, text) => ({ tag, cls, text: String(text) });
const jobName = j => 'job ' + j.id;
function render(m, j) {
  const who = { children: [], appendChild(c) { this.children.push(c); } };
  eval(nameLine);
  eval(attrLine);
  return who.children.map(c => c.text);
}
function eq(a, b, what) {
  if (a !== b) { console.error('FAIL ' + what + ': got ' + JSON.stringify(a) + ', want ' + JSON.stringify(b)); process.exit(1); }
}
let [name, attr] = render({ note: 'sbx kit builder (builds local kits, e.g. the agy kit; its cache)', vnum: 'VM 2', attribution: 'none' }, null);
eq(name, 'sbx kit builder (builds local kits, e.g. the agy kit; its cache)', 'noted VM name');
eq(attr, '', 'noted VM suffix');
[name, attr] = render({ vnum: 'VM 7', attribution: 'none' }, null);
eq(name, 'VM 7', 'unmatched VM name');
eq(attr, ' (not matched to a job)', 'unmatched VM suffix');
[name, attr] = render({ vnum: 'VM 9', attribution: 'exact' }, { id: 'j-1' });
eq(name, 'job j-1', 'job VM name');
eq(attr, '', 'job VM suffix');
JS
if command -v node >/dev/null; then
  check "dashboard app.js rendering (node, the real renderVms expressions): noted VM, unmatched VM, job VM" \
    node "$T/render-vms-check.js" "$ROOT/deploy/dashboard/www/app.js"
else
  echo "  skip (no node for the app.js rendering check)"
fi
check "apply-inbox refuses unless APDASH_WRITE=on" grep -q 'if \[\[ "$APDASH_WRITE" != on \]\]; then err=' "$ROOT/bin/agentctl"

echo "55. snapshot chain cache (collector only)"
cd "$T/proj"
printf 'steps:\n  a:\n    profile: small\n    run: "true"\n  b:\n    after: a\n    profile: small\n    run: "true"\n' > "$T/cache-chain.yaml"
cidC=$(ap chain start "$T/cache-chain.yaml" 2>/dev/null); ap chain wait "$cidC" --timeout 120 >/dev/null 2>&1 || true
check "chain cache: test chain finished" is "$(ap chain status "$cidC" --json | jq -r '[.steps[].state] | unique | join(",")')" done
SC="$T/dashc/.chain-cache"; mkdir -p "$T/dashc"
# A step's runner writes status=done (what `chain wait` sees), then still logs, stops the VM and
# takes the job lock: on a slow machine that tail outlasted a fixed `sleep 1` and the check below
# flaked. Wait until the chain's runners are gone and the state dir has been quiet for a second.
runner_gone() { local pid; pid=$(mf "$1" .runner_pid); [[ ! "$pid" =~ ^[0-9]+$ ]] || ! tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline" | grep -q "agentctl _run $1"; }
state_quiet() { local i; for i in $(seq 1 30); do touch "$T/mark"; sleep 1; [[ -z "$(find "$T/state" -newer "$T/mark" -print -quit)" ]] && return 0; done; return 1; }
ap list >/dev/null
# No runner of THIS test run may be alive across the snapshots below (see section 53): their
# lock/meta writes are not writes by the snapshot.
for i in $(seq 1 120); do test_runners_busy || break; sleep 0.5; done
for j in $(ap chain status "$cidC" --json | jq -r '.steps[].job // empty' | sort -u); do
  for i in $(seq 1 60); do runner_gone "$j" && break; sleep 0.5; done
done
check "chain cache: the chain's runners exited and the state dir went quiet" state_quiet
# What the state dir looks like now (names, sizes, mtimes); the snapshots below must leave it as it is.
state_fp() { find "$T/state" ! -name lock -printf '%p %s %T@\n' 2>/dev/null | sort; }
state_quiet >/dev/null; state_fp > "$T/state.fp0"
"$AC" snapshot --json > "$T/snapNC.json"
check "chain cache: nothing cached without AGENTPOOL_SNAPSHOT_CACHE" test ! -e "$SC"
AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json > "$T/snapC1.json"
check "chain cache: a finished chain is cached" test -s "$SC/$cidC"
check "chain cache: cache dir 0700" is "$(stat -c %a "$SC")" 700
AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json > "$T/snapC2.json"
check "chain cache: same chains without, cold and warm" bash -c "a=\$(jq -c .chains '$T/snapNC.json'); [[ -n \$a && \"\$a\" == \"\$(jq -c .chains '$T/snapC1.json')\" && \"\$a\" == \"\$(jq -c .chains '$T/snapC2.json')\" ]]"
state_fp > "$T/state.fp1"
check "chain cache: the snapshot still wrote nothing in the state dir (lock stayed empty)" is "$(diff "$T/state.fp0" "$T/state.fp1" | wc -l):$(stat -c %s "$T/state/lock")" "0:0"
nope "chain cache: refused inside the state dir" bash -c "AGENTPOOL_SNAPSHOT_CACHE='$T/state/cachex' '$AC' snapshot --json >/dev/null; test -e '$T/state/cachex'"
# reuse: a marked entry with a valid key is served as it is
sed -i '2s/"name":null/"name":"from-the-cache"/' "$SC/$cidC"
check "chain cache: the second snapshot reuses the entry" is "$(AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json | jq -r --arg c "$cidC" '.chains[] | select(.id == $c) | .name')" from-the-cache
# a changed job (meta.json rewritten) or chain file misses the cache
jC=$(jq -r '.steps[0].job' "$T/state/chains/$cidC.json")
sleep 1; cp -p "$J/$jC/meta.json" "$T/meta.keep"; jq '.profile = "small"' "$T/meta.keep" > "$J/$jC/meta.json"
check "chain cache: a changed job is recomputed" is "$(AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json | jq -r --arg c "$cidC" '.chains[] | select(.id == $c) | .name')" null
sed -i '2s/"name":null/"name":"from-the-cache"/' "$SC/$cidC"
sleep 1; touch "$T/state/chains/$cidC.json"
check "chain cache: a touched chain file is recomputed" is "$(AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json | jq -r --arg c "$cidC" '.chains[] | select(.id == $c) | .name')" null
sed -i '2s/"name":null/"name":"from-the-cache"/' "$SC/$cidC"
sleep 1; echo "FINDINGS: none" > "$J/$jC/result.9.md"
check "chain cache: a new result file is recomputed" is "$(AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json | jq -r --arg c "$cidC" '.chains[] | select(.id == $c) | .name')" null
rm -f "$J/$jC/result.9.md"
# a chain that is still running is never cached
printf 'steps:\n  hold:\n    profile: small\n    run: "sleep 20"\n' > "$T/cache-run.yaml"
cidR=$(ap chain start "$T/cache-run.yaml" 2>/dev/null); sleep 2
AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json > "$T/snapC3.json"
check "chain cache: the running chain is in the snapshot" bash -c "jq -e --arg c '$cidR' 'any(.chains[]; .id == \$c)' '$T/snapC3.json' >/dev/null"
nope "chain cache: a running chain is not cached" test -e "$SC/$cidR"
ap chain stop "$cidR" >/dev/null 2>&1 || true; ap chain delete "$cidR" >/dev/null 2>&1 || true
ap chain delete "$cidC" >/dev/null 2>&1 || true
AGENTPOOL_SNAPSHOT_CACHE="$SC" "$AC" snapshot --json >/dev/null
nope "chain cache: entries of deleted chains are dropped" test -e "$SC/$cidC"
check "collector: passes its own cache dir" grep -qF 'export AGENTPOOL_SNAPSHOT_CACHE=${AGENTPOOL_SNAPSHOT_CACHE-$D/.chain-cache}' "$ROOT/bin/agentpool-dash-collect"
check "nginx: the dash dir is reachable only through the three aliases" is "$(grep -c 'alias /data/' "$DC"):$(grep -cE 'alias /data/(snapshot|policy-result|provider-result)\.json;' "$DC")" 3:3

echo "56. Codex harness (ChatGPT subscription): provision, runs, resume, usage, errors, cap, models, chains, status"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-codex"
nope "codex is off by default: ap start --harness codex refused" bash -c 'echo x | ap start --profile small --harness codex >/dev/null 2>&1'
err=$(echo x | ap start --profile small --harness codex 2>&1 >/dev/null) || true
check "the refusal names CODEX_ENABLED" grep -q "CODEX_ENABLED=on" <<<"$err"
printf 'steps:\n  r:\n    harness: codex\n    brief: look\n' > "$T/codex-off.yaml"
nope "chain check refuses harness codex while it is off" bash -c "ap chain check '$T/codex-off.yaml' >/dev/null 2>&1"
mjOff=$(ap models --json)
check "models --json has no codex target while it is off" is "$(jq -c '[.targets[].key] | index("codex")' <<<"$mjOff")" null
cat >> "$AGENT_POOL_CONFIG" <<'EOF'
CODEX_ENABLED=on
CODEX_SBX_TEMPLATE=docker/sandbox-templates:codex-test
CODEX_SBX_KIT=/opt/agent-pool/kits/codex-pin
CODEX_KIT_ARGS="codex.version=0.177.3"
CODEX_DEFAULT_EFFORT=medium
CODEX_ENV="CODEX_TEST_VAR=1"
EOF
# 2. CODEX_ENV with an OPENAI_* word is refused
cp "$AGENT_POOL_CONFIG" "$T/config.codex-on"
echo 'CODEX_ENV="OPENAI_API_KEY=x"' >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small --harness codex 2>&1 >/dev/null) || true
check "CODEX_ENV with OPENAI_API_KEY refused" grep -q "must not set OPENAI_" <<<"$err"
cp "$T/config.codex-on" "$AGENT_POOL_CONFIG"
# codex exec also takes API-key auth from CODEX_API_KEY; CODEX_HOME would point it at another auth store
for w in CODEX_API_KEY=sk-test CODEX_API_KEY CODEX_HOME=/tmp/cx; do
  echo "CODEX_ENV=\"CODEX_TEST_VAR=1 $w\"" >> "$AGENT_POOL_CONFIG"
  : > "$FAKE_SBX_DIR/calls.log"
  err=$(echo x | ap start --profile small --harness codex 2>&1 >/dev/null) || true
  check "CODEX_ENV with $w refused (ChatGPT login only), nothing provisioned" bash -c "
    grep -q \"must not set .*('\${1%%=*}'): codex jobs run on the ChatGPT login only\" <<<\"\$2\" && ! grep -q ' create ' '$FAKE_SBX_DIR/calls.log'" _ "$w" "$err"
  cp "$T/config.codex-on" "$AGENT_POOL_CONFIG"
done
nope "codex: --effort outside CODEX_EFFORTS refused" bash -c 'echo x | ap start --profile small --harness codex --effort bogus >/dev/null 2>&1'
nope "codex + --provider refused" bash -c 'echo x | ap start --profile small --harness codex --provider nope >/dev/null 2>&1'
nope "codex + --subagents refused" bash -c 'echo x | ap start --profile small --harness codex --subagents >/dev/null 2>&1'

: > "$FAKE_SBX_DIR/calls.log"
idX=$(echo "build feature via codex" | ap start --profile small --harness codex 2>"$T/codex.err")
ap wait "$idX" --timeout 60 >/dev/null
CX="$FAKE_SBX_DIR/ap-$idX/home/agent"
check "codex job done" is "$(st "$idX")" done
check "start report prefixes codex:" grep -q "| codex:default/medium |" "$T/codex.err"
check "provision: global --no-input, agent codex last" grep -qE "^sbx --no-input create --name ap-$idX .* codex$" "$FAKE_SBX_DIR/calls.log"
check "provision: -t, --kit, --kit-arg, CODEX_ENV; no --env-file, no OPENAI_" bash -c "
  ca=\$(cat '$FAKE_SBX_DIR/ap-$idX/create-args')
  grep -q -- '-t docker/sandbox-templates:codex-test' <<<\"\$ca\" &&
  grep -q -- '--kit /opt/agent-pool/kits/codex-pin' <<<\"\$ca\" &&
  grep -q -- '--kit-arg codex.version=0.177.3' <<<\"\$ca\" &&
  grep -q -- '-e CODEX_TEST_VAR=1' <<<\"\$ca\" &&
  grep -q -- '-e GH_TOKEN=proxy-managed' <<<\"\$ca\" &&
  ! grep -q -- '--env-file' <<<\"\$ca\" && ! grep -q OPENAI_ <<<\"\$ca\"
"
check "fresh run: the flags in order, prompt on stdin ('-')" is "$(grep '^exec ' "$CX/codex-args" | head -1)" \
  "exec --json --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check -C $CX/workspace/repo -c check_for_update_on_startup=false -o $CX/job/last-message.md -c model_reasoning_effort=medium -"
check "the prompt starts with the rendered instructions, then the brief" bash -c "
  [[ \$(head -1 '$CX/codex-stdin') == \"\$(head -1 '$ROOT/worker/instructions.md')\" ]] &&
  grep -q 'Job ID: $idX' '$CX/codex-stdin' && grep -q 'build feature via codex' '$CX/codex-stdin'"
check "usage: input 600 (minus cached), cache_read 400, output 200, reasoning 50, turns 1" is \
  "$(mf "$idX" '.run_log[0].usage | "\(.input) \(.cache_read) \(.cache_write) \(.output) \(.reasoning) \(.turns)"')" "600 400 0 200 50 1"
check "subscription: no cost without CODEX_PRICES" is "$(mf "$idX" '.run_log[0].usage.cost_usd')" null
check "session_id = thread id th-1" is "$(mf "$idX" .session_id)" th-1
check "model_used from the rollout file (codex's default)" is "$(mf "$idX" .model_used)" gpt-6.2-sol
check "effort_used recorded" is "$(mf "$idX" .effort_used)" medium
check "no error code on a good run" is "$(mf "$idX" '.run_log[0].error_code')" null
check "ap logs renders codex events" bash -c "
  lg=\$(ap logs '$idX')
  grep -q '^\[init\] harness=codex session=th-1' <<<\"\$lg\" &&
  grep -q \"^\[tool\] \\\$ bash -lc 'make test' (exit 0)\" <<<\"\$lg\" &&
  grep -q '^\[edit\] codex-work.txt' <<<\"\$lg\" &&
  grep -q '^\[say\] working on it' <<<\"\$lg\" &&
  grep -q '^\[end\] turn completed in=1000 cached=400 out=200' <<<\"\$lg\""
check "ap list / result show codex:" bash -c "grep -q 'codex:gpt-6.2-sol/medium' <<<\"\$(ap list)\" && grep -q '^model: codex: gpt-6.2-sol' <<<\"\$(ap result '$idX')\""
check "result --json has harness=codex" is "$(ap result "$idX" --json | jq -r .harness)" codex
# 9. the model list: fetched on the first run, timeout 15, hidden models dropped
CM="$T/state/codex-models.json"
check "codex-models.json written on the first run" jqq '.fetched_at > 0 and .source == "remote-or-bundled"' "$CM"
check "the refresh runs 'timeout 15 codex debug models' in the VM" grep -q "^sbx exec ap-$idX timeout 15 codex debug models$" "$FAKE_SBX_DIR/calls.log"
check "hidden models dropped, ordered by priority, efforts kept" is \
  "$(jq -c '[(.models | length), .models[0].name, .models[1].name, (.models | any(.name | startswith("example-hidden"))), (.models[] | select(.name == "gpt-5.5") | .efforts | join(" "))]' "$CM")" \
  '[11,"gpt-6.2-sol","gpt-6.2-astra",false,"low medium high xhigh"]'
cxFetched=$(jq .fetched_at "$CM")
# The model's own effort levels (cached list) narrow CODEX_EFFORTS: gpt-5.5 stops at xhigh
err=$(echo x | ap start --profile small --harness codex --model gpt-5.5 --effort max 2>&1 >/dev/null) || true
check "codex: an effort the model doesn't list is refused, naming its levels" grep -q "codex model gpt-5.5 does not support effort 'max' (it supports: low medium high xhigh)" <<<"$err"
nope "codex followup: an effort the model doesn't list is refused" bash -c "echo x | ap followup $idX --model gpt-5.5 --effort ultra >/dev/null 2>&1"
printf 'steps:\n  a:\n    harness: codex\n    model: gpt-5.5\n    effort: ultra\n    brief: x\n' > "$T/codex-eff2.yaml"
nope "chain check: an effort the step's codex model doesn't list" bash -c "ap chain check '$T/codex-eff2.yaml' >/dev/null 2>&1"
# A followup step's effort is checked against the root job's model, as chain start does.
printf 'steps:\n  a:\n    harness: codex\n    model: gpt-5.5\n    brief: x\n  b:\n    followup_of: a\n    after: a\n    effort: max\n    message: y\n' > "$T/codex-fueff.yaml"
out=$(ap chain check "$T/codex-fueff.yaml" 2>&1) && rc=0 || rc=$?
check "chain check: a followup step's effort is checked against the root step's codex model" bash -c "
  [[ \$1 != 0 ]] && grep -q \"step b: codex model gpt-5.5 does not support effort 'max'\" <<<\"\$2\"" _ "$rc" "$out"
sed -i 's/effort: max/effort: xhigh/' "$T/codex-fueff.yaml"
check "chain check: a followup effort the root's codex model lists passes" bash -c "ap chain check '$T/codex-fueff.yaml' >/dev/null 2>&1"
# 5. followup resumes the thread, every flag before 'resume'
echo "warm follow" | ap followup "$idX" --effort ultra >/dev/null 2>&1
ap wait "$idX" --timeout 60 >/dev/null
check "followup: flags first, then 'resume th-1 -'" matches "$(grep '^exec ' "$CX/codex-args" | tail -1)" \
  "^exec --json .* -C $CX/workspace/repo .* -c model_reasoning_effort=ultra resume th-1 -$"
check "followup keeps the thread" is "$(mf "$idX" .session_id)" th-1
check "followup usage counts only this turn (codex reports the thread's running total)" is \
  "$(mf "$idX" '.run_log[1].usage | "\(.input) \(.cache_read) \(.output) \(.reasoning)"')" "600 400 200 50"
check "the thread's total is kept as the next base" is "$(mf "$idX" '"\(.codex_usage_last.thread) \(.codex_usage_last.usage.input_tokens)"')" "th-1 2000"
check "followup prompt asks for a fresh result.md" grep -q "This is run 2 of this job" "$CX/codex-stdin"
check "no model list refresh on a followup" is "$(grep -c 'debug models' "$CX/codex-args")" 1
nope "followup cannot switch harness" bash -c "echo x | ap followup $idX --harness claude >/dev/null 2>&1"
echo "resume broken" | FAKE_CODEX_RESUME_FAIL=1 ap followup "$idX" >/dev/null 2>&1
ap wait "$idX" --timeout 60 >/dev/null
check "failed resume falls back to a fresh run with the previous result.md" bash -c "
  [[ \$(grep '^exec ' '$CX/codex-args' | tail -2 | head -1) == *'resume th-1 -' ]] &&
  [[ \$(grep '^exec ' '$CX/codex-args' | tail -1) != *resume* ]] &&
  grep -q 'started as a fresh conversation in the same sandbox' '$CX/codex-stdin' &&
  grep -q \"previous run's result.md\" '$CX/codex-stdin' && grep -q 'resume broken' '$CX/codex-stdin'"
check "fallback run done, new thread, marked" is "$(mf "$idX" '"\(.status) \(.session_id) \(.run_log[-1].resume_failed) \(.run_log[-1].usage.turns)"')" "done th-2 true 1"
check "a new thread's usage starts from zero" is "$(mf "$idX" '.run_log[-1].usage.input')" 600
echo "fresh follow" | ap followup "$idX" --fresh >/dev/null 2>&1
ap wait "$idX" --timeout 60 >/dev/null
check "followup --fresh starts a new thread with instructions" bash -c "
  [[ \$(grep '^exec ' '$CX/codex-args' | tail -1) != *resume* ]] && grep -q 'Job ID: $idX' '$CX/codex-stdin' && [[ '$(mf "$idX" .session_id)' == th-3 ]]"
# 4. prices; 6. uncommitted work gets exactly one wrap-up turn
echo 'CODEX_PRICES="gpt-6.2-sol=1.0,8.0,0,0.1"' >> "$AGENT_POOL_CONFIG"
idXD=$(echo "dirty work" | FAKE_CODEX_DIRTY=1 ap start --profile small --harness codex 2>/dev/null)
ap wait "$idXD" --timeout 60 >/dev/null
XD="$FAKE_SBX_DIR/ap-$idXD/home/agent"
check "uncommitted changes: exactly one wrap-up resume turn" is "$(grep -c '^exec .* resume th-1 -$' "$XD/codex-args")" 1
check "the wrap-up turn committed the leftover file" bash -c "[[ '$(mf "$idXD" '.run_log[0].wrapup')' == true ]] && git ls-remote --exit-code origin 'agent/$idXD' >/dev/null && [[ -z \$(git -C '$XD/workspace/repo' status --porcelain) ]]"
check "cost from CODEX_PRICES (both turns)" is "$(mf "$idXD" '.run_log[0].usage.cost_usd')" 0.0045
check "the wrap-up turn counts only itself (not the main turn again)" is "$(mf "$idXD" '.run_log[0].usage | "\(.input) \(.output) \(.turns)"')" "1200 400 2"
# An effort the model doesn't list (here the default effort) runs with the model's own default
echo 'CODEX_DEFAULT_EFFORT=max' >> "$AGENT_POOL_CONFIG"
idXE=$(echo "effort fallback" | ap start --profile small --harness codex --model gpt-5.5 2>/dev/null); ap wait "$idXE" --timeout 60 >/dev/null || true
check "run time: an effort the model doesn't list falls back to the model's default" bash -c "
  [[ \$1 == medium ]] && grep -q 'does not support effort' <<<\"\$2\" &&
  grep '^exec ' '$FAKE_SBX_DIR/ap-$idXE/home/agent/codex-args' | grep -q -- '-c model_reasoning_effort=medium'" _ "$(mf "$idXE" .effort_used)" "$(mf "$idXE" .effort_note)"
# WRAPUP_SECS=0: no wrap-up turn, not even for uncommitted changes
echo 'WRAPUP_SECS=0' >> "$AGENT_POOL_CONFIG"
idXW=$(echo "dirty, no wrap-up" | FAKE_CODEX_DIRTY=1 ap start --profile small --harness codex 2>/dev/null); ap wait "$idXW" --timeout 60 >/dev/null || true
check "WRAPUP_SECS=0: no wrap-up turn for uncommitted changes" is "$(grep -c ' resume ' "$FAKE_SBX_DIR/ap-$idXW/home/agent/codex-args"):$(mf "$idXW" '.run_log[0].wrapup')" "0:null"
check "model list not fetched again within CODEX_MODELS_CACHE_HOURS" is "$(jq .fetched_at "$CM")" "$cxFetched"
# A run killed at its time limit has no turn.completed: its usage comes from the rollout file's
# last token_count, and the thread total moves on, so the next resume is billed only its own turn.
echo 'JOB_MIN_TIMEOUT_SECS=2' >> "$AGENT_POOL_CONFIG"
idXK=$(echo "SLEEP=120 killed" | ap start --profile small --harness codex --timeout 5 2>/dev/null); ap wait "$idXK" --timeout 150 >/dev/null || true
check "codex run killed at its limit: usage from the rollout file" is \
  "$(mf "$idXK" '.run_log[0] | "\(.status) \(.usage.input) \(.usage.output) \(.usage.cache_read) \(.usage.source)"')" \
  "timed_out 600 200 400 stream (partial: usage from the rollout file)"
check "killed run: the thread total moves on" is "$(mf "$idXK" '"\(.codex_usage_last.thread) \(.codex_usage_last.usage.input_tokens)"')" "$(mf "$idXK" .session_id) 1000"
echo "finish it" | ap followup "$idXK" --timeout 60 >/dev/null; ap wait "$idXK" --timeout 90 >/dev/null || true
check "the followup after a killed run is billed only its own turn" is "$(mf "$idXK" '"\(.status) \(.run_log[1].usage.input) \(.run_log[1].usage.output) \(.tokens_total.input)"')" "done 600 200 1200"
cp "$T/config.codex-on" "$AGENT_POOL_CONFIG"
# 7. error codes
idEA=$(echo "auth" | FAKE_CODEX_FAIL=auth ap start --profile small --harness codex 2>/dev/null); ap wait "$idEA" --timeout 60 >/dev/null || true
check "auth failure -> codex_login_required" is "$(mf "$idEA" '"\(.status) \(.run_log[0].error_code)"')" "failed codex_login_required"
check "the job error names the code" matches "$(mf "$idEA" .error)" '^codex_login_required: .*token'
check "a rejected login holds codex starts for 30 minutes (reason login)" jqq --argjson n "$(date +%s)" --arg j "$idEA" \
  '.reason == "login" and .job == $j and .until > $n + 1700 and .until <= $n + 1800' "$T/state/codex-hold.json"
idEL=$(echo "after a dead login" | ap start --profile small --harness codex 2>/dev/null); sleep 2
check "the next codex job waits: 'codex login expired, re-login needed'" matches "$(st "$idEL"):$(mf "$idEL" .waiting_for)" \
  '^queued:codex login expired, re-login needed \(held until [0-9]{2}:[0-9]{2} UTC\)$'
nope "the waiting codex job was not provisioned" test -d "$FAKE_SBX_DIR/ap-$idEL"
check "codex status names the login hold" grep -q 'held: codex starts wait until .*login rejected' <<<"$("$AC" codex status)"
check "codex status --json: held_kind login, held_by the job" is "$("$AC" codex status --json | jq -r '"\(.held_kind) \(.held_by)"')" "login $idEA"
nope "codex hold clear is admin-only" bash -c "AGENT_POOL_OWNER=laptop '$AC' codex hold clear >/dev/null 2>&1"
nope "ssh gate rejects codex hold clear" gate "agentctl codex hold clear"
check "codex hold clear lifts the hold" bash -c "'$AC' codex hold clear | grep -q 'codex hold cleared' && [[ ! -e '$T/state/codex-hold.json' ]]"
ap wait "$idEL" --timeout 60 >/dev/null || true
check "the held codex job runs once the login hold is cleared" is "$(st "$idEL")" done
idEF=$(echo "replay" | FAKE_CODEX_REPLAY="$ROOT/tests/fixtures/codex/exec-auth-expired.jsonl" ap start --profile small --harness codex 2>/dev/null)
ap wait "$idEF" --timeout 60 >/dev/null || true
check "replayed real exec-auth-expired.jsonl -> codex_login_required" is "$(mf "$idEF" '"\(.status) \(.run_log[0].error_code) \(.session_id)"')" "failed codex_login_required 00000000-0000-4000-8000-0000000000e1"
rm -f "$T/state/codex-hold.json"
# The real two-turn capture (turn 1, then a resume of the same thread): turn.completed carries the
# thread's running total, so the second run is billed only its own delta.
head -4 "$ROOT/tests/fixtures/codex/two-turn.jsonl" > "$T/two-turn-1.jsonl"; tail -n +5 "$ROOT/tests/fixtures/codex/two-turn.jsonl" > "$T/two-turn-2.jsonl"
idT2=$(echo "turn one" | FAKE_CODEX_REPLAY="$T/two-turn-1.jsonl" FAKE_CODEX_REPLAY_RC=0 ap start --profile small --harness codex 2>/dev/null)
ap wait "$idT2" --timeout 60 >/dev/null || true
echo "turn two" | FAKE_CODEX_REPLAY="$T/two-turn-2.jsonl" FAKE_CODEX_REPLAY_RC=0 ap followup "$idT2" >/dev/null 2>&1
ap wait "$idT2" --timeout 60 >/dev/null || true
check "replayed two-turn.jsonl: the second run resumed the captured thread" grep -q "resume 00000000-0000-4000-8000-0000000000e2 -$" "$FAKE_SBX_DIR/ap-$idT2/home/agent/codex-args"
check "replayed two-turn.jsonl: run 1 is billed the first turn's total" is "$(mf "$idT2" '.run_log[0].usage | "\(.input + .cache_read) \(.cache_read) \(.output)"')" "13212 7552 5"
check "replayed two-turn.jsonl: run 2 is billed only its delta" is "$(mf "$idT2" '.run_log[1].usage | "\(.input + .cache_read) \(.cache_read) \(.output) \(.turns)"')" \
  "$((26443 - 13212)) $((20736 - 7552)) $((11 - 5)) 1"
ap delete "$idT2" >/dev/null 2>&1 || true
rm -f "$T/state/codex-hold.json"
idEW=$(echo "warn" | FAKE_CODEX_WARN=1 ap start --profile small --harness codex 2>/dev/null); ap wait "$idEW" --timeout 60 >/dev/null || true
check "Reconnecting retries and item warnings before turn.completed are not errors" is "$(mf "$idEW" '"\(.status) \(.run_log[0].error_code) \(.error)"')" "done null null"
check "logs show the warning" grep -q '^\[warn\] This session was recorded' <<<"$(ap logs "$idEW")"
idET=$(echo "turn" | FAKE_CODEX_FAIL=turn ap start --profile small --harness codex 2>/dev/null); ap wait "$idET" --timeout 60 >/dev/null || true
check "generic turn failure -> codex_failed" is "$(mf "$idET" '"\(.status) \(.run_log[0].error_code)"')" "failed codex_failed"
idER=$(echo "rate" | FAKE_CODEX_FAIL=rate ap start --profile small --harness codex 2>/dev/null); ap wait "$idER" --timeout 60 >/dev/null || true
check "usage limit -> codex_rate_limited" is "$(mf "$idER" '"\(.status) \(.run_log[0].error_code)"')" "failed codex_rate_limited"
check "usage limit holds codex starts for 30 minutes" jqq --argjson n "$(date +%s)" '.until > $n + 1700 and .until <= $n + 1800' "$T/state/codex-hold.json"
idEH=$(echo "held" | ap start --profile small --harness codex 2>/dev/null); sleep 2
check "a new codex job waits: 'codex limit reached until'" matches "$(st "$idEH"):$(mf "$idEH" .waiting_for)" '^queued:codex limit reached until [0-9]{2}:[0-9]{2} UTC$'
idEC=$(echo "claude not held" | ap start --profile small 2>/dev/null); ap wait "$idEC" --timeout 60 >/dev/null
check "a claude job is not held by the codex hold" is "$(st "$idEC")" done
nope "a claude job refuses --effort ultra (not in EFFORTS)" bash -c "echo x | ap followup $idEC --effort ultra >/dev/null 2>&1"
check "codex status shows the hold and the last error" grep -q "codex_rate_limited" <<<"$(ap codex)"
rm -f "$T/state/codex-hold.json"
ap wait "$idEH" --timeout 60 >/dev/null
check "the held job runs once the hold is gone" is "$(st "$idEH")" done
idER2=$(echo "rate2" | FAKE_CODEX_FAIL=rate FAKE_CODEX_RATE_MSG="You've hit your usage limit. Upgrade to Pro or try again in 2 hours 5 minutes." ap start --profile small --harness codex 2>/dev/null)
ap wait "$idER2" --timeout 60 >/dev/null || true
check "usage limit naming 'try again in 2 hours 5 minutes' holds until then" jqq --argjson n "$(date +%s)" '.until > $n + 7400 and .until <= $n + 7500 and (.source | test("reset time"))' "$T/state/codex-hold.json"
nRuns=$(mf "$idX" '.run_log | length')
echo "script while held" | ap followup "$idX" --run true >/dev/null 2>&1; sleep 2
check "a script followup of a codex job is held too (its VM reaches the plan)" matches "$(st "$idX"):$(mf "$idX" .waiting_for)" '^queued:codex limit reached until '
rm -f "$T/state/codex-hold.json"
ap wait "$idX" --timeout 60 >/dev/null || true
check "and runs once the hold is gone" is "$(mf "$idX" '"\(.status) \(.run_log | length)"')" "done $((nRuns + 1))"
# The reset time comes from VM output: a long one is capped at 5 hours.
idER3=$(echo "rate3" | FAKE_CODEX_FAIL=rate FAKE_CODEX_RATE_MSG="You have hit your usage limit. Try again in 7 days." ap start --profile small --harness codex 2>/dev/null)
ap wait "$idER3" --timeout 60 >/dev/null || true
check "a reset time over 5 hours is capped at 5 hours" jqq --argjson n "$(date +%s)" '.reason == "limit" and .until > $n + 17900 and .until <= $n + 18000' "$T/state/codex-hold.json"
rm -f "$T/state/codex-hold.json"
# 8. CODEX_MAX_JOBS=1 (default): a second codex job queues; claude and agy caps unchanged
idC1=$(echo "SLEEP=4 codex cap 1" | ap start --profile small --harness codex 2>/dev/null)
wait_status "$idC1" running
idC2=$(echo "codex cap 2" | ap start --profile small --harness codex 2>"$T/c2.err")
sleep 2
check "2nd codex job queued: harness limit (codex: max 1 concurrent)" is "$(st "$idC2"):$(mf "$idC2" .waiting_for)" "queued:harness limit (codex: max 1 concurrent)"
check "start report explains the codex cap" grep -q "starts when a running codex job finishes (CODEX_MAX_JOBS=1)" "$T/c2.err"
idCC=$(echo "claude beside codex" | ap start --profile small 2>/dev/null); ap wait "$idCC" --timeout 60 >/dev/null
check "a claude job alongside is not held" is "$(st "$idCC")" done
ap wait "$idC2" --timeout 60 >/dev/null
check "2nd codex job ran after the 1st" is "$(st "$idC2")" done
# 11. capacity and snapshot
check "capacity --json: harnesses.codex" is "$("$AC" capacity --json | jq -c '.harnesses.codex | [.enabled, .max, .running]')" '[true,1,0]'
check "capacity text shows codex" grep -q "^codex: enabled (ChatGPT login" <<<"$(ap capacity)"
"$AC" snapshot --json > "$T/snapX.json"
check "snapshot: .codex block (no secret calls)" is "$(jq -c '.codex | [.enabled, .login, .credential_type, .models_count, (.list_fetched_at > 0), .last_error.code]' "$T/snapX.json")" '[true,"unknown","unknown",11,true,"codex_rate_limited"]'
check "snapshot: codex job has harness codex, history groups it as codex" bash -c "
  jq -e --arg id '$idX' '.jobs[] | select(.id == \$id) | .harness == \"codex\"' '$T/snapX.json' >/dev/null &&
  jq -e '.history.insights.by_model | any(.provider == \"codex\")' '$T/snapX.json' >/dev/null"
nope "snapshot: no secret fields" grep -qE 'oauth configured|OPENAI_API_KEY|proxy-managed' "$T/snapX.json"
check "snapshot: the codex target is on the Models data" jqq '.models.targets | any(.key == "codex" and .label == "Codex (ChatGPT subscription)" and .start == "--harness codex")' "$T/snapX.json"
# 9. models, policy, bound list, bundled fallback
mj=$(ap models --json)
check "models --json: codex target with live entries" is "$(jq -c '.targets[] | select(.key == "codex") | [.enabled, .unlisted, ([.catalog[] | select(.source == "live")] | length)]' <<<"$mj")" '[true,"allow",11]'
check "models --json: codex_list_fetched_at" is "$(jq .codex_list_fetched_at <<<"$mj")" "$cxFetched"
cxRev=$(find "$T/state/model-policy.revs" -maxdepth 1 -name 'rev-*.json' -printf '%f\n' 2>/dev/null | sed 's/^rev-//; s/\.json$//' | sort -n | tail -1) || cxRev=0
jq -n '{schema: 1, targets: {codex: {order: ["gpt-6.1-sol"], blocked: ["gpt-5.5"]}}}' | "$AC" models set --stdin --base-rev "${cxRev:-0}" >/dev/null
check "a policy with a codex key validates" is "$(jq -c '.targets.codex.order' "$T/state/model-policy.json")" '["gpt-6.1-sol"]'
nope "a codex model the policy blocks is refused" bash -c 'echo x | ap start --profile small --harness codex --model gpt-5.5 >/dev/null 2>&1'
idXP=$(echo "policy default" | ap start --profile small --harness codex 2>"$T/cxp.err"); ap wait "$idXP" --timeout 60 >/dev/null
check "the policy's first codex model is the default, passed as -m" bash -c "
  grep -q '| codex:gpt-6.1-sol/medium |' '$T/cxp.err' && grep '^exec ' '$FAKE_SBX_DIR/ap-$idXP/home/agent/codex-args' | grep -q -- '-m gpt-6.1-sol' &&
  [[ '$(mf "$idXP" .model_used)' == gpt-6.1-sol ]]"
rm -f "$T/state/model-policy.json"
echo 'CODEX_MODELS="gpt-6.2-sol gpt-5.5"' >> "$AGENT_POOL_CONFIG"
nope "--model outside a bound CODEX_MODELS refused" bash -c 'echo x | ap start --profile small --harness codex --model gpt-6-luna >/dev/null 2>&1'
cp "$T/config.codex-on" "$AGENT_POOL_CONFIG"
jq '.fetched_at = 0' "$CM" > "$CM.t" && mv "$CM.t" "$CM"
idXB=$(echo "bundled" | FAKE_CODEX_MODELS_FAIL=1 ap start --profile small --harness codex 2>/dev/null); ap wait "$idXB" --timeout 60 >/dev/null
check "remote refresh fails: falls back to --bundled (source bundled)" bash -c "
  jq -e '.source == \"bundled\" and .fetched_at > 0 and (.models | length) == 11' '$CM' >/dev/null &&
  grep -q '^sbx exec ap-$idXB timeout 5 codex debug models --bundled$' '$FAKE_SBX_DIR/calls.log'"
# 10. chains
cat > "$T/codex-chain.yaml" <<'EOF'
name: codexchain
steps:
  build:
    profile: small
    harness: codex
    effort: high
    brief: build it with codex
  fix:
    followup_of: build
    after: build
    message: polish it
EOF
check "chain check: codex step and its followup show codex:" bash -c "
  chk=\$(ap chain check '$T/codex-chain.yaml' 2>&1)
  grep -q '^build | new job | .* | codex:default/high' <<<\"\$chk\" && grep -q '^fix | followup of build | .* | codex:default/medium' <<<\"\$chk\""
cidCX=$(ap chain start "$T/codex-chain.yaml" 2>/dev/null)
ap chain wait "$cidCX" --timeout 90 >/dev/null || true
check "codex chain finished; report shows codex:" bash -c "grep -q '^fix .* done' <<<\"\$(ap chain status '$cidCX')\" && grep -q 'codex:' <<<\"\$(ap chain report '$cidCX')\""
printf 'steps:\n  a:\n    harness: codex\n    brief: x\n  b:\n    followup_of: a\n    after: a\n    harness: codex\n    message: y\n' > "$T/codex-fu.yaml"
nope "a followup step may not set harness" bash -c "ap chain check '$T/codex-fu.yaml' >/dev/null 2>&1"
printf 'steps:\n  a:\n    harness: codex\n    effort: bogus\n    brief: x\n' > "$T/codex-eff.yaml"
nope "chain check: codex effort outside CODEX_EFFORTS" bash -c "ap chain check '$T/codex-eff.yaml' >/dev/null 2>&1"
cidCS=$(ap chain start "$T/xset.yaml" 2>/dev/null)
check "chain set --harness codex on a waiting step" grep -q "codex:" <<<"$(ap chain set "$cidCS" target --harness codex)"
check "and the step's job is codex now" is "$(jq -r '.harness' "$J/$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidCS.json")/meta.json")" codex
ap chain stop "$cidCS" >/dev/null 2>&1 || true; ap chain delete "$cidCS" >/dev/null 2>&1 || true
printf 'steps:\n  hold:\n    profile: small\n    run: "sleep 30"\n  target:\n    after: hold\n    profile: small\n    harness: codex\n    effort: ultra\n    brief: waiting step\n' > "$T/xset-cx.yaml"
cidCE=$(ap chain start "$T/xset-cx.yaml" 2>/dev/null)
out=$(ap chain set "$cidCE" target --harness claude 2>&1) || true
check "chain set --harness claude drops a codex-only effort (ultra) with a note" bash -c "
  grep -q 'effort ultra dropped' <<<\"\$1\" &&
  [[ \$(jq -r '.effort' '$J/$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidCE.json")/meta.json') == null ]]" _ "$out"
nope "chain set --effort ultra refused for a claude step" bash -c "ap chain set '$cidCE' target --effort ultra >/dev/null 2>&1"
ap chain stop "$cidCE" >/dev/null 2>&1 || true; ap chain delete "$cidCE" >/dev/null 2>&1 || true
# Its queued followup steps too: a codex-only effort (ultra) must never reach claude --effort.
printf 'steps:\n  hold:\n    profile: small\n    run: "sleep 30"\n  target:\n    after: hold\n    profile: small\n    harness: codex\n    model: gpt-6.2-sol\n    brief: waiting step\n  tfu:\n    followup_of: target\n    after: target\n    effort: ultra\n    message: more\n  tfk:\n    followup_of: target\n    after: tfu\n    effort: high\n    message: keep\n' > "$T/xset-cxfu.yaml"
cidCF=$(ap chain start "$T/xset-cxfu.yaml" 2>/dev/null)
jCF=$(jq -r '.steps[] | select(.name == "target") | .job' "$T/state/chains/$cidCF.json")
check "chain start queued the followup steps with their efforts" is "$(jq -c '[.followup_queue[].effort]' "$J/$jCF/meta.json")" '["ultra","high"]'
out=$(ap chain set "$cidCF" target --harness claude 2>&1) || true
check "chain set --harness claude drops a queued followup step's codex-only effort, keeps a valid one" bash -c "
  grep -q 'tfu: effort ultra dropped' <<<\"\$1\" && ! grep -q 'tfk: effort' <<<\"\$1\" &&
  [[ \$(jq -c '[.followup_queue[].effort]' '$J/$jCF/meta.json') == '[null,\"high\"]' ]]" _ "$out"
ap chain stop "$cidCF" >/dev/null 2>&1 || true; ap chain delete "$cidCF" >/dev/null 2>&1 || true
ap chain delete "$cidCX" >/dev/null 2>&1 || true
# 12. codex status, credential type, admin-only parts, ssh gate
check "codex status: oauth, no WARN" bash -c "out=\$(FAKE_SBX_OPENAI=oauth '$AC' codex status); grep -q '^credential: oauth' <<<\"\$out\" && ! grep -q WARN <<<\"\$out\""
check "codex status: API key -> WARN" bash -c "FAKE_SBX_OPENAI=apikey '$AC' codex status | grep -q '^WARN: the global openai credential is an API key'"
check "codex status: no login -> WARN" bash -c "'$AC' codex status | grep -q '^WARN: no openai login stored'"
check "codex status --json" is "$(FAKE_SBX_OPENAI=oauth "$AC" codex status --json | jq -c '[.enabled, .credential_type, .warnings]')" '[true,"oauth",[]]'
# Custom secrets are in .custom_secrets (targets, no name); wildcards and ports match; only hosts are shown
printf 'chatgpt.com agentpool-cx-clash\n*.openai.com:443 agentpool-cx-wild\n' >> "$FAKE_SBX_DIR/secrets"
check "codex status: custom secrets on login hosts -> WARN naming hosts, never placeholders" bash -c "
  out=\$(FAKE_SBX_OPENAI=oauth '$AC' codex status)
  grep -q '^WARN: a custom secret is aimed at codex login host(s): .*chatgpt.com' <<<\"\$out\" &&
  grep -q 'auth.openai.com' <<<\"\$out\" && grep -q 'api.openai.com' <<<\"\$out\" && ! grep -q 'agentpool-cx' <<<\"\$out\""
sed -i '/agentpool-cx-/d' "$FAKE_SBX_DIR/secrets"
check "codex status --smoke: a scratch VM, one real request, removed again" bash -c "
  out=\$(FAKE_SBX_OPENAI=oauth '$AC' codex status --smoke); grep -q 'login: ok (oauth)' <<<\"\$out\" &&
  ! compgen -G '$FAKE_SBX_DIR/ap-codex-smoke-*' >/dev/null && grep -q '^sbx --no-input create --name ap-codex-smoke-' '$FAKE_SBX_DIR/calls.log'"
check "codex status --smoke reports a dead login" bash -c "FAKE_CODEX_FAIL=auth FAKE_SBX_OPENAI=oauth '$AC' codex status --smoke | grep -q 'login: codex_login_required'"
# After a re-login, a passing smoke test lifts the login hold at once (a failing one keeps it).
jq -n --argjson u "$(( $(date +%s) + 1800 ))" '{until: $u, reason: "login", job: "j-x", set_at: 0, source: "test"}' > "$T/state/codex-hold.json"
FAKE_CODEX_FAIL=auth FAKE_SBX_OPENAI=oauth "$AC" codex status --smoke >/dev/null 2>&1 || true
check "a failing smoke test keeps the login hold" test -f "$T/state/codex-hold.json"
FAKE_SBX_OPENAI=oauth "$AC" codex status --smoke >/dev/null 2>&1 || true
nope "a passing smoke test lifts the login hold" test -e "$T/state/codex-hold.json"
nope "codex allow-hosts refused for remote callers" bash -c "AGENT_POOL_OWNER=laptop '$AC' codex allow-hosts >/dev/null 2>&1"
nope "codex status --smoke refused for remote callers" bash -c "AGENT_POOL_OWNER=laptop '$AC' codex status --smoke >/dev/null 2>&1"
check "ssh gate allows codex status" gate "agentctl codex status"
check "ssh gate allows codex status --json" gate "agentctl codex status --json"
nope "ssh gate rejects codex status --smoke" gate "agentctl codex status --smoke"
nope "ssh gate rejects codex allow-hosts" gate "agentctl codex allow-hosts"
check "ap codex runs remote codex status" grep -q "^codex: enabled=on" <<<"$(ap codex)"
"$AC" codex allow-hosts >/dev/null
check "codex allow-hosts allows the login hosts (repair tool)" bash -c "grep -q 'allow network chatgpt.com' '$FAKE_SBX_DIR/policy' && grep -q 'allow network auth.openai.com' '$FAKE_SBX_DIR/policy'"
check "codex login-help names the runbook and the API-key rule" bash -c "'$AC' codex login-help | grep -q 'sbx secret set openai --oauth' && '$AC' codex login-help | grep -q 'Never store an OpenAI API key'"
# 1b. switched off after the job was queued: fails instead of running; followups refused
idCH=$(ap start --profile small --run "sleep 4" 2>/dev/null)
idCO=$(echo "queued codex" | ap start --profile small --harness codex --after "$idCH" 2>/dev/null) || true
printf 'CODEX_ENABLED=off\n' >> "$AGENT_POOL_CONFIG"
ap wait "$idCO" --timeout 60 >/dev/null 2>&1 || true
check "codex work queued before codex was switched off fails, says why, never ran" is \
  "$(mf "$idCO" '"\(.status)|\(.error)|\(.run_log | length)"')" "failed|harness codex is disabled on this server (CODEX_ENABLED=off)|0"
err=$(echo "more" | ap followup "$idX" 2>&1 >/dev/null) || true
check "CODEX_ENABLED=off refuses followups of codex jobs" grep -q "harness 'codex' is disabled" <<<"$err"
err=$(echo "script" | ap followup "$idX" --run "true" 2>&1 >/dev/null) || true
check "CODEX_ENABLED=off refuses script followups of codex jobs too (the VM reaches the plan)" grep -q "harness 'codex' is disabled" <<<"$err"
for j in "$idX" "$idXD" "$idXK" "$idEL" "$idER3" "$idEA" "$idEF" "$idEW" "$idET" "$idER" "$idEH" "$idEC" "$idC1" "$idC2" "$idCC" "$idXP" "$idXB" "$idCH" "$idCO"; do ap delete "$j" >/dev/null 2>&1 || true; done
rm -f "$CM" "$T/state/codex-hold.json"
cp "$T/config.before-codex" "$AGENT_POOL_CONFIG"

echo "57. short descriptions for jobs and flows (dashboard)"
cd "$T/proj"
long=$(printf 'x%.0s' $(seq 1 200))
idD1=$(echo "Do it" | ap start --profile small --desc "$(printf 'Fix the\tparser:\nnow \001 please  %s' "$long")" 2>"$T/d1.err")
d1=$(mf "$idD1" .description)
check "ap start --desc (sent as b64 through the ssh gate): control chars/newlines -> spaces, collapsed" matches "$d1" '^Fix the parser: now please x+…$'
check "the description is capped at 140 characters" is "$(jq -rn --arg d "$d1" '$d | length')" 140
check "a given description: description_auto false" is "$(mf "$idD1" .description_auto)" false
nope "no 'no --desc' note when one is given" grep -q "no --desc given" "$T/d1.err"
idD2=$(printf '\n  \n## > Add the *thing* to the parser\nmore text\n' | ap start --profile small 2>"$T/d2.err")
check "without --desc: the brief's first line, without leading #, >, spaces" is "$(mf "$idD2" .description)" "Add the *thing* to the parser"
check "a derived description: description_auto true" is "$(mf "$idD2" .description_auto)" true
check "ap start without --desc prints one note" is "$(grep -c "ap: note: no --desc given; the dashboard shows the brief's first line instead" "$T/d2.err")" 1
idD4=$(printf '```bash\n\n- %s\n' "$long" | "$AC" start --repo test/proj --base main --profile small --brief - 2>/dev/null)
check "fallback skips code fences and caps at 100 characters" is "$(mf "$idD4" '"\(.description | test("^x+…$")) \(.description | length)"')" "true 100"
idD3=$(ap start --profile small --run "echo hi;   ls -la $long" 2>/dev/null)
check "a script job: 'script: ' and the command's first 80 characters" is "$(mf "$idD3" .description)" "script: $(printf 'echo hi; ls -la %s' "$long" | cut -c1-80)"
nope "bad --desc-b64 refused" bash -c "echo x | '$AC' start --repo test/proj --profile small --brief - --desc-b64 '%%%' >/dev/null 2>&1"
for j in "$idD1" "$idD2" "$idD3" "$idD4"; do ap wait "$j" --timeout 60 >/dev/null || true; done
for char57 in ü 界 😀; do
  prefix57="${long:0:138}$char57"
  job57=$(echo "Do it" | ap start --profile small --desc "${prefix57}ab" 2>/dev/null)
  check "140-character cap keeps $char57 intact before the ellipsis" is "$(mf "$job57" .description)" "${prefix57}…"
  ap wait "$job57" --timeout 60 >/dev/null || true
done
check_brief57() {
  local job57
  job57=$(printf '%s' "$2" | ap start --profile small 2>/dev/null)
  check "fallback skips $1" is "$(mf "$job57" .description)" "Actual task"
  ap wait "$job57" --timeout 60 >/dev/null || true
}
check_brief57 "the carriage return in CRLF" $'## Actual task\r\nDetails\r\n'
check_brief57 "YAML front matter" $'---\r\ntitle: Metadata\r\n---\r\n## Actual task\r\n'
check_brief57 "leading HTML comments" $'<!-- hidden\nnotes -->\n<!-- more -->\n## Actual task\n'
check "ap result shows the description" grep -q "^description: Fix the parser: now please x" <<<"$(ap result "$idD1")"
check "ap result marks a derived one" grep -q "^description: Add the \*thing\* to the parser (auto)$" <<<"$(ap result "$idD2")"
check "result --json carries it" is "$(ap result "$idD2" --json | jq -r '"\(.description)|\(.description_auto)"')" "Add the *thing* to the parser|true"
echo "next part" | ap followup "$idD1" --desc "Second step: tidy up the parser" >/dev/null 2>&1
ap wait "$idD1" --timeout 60 >/dev/null || true
check "followup --desc replaces the job's description" is "$(mf "$idD1" '"\(.description)|\(.description_auto)"')" "Second step: tidy up the parser|false"
check "and is recorded on that run's run_log entry" is "$(mf "$idD1" '.run_log[1].description')" "Second step: tidy up the parser"
echo "more" | ap followup "$idD1" >/dev/null 2>&1
ap wait "$idD1" --timeout 60 >/dev/null || true
check "a followup without --desc keeps the job's description" is "$(mf "$idD1" '"\(.description)|\(.run_log[2].description)|\(.run_log[0].description)"')" "Second step: tidy up the parser|null|null"
echo "more" | ap followup "$idD2" >/dev/null 2>&1; ap wait "$idD2" --timeout 60 >/dev/null || true
check "a derived description stays (and stays marked) without --desc" is "$(mf "$idD2" '"\(.description)|\(.description_auto)"')" "Add the *thing* to the parser|true"
check "list --json includes it" is "$("$AC" list --json | jq -r --arg i "$idD1" '.[] | select(.id == $i) | .description')" "Second step: tidy up the parser"
cat > "$T/d57.yaml" <<'EOF2'
name: descflow
description: "Build and review   the parser fix"
steps:
  build:
    profile: small
    description: Build the parser fix
    brief: SLEEP=12 build it   # long enough that review is still waiting while the checks below edit it
  review:
    profile: small
    after: build
    brief: |
      # Review the build
      look at it
  fix:
    followup_of: build
    after: review
    message: |
      - Apply the review's findings
  verify:
    followup_of: build
    after: fix
    description: "Verify the fix: end to end"
    run: "true"
EOF2
out=$(ap flow check "$T/d57.yaml" 2>&1) || true
check "flow check shows the flow's description" grep -q "^description: Build and review the parser fix$" <<<"$out"
cidD=$(ap flow start "$T/d57.yaml" 2>/dev/null)
check "chain meta: the top-level description (normalized)" is "$(jq -r .description "$T/state/chains/$cidD.json")" "Build and review the parser fix"
cjs=$(ap chain status "$cidD" --json)
bD=$(jq -r '.steps[] | select(.step == "build") | .job' <<<"$cjs"); rD=$(jq -r '.steps[] | select(.step == "review") | .job' <<<"$cjs")
check "a step's description lands on its job" is "$(mf "$bD" '"\(.description)|\(.description_auto)"')" "Build the parser fix|false"
check "a step without one: derived from its brief" is "$(mf "$rD" '"\(.description)|\(.description_auto)"')" "Review the build|true"
check "followup steps: the step's description, else derived from the message" is \
  "$(mf "$bD" '[.followup_queue[] | "\(.step)=\(.description)/\(.description_auto)"] | join(" ")')" "fix=Apply the review's findings/true verify=Verify the fix: end to end/false"
check "ap flow set STEP --desc (b64 over ssh) changes a waiting step's description" grep -q "^review:" <<<"$(ap flow set "$cidD" review --desc "Review it by the new plan: carefully" 2>&1)"
check "chain set --desc: the new text, not derived" is "$(mf "$rD" '"\(.description)|\(.description_auto)"')" "Review it by the new plan: carefully|false"
"$AC" chain set "$cidD" fix --desc "Fix what the review found" >/dev/null
check "chain set --desc on a followup step" is "$(mf "$bD" '[.followup_queue[] | select(.step == "fix") | "\(.description)/\(.description_auto)"] | first')" "Fix what the review found/false"
check "chain status shows the flow's description" grep -q "^description: Build and review the parser fix$" <<<"$(ap chain status "$cidD")"
ap chain wait "$cidD" --timeout 120 >/dev/null 2>&1 || true
check "each followup step's run records its description; the job shows the latest" is \
  "$(mf "$bD" '"\([.run_log[].description] | map(tostring) | join("|")) // \(.description)"')" "null|Fix what the review found|Verify the fix: end to end // Verify the fix: end to end"
check "chain status --json: per-step descriptions" is "$(ap chain status "$cidD" --json | jq -r '[.steps[] | .description] | join("|")')" \
  "Build the parser fix|Review it by the new plan: carefully|Fix what the review found|Verify the fix: end to end"
"$AC" snapshot --json > "$T/snap-desc.json"
check "snapshot: jobs carry description and description_auto" is \
  "$(jq -r --arg a "$rD" --arg b "$idD2" '[.jobs[] | select(.id == $a or .id == $b)] | sort_by(.id) | map("\(.description)/\(.description_auto)") | join("|")' "$T/snap-desc.json")" \
  "Add the *thing* to the parser/true|Review it by the new plan: carefully/false"
check "snapshot: run_log and followups carry it" is "$(jq -r --arg b "$bD" '.jobs[] | select(.id == $b) | "\(.run_log[1].description)|\(.followups[1].description)"' "$T/snap-desc.json")" "Fix what the review found|Verify the fix: end to end"
check "snapshot: chains carry the description (and their steps)" is "$(jq -r --arg c "$cidD" '.chains[] | select(.id == $c) | "\(.description)|\(.steps[0].description)"' "$T/snap-desc.json")" "Build and review the parser fix|Build the parser fix"
printf 'steps:\n  a:\n    descripton: x\n    brief: y\n' > "$T/d57-typo.yaml"
err=$(ap flow check "$T/d57-typo.yaml" 2>&1) || true
check "a misspelled step key is still rejected" grep -q "step a: unknown key descripton" <<<"$err"
printf '{"description": {"a": 1}, "steps": {"a": {"brief": "y", "description": ["x"]}}}' > "$T/d57-bad.json"
err=$(ap flow check "$T/d57-bad.json" 2>&1) || true
check "a description that is not text is rejected" grep -q "description: one line of text" <<<"$err"
# An empty --desc on a followup is skipped (ssh would drop the empty word and shift the token in).
rc=0; echo "again" | ap followup "$idD2" --desc "" >/dev/null 2>"$T/d2f.err" || rc=$?
check "ap followup --desc '' is accepted" is "$rc" 0
ap wait "$idD2" --timeout 60 >/dev/null || true
check "and keeps the job's description" is "$(mf "$idD2" '"\(.description)|\(.description_auto)"')" "Add the *thing* to the parser|true"
err=$(echo x | "$AC" start --repo test/proj --profile small --brief - --desc-b64 --client-token tok 2>&1) || true
check "--desc-b64 followed by an option: a clear error" grep -q -- "--desc-b64 needs a value" <<<"$err"
# Shared brief_files context: a step without a description gets its own brief's first line, not
# the context's. An empty or blank description repeated by a loop stays a derived one.
mkdir -p briefs
printf '# Project context\nshared notes\n' > briefs/ctx57.md
printf '\n## Part B work\nmore\n' > briefs/b57.md
cat > d57b.yaml <<'EOF2'
name: descctx
steps:
  a:
    profile: small
    brief_files: [briefs/ctx57.md]
    brief: |
      # Implement part A
      details
  b:
    profile: small
    brief_files: [briefs/ctx57.md]
    brief_file: briefs/b57.md
  c:
    profile: small
    brief_files: [briefs/ctx57.md]
    description: Part C explicitly
    brief: do C
  t:
    followup_of: a
    after: a
    description: ""
    message: |
      Check part A
  u:
    profile: small
    after: t
    description: "   "
    brief: |
      Look again
repeat:
  steps: [t, u]
  max: 1
  while: status(u) == done
EOF2
cidE=$(ap flow start d57b.yaml 2>"$T/d57b.err")
cjs=$(ap chain status "$cidE" --json)
sj() { jq -r --arg s "$1" '.steps[] | select(.step == $s) | .job' <<<"$cjs"; }
check "brief_files step: the fallback is its own brief's first line" is "$(mf "$(sj a)" '"\(.description_at_start)|\(.description_auto)"')" "Implement part A|true"   # followup t may already have replaced .description
check "brief_files + brief_file: the brief_file's first line" is "$(mf "$(sj b)" '"\(.description)|\(.description_auto)"')" "Part B work|true"
check "brief_files + description: the given one" is "$(mf "$(sj c)" '"\(.description)|\(.description_auto)"')" "Part C explicitly|false"
check "the job's brief still starts with the shared context" is "$(head -1 "$J/$(sj a)/input/brief.md")" "# Project context"
check "an empty description, repeated: derived in every round" is \
  "$(mf "$(sj a)" '[.followup_queue[] | "\(.step)=\(.description)/\(.description_auto)"] | join(" ")')" "t=Check part A/true t_2=Check part A/true"
check "a blank description, repeated: derived in every round" is \
  "$(for s in u u_2; do mf "$(sj $s)" '"\(.description)/\(.description_auto)"'; done | paste -sd' ' -)" "Look again/true Look again/true"
ap chain stop "$cidE" >/dev/null 2>&1 || true
ap chain delete "$cidE" >/dev/null 2>&1 || true
rm -f briefs/ctx57.md briefs/b57.md d57b.yaml
ap chain delete "$cidD" >/dev/null 2>&1 || true
for j in "$idD1" "$idD2" "$idD3" "$idD4"; do ap delete "$j" >/dev/null 2>&1 || true; done
nope "history keeps no description derived from a brief" grep -q "Add the \*thing\* to the parser" "$T/state/history.jsonl"
check "history keeps a given description" is "$(jq -rR --arg i "$idD1" 'fromjson? | objects | select(.id == $i) | .description' "$T/state/history.jsonl" 2>/dev/null | tail -1)" "Second step: tidy up the parser"

echo "58. provider catalogs (OpenRouter shape, Anthropic paging, OpenAI ids), refresh from the tick only, per-model cost, provider caps"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-p2"
export FAKE_HTTP_DIR="$T/http"; mkdir -p "$FAKE_HTTP_DIR"
FX="$ROOT/tests/fixtures/providers"
cat >> "$AGENT_POOL_CONFIG" <<EOF
POOL_CPUS=10
POOL_MEM_GB=40
HOST_MAX_LOAD_PCT=0
PROVIDER_orx_URL=https://openrouter.ai/api
PROVIDER_orx_MODELS=""
PROVIDER_orx_DEFAULT=anthropic/claude-sonnet-5.5
PROVIDER_orx_SMALL=anthropic/claude-haiku-5.5
PROVIDER_orx_MODELS_URL=https://openrouter.ai/api/v1/models?supported_parameters=tools
PROVIDER_orx_MODELS_SHAPE=openrouter
PROVIDER_orx_PRICES=auto
PROVIDER_orx_MAX_JOBS=1
PROVIDER_ant_URL=https://api.vendor.example/anthropic
PROVIDER_ant_MODELS_SHAPE=anthropic
PROVIDER_ant_DEFAULT=vendor/model-a1
PROVIDER_oai_URL=https://api.oai.example
PROVIDER_oai_MODELS_SHAPE=openai
PROVIDER_oai_MODELS="deepseek-flash"
PROVIDER_oai_DEFAULT=deepseek-flash
PROVIDER_dsx_URL=https://api.dsx.example/anthropic
PROVIDER_dsx_DEFAULT="deepseek-flash[1m]"
PROVIDER_dsx_SMALL=deepseek-v4-pro
PROVIDER_dsx_PRICES="deepseek-flash[1m]=0.5,2,0.5,0.05 deepseek-v4-pro=2,8,2,0.2"
EOF
printf '%s\t%s\t%s\n' \
  "openrouter.ai/api/v1/models" 200 "$FX/openrouter-models.json" \
  "after_id=vendor/model-b2" 200 "$FX/anthropic-page3.json" \
  "after_id=vendor/model-a2" 200 "$FX/anthropic-page2.json" \
  "api.vendor.example/anthropic/v1/models" 200 "$FX/anthropic-page1.json" \
  "api.oai.example/models" 200 "$FX/openai-models.json" > "$FAKE_HTTP_DIR/routes"
pl=$(ap providers)
check "ap providers lists the provider with its cap and an unfetched catalog" grep -q "^orx: https://openrouter.ai/api | default anthropic/claude-sonnet-5.5 | models  | max 1 jobs | prices catalog | catalog: not fetched yet" <<<"$pl"
nope "PROVIDER_<n>_MODELS_URL is not a provider of its own" grep -q "MODELS" <<<"$(ap providers | cut -d: -f1)"
check "a provider without _MAX_JOBS gets the default cap of 2, no catalog" grep -q "^dsx: https://api.dsx.example/anthropic | default deepseek-flash\[1m\] | models  | max 2 jobs | prices config$" <<<"$pl"
nope "no warning without the built-in openrouter service secret" grep -q "built-in sbx 'openrouter'" <<<"$pl"
# Read paths never fetch: models, the snapshot, capacity, list.
"$AC" models --json >/dev/null; "$AC" models >/dev/null; "$AC" snapshot --json >/dev/null; "$AC" capacity --json >/dev/null; ap providers >/dev/null
nope "models, snapshot, capacity and provider list fetch nothing" test -s "$FAKE_HTTP_DIR/calls.log"
check "refresh is admin-only" bash -c "! AGENT_POOL_OWNER=laptop '$AC' provider refresh orx >/dev/null 2>&1 && ! SSH_ORIGINAL_COMMAND='agentctl provider refresh orx' '$ROOT/bin/agentctl-ssh' laptop </dev/null >/dev/null 2>&1"
nope "refresh of a provider without a live catalog is refused" "$AC" provider refresh dsx 2>/dev/null
# OpenRouter shape
out=$("$AC" provider refresh orx) && rc=0 || rc=$?
check "provider refresh orx" is "$rc:$out" "0:orx: 8 models (openrouter catalog)"
OC="$T/state/provider-orx-models.json"
check "OpenRouter filter: :batch, no-tools, no-/messages and non-names dropped; no endpoints field kept; order kept" is "$(jq -c '[.models[].name]' "$OC")" \
  '["anthropic/claude-sonnet-5.5","anthropic/claude-haiku-5.5","openai/gpt-6","google/gemini-4-pro","x-ai/grok-5","deepseek/deepseek-v4:free","qwen/qwen4-coder","openrouter/auto"]'
check "prices per token x 1e6 (in, out, cache write, cache read)" is "$(jq -c '.models[0].prices' "$OC")" '{"in":3,"out":15,"cw":3.75,"cr":0.3}'
check "prices without cache entries" is "$(jq -c '.models[] | select(.name == "openai/gpt-6") | .prices' "$OC")" '{"in":1.25,"out":10}'
check "pricing.overrides -> tiered; a web_search price -> tiered; flat -> not" is "$(jq -c '[.models[] | select(.tiered) | .name]' "$OC")" '["google/gemini-4-pro","x-ai/grok-5"]'
check "OpenRouter's negative sentinel price (\"-1\"): the model is kept without prices, never a negative price" is "$(jq -c '.models[] | select(.name == "openrouter/auto") | [.prices, .tiered]' "$OC")" '[null,null]'
nope "no negative price in the cache" jqq '[.models[] | .prices // {} | .[]] | any(. < 0)' "$OC"
check ":free ids are kept and labelled" is "$(jq -c '[.models[] | select(.free) | .name]' "$OC")" '["deepseek/deepseek-v4:free"]'
check "cache file records shape, filter, source and time" jqq '.shape == "openrouter" and .filter == "messages+tools" and .count == 8 and .truncated == false and .error == null and (.fetched_at | type) == "number" and .source_url == "https://openrouter.ai/api/v1/models?supported_parameters=tools"' "$OC"
nope "the OpenRouter-shape request carries no anthropic-version" grep -q "anthropic-version" "$FAKE_HTTP_DIR/calls.log"
nope "no Authorization or x-api-key header is ever sent" grep -qiE "authorization|x-api-key" "$FAKE_HTTP_DIR/calls.log"
check "the request follows the outbound rules (https only, no redirects, limits, pinned address)" grep -q -- "--proto =https --max-redirs 0 --connect-timeout 5 --max-time 15 --max-filesize 4M -sS --resolve openrouter.ai:443:203.0.113.7 " "$FAKE_HTTP_DIR/calls.log"
# Anthropic shape over three pages
: > "$FAKE_HTTP_DIR/calls.log"; : > "$FAKE_HTTP_DIR/urls.log"
out=$("$AC" provider refresh ant) && rc=0 || rc=$?
check "Anthropic shape: three pages followed" is "$rc:$(jq -c '[.models[].name]' "$T/state/provider-ant-models.json")" '0:["vendor/model-a1","vendor/model-a2","vendor/model-b1","vendor/model-b2","vendor/model-c1"]'
check "Anthropic shape: limit=1000, then after_id=<last_id> of each page" is "$(paste -sd' ' "$FAKE_HTTP_DIR/urls.log")" \
  "https://api.vendor.example/anthropic/v1/models?limit=1000 https://api.vendor.example/anthropic/v1/models?limit=1000&after_id=vendor/model-a2 https://api.vendor.example/anthropic/v1/models?limit=1000&after_id=vendor/model-b2"
check "Anthropic shape: anthropic-version sent on every page" is "$(grep -c 'anthropic-version' "$FAKE_HTTP_DIR/calls.log")" 3
# OpenAI shape, bound by MODELS
out=$("$AC" provider refresh oai) && rc=0 || rc=$?
check "OpenAI shape: ids from {base}/models" is "$rc:$(jq -c '[.models[].name]' "$T/state/provider-oai-models.json")" '0:["deepseek-flash","deepseek-v4-pro"]'
mj=$("$AC" models --json)
check "a live name outside PROVIDER_<n>_MODELS is locked (the root config stays the bound)" jqq '.targets[] | select(.key == "provider:oai")
  | (.catalog | map(select(.name == "deepseek-v4-pro")) | .[0].source == "live") and any(.locked[]; .name == "deepseek-v4-pro" and .kind == "config")
  and (any(.locked[]; .name == "deepseek-flash") | not)' <<<"$mj"
check "models --json: live catalog, count, time and prices per entry" jqq '.targets[] | select(.key == "provider:orx")
  | .list_count == 8 and (.list_fetched_at | type) == "number" and .list_error == null
  and (.catalog | any(.[]; .name == "google/gemini-4-pro" and .source == "live" and .tiered == true and .prices.in == 2))
  and (.catalog | any(.[]; .name == "anthropic/claude-sonnet-5.5" and .source == "config" and .prices.out == 15))' <<<"$mj"
check "ap models shows the live catalog line" grep -q "live catalog: 8 models, fetched" <<<"$(ap models)"
check "provider list shows the catalog" grep -q "^orx: .* | catalog: 8 live models, fetched " <<<"$(ap providers)"
# 600 cap -> truncated (one page of 700, has_more)
jq -n '{data: [range(0; 700) | {id: "vendor/m\(.)"}], has_more: true, last_id: "vendor/m699"}' > "$T/big-page.json"
printf 'PROVIDER_big_URL=https://api.big.example/anthropic\nPROVIDER_big_MODELS_SHAPE=anthropic\n' >> "$AGENT_POOL_CONFIG"
printf '%s\t%s\t%s\n' "api.big.example" 200 "$T/big-page.json" >> "$FAKE_HTTP_DIR/routes"
out=$("$AC" provider refresh big) && rc=0 || rc=$?
check "600 cap: kept 600, marked truncated" is "$rc:$(jq -c '[.count, (.models | length), .truncated, .error]' "$T/state/provider-big-models.json")" '0:[600,600,true,"truncated"]'
check "refresh says truncated" grep -q "truncated at 600" <<<"$out"
check "models --json shows truncated" is "$("$AC" models --json | jq -r '.targets[] | select(.key == "provider:big") | "\(.list_count) \(.list_error)"')" "600 truncated"
# outbound guards
cp "$OC" "$T/orx-cache.ok"
: > "$FAKE_HTTP_DIR/calls.log"
out=$(FAKE_RESOLVE_ADDR='203.0.113.9 127.0.0.1' "$AC" provider refresh orx 2>&1) && rc=0 || rc=$?
check "a host that also resolves to a private address is refused" is "$rc $(grep -c 'private_address' <<<"$out")" "1 1"
nope "... before any request is made" test -s "$FAKE_HTTP_DIR/calls.log"
check "a failed refresh keeps the old list and records the error" jqq '.count == 8 and (.models | length) == 8 and .error == "private_address" and (.attempted_at | type) == "number"' "$OC"
FAKE_RESOLVE_ADDR="fd00::1" "$AC" provider refresh orx >/dev/null 2>&1 || true
check "private IPv6 refused too" is "$(jq -r .error "$OC")" private_address
FAKE_HTTP_FAIL=1 "$AC" provider refresh orx >/dev/null 2>&1 && rc=0 || rc=$?
check "a timeout: exit 1, unreachable, list kept" is "$rc $(jq -r '"\(.error) \(.models | length)"' "$OC")" "1 unreachable 8"
printf 'PROVIDER_evil_URL=https://169.254.169.254/latest\nPROVIDER_evil_MODELS_SHAPE=openai\nPROVIDER_evil2_URL=https://api.evil2.example\nPROVIDER_evil2_MODELS_URL=https://other.example/v1/models\n' >> "$AGENT_POOL_CONFIG"
check "an IP-literal catalog URL is refused" grep -q "bad_url" <<<"$("$AC" provider refresh evil 2>&1)"
check "a catalog on another host than the provider is refused" grep -q "host_mismatch" <<<"$("$AC" provider refresh evil2 2>&1)"
# The tick refreshes stale public catalogs; nothing else does.
cp "$T/orx-cache.ok" "$OC"
jq '.fetched_at -= 90000 | .attempted_at -= 90000' "$OC" > "$OC.x" && mv "$OC.x" "$OC"
: > "$FAKE_HTTP_DIR/calls.log"; : > "$FAKE_HTTP_DIR/urls.log"
mkdir -p "$T/p2inbox" "$T/p2res"
printf 'APDASH_WRITE=on\nAPDASH_INBOX=%s\nAPDASH_RESULT=%s\n' "$T/p2inbox/policy-request.json" "$T/p2res/policy-result.json" >> "$AGENT_POOL_CONFIG"
PF2="$T/state/model-policy.json"
hadPF2=false; [[ -e "$PF2" ]] && { hadPF2=true; cp "$PF2" "$T/policy.before-p2"; }
# base_rev: the policy file's rev or, with no file (an earlier section removed it), the newest kept revision
prev=$(jq .rev "$PF2" 2>/dev/null || { ls "$T/state/model-policy.revs" 2>/dev/null | sed -n 's/^rev-\([0-9]*\)\.json$/\1/p' | sort -n | tail -1; } || true); prev=${prev:-0}
jq -n --argjson b "$prev" --argjson p "$(cat "$PF2" 2>/dev/null || echo '{"schema":1,"targets":{}}')" '{request_id: "00000000000000f8", base_rev: $b,
  policy: ($p | .targets["provider:orx"] = {order: ["anthropic/claude-sonnet-5.5", "anthropic/claude-haiku-5.5", "google/gemini-4-pro", "openai/gpt-6", "vendor/no-price"], unlisted: "block"})}' \
  > "$T/p2inbox/policy-request.json"
"$AC" models apply-inbox >/dev/null 2>&1 || true
check "the policy unit (apply-inbox) saved a policy for the live catalog" is "$(jq -r '"\(.ok) \(.error)"' "$T/p2res/policy-result.json")" "true null"
"$AC" models --json >/dev/null; "$AC" snapshot --json >/dev/null; "$AC" capacity --json >/dev/null; ap providers >/dev/null; ap models >/dev/null
nope "a stale catalog: the policy unit and read paths still fetch nothing" test -s "$FAKE_HTTP_DIR/calls.log"
ro58=$(awk '/^(cmd_snapshot|capacity_json|chain_status_json|codex_status_json|vibe_status_json|sched_holds|sched_params|models_json|models_text|target_json|catalog_names|policy_load|pins_json|cfg_allows|models_apply_inbox|policy_write|policy_validate|_policy_commit|provider_list_extra|openrouter_service_stored)\(\) \{/,/^\}/' "$AC")
nope "static: no fetch in the policy unit's or the read paths' code" grep -qE 'provider_models_refresh|providers_refresh_tick|provider_http_get|PROVIDER_HTTP_CMD' <<<"$ro58"
check "static: the policy unit runs only models apply-inbox" grep -q "^ExecStart=/opt/agent-pool/bin/agentctl models apply-inbox$" "$ROOT/systemd/agent-pool-policy.service"
"$AC" tick >/dev/null 2>&1
check "the tick refetched the stale catalog (and only that one)" is "$(paste -sd' ' "$FAKE_HTTP_DIR/urls.log")" "https://openrouter.ai/api/v1/models?supported_parameters=tools"
check "the tick moved fetched_at" jqq --argjson n "$(date +%s)" '.fetched_at > $n - 60 and .error == null' "$OC"
"$AC" tick >/dev/null 2>&1
check "a fresh catalog is not refetched" is "$(wc -l < "$FAKE_HTTP_DIR/urls.log")" 1
jq '.fetched_at -= 90000 | .attempted_at -= 90000' "$OC" > "$OC.x" && mv "$OC.x" "$OC"
FAKE_HTTP_FAIL=1 "$AC" tick >/dev/null 2>&1
FAKE_HTTP_FAIL=1 "$AC" tick >/dev/null 2>&1
check "after a failed try the tick waits (one attempt, not one per minute)" is "$(wc -l < "$FAKE_HTTP_DIR/urls.log")" 2
"$AC" provider refresh orx >/dev/null
# Per-model cost from modelUsage
idO=$(echo "SMALLTURN on openrouter" | ap start --profile small --provider orx 2>"$T/orx.err"); ap wait "$idO" --timeout 60 >/dev/null
check "orx job ran on the policy default (catalog model)" is "$(st "$idO"):$(mf "$idO" .model)" "done:anthropic/claude-sonnet-5.5"
pl="$FAKE_SBX_DIR/ap-$idO/home/agent/claude-args.log"
check "the worker sees the endpoint and the legacy placeholder (unchanged harness)" grep -q "env base=https://openrouter.ai/api auth=agentpool-provider-orx .*haiku=anthropic/claude-haiku-5.5 sub=anthropic/claude-haiku-5.5" "$pl"
check "per-model cost: the SMALL turn at SMALL's catalog price (2.9589 + 0.08)" is "$(mf "$idO" '"\(.cost_usd) \(.cost_basis) \(.run_log[0].usage.cost_basis)"')" "3.0389 exact exact"
check "per-model breakdown kept per run" is "$(mf "$idO" '.run_log[0].usage.model_usage | to_entries | sort_by(.key) | map("\(.key)=\(.value.input)/\(.value.cost_usd)") | join(" ")')" \
  "anthropic/claude-haiku-5.5=20000/0.08 anthropic/claude-sonnet-5.5=1300/2.9589"
check "tokens summed from modelUsage (the top-level usage misses the SMALL turn)" is "$(mf "$idO" '"\(.tokens_total.input) \(.tokens_total.output) \(.tokens_total.cache_read)"')" "21300 95000 4200000"
check "ap result: exact cost without ≈" grep -q "| cost \$3.04" <<<"$(ap result "$idO")"
idG=$(echo "tiered model" | ap start --profile small --provider orx --model google/gemini-4-pro 2>/dev/null); ap wait "$idG" --timeout 60 >/dev/null
check "a tiered model: cost_basis estimate (base prices, cache write at the input price)" is "$(mf "$idG" '"\(.cost_usd) \(.cost_basis)"')" "3.3126 estimate"
check "ap result marks it ≈" bash -c "grep -q '| cost ≈\$3.31' <<<\"\$1\" && grep -q '| ≈\$3.31' <<<\"\$1\"" _ "$(ap result "$idG")"
check "result --json has cost_basis" is "$(ap result "$idG" --json | jq -r .cost_basis)" estimate
idN=$(echo "NOMODELUSAGE no breakdown" | ap start --profile small --provider orx --model openai/gpt-6 2>/dev/null); ap wait "$idN" --timeout 60 >/dev/null
check "no modelUsage: all usage at the job's model, an estimate" is "$(mf "$idN" '"\(.cost_usd) \(.cost_basis)"')" "6.1266 estimate"
idU=$(echo "unknown price" | ap start --profile small --provider orx --model vendor/no-price 2>/dev/null); ap wait "$idU" --timeout 60 >/dev/null
check "a model without a price: cost unknown (null), never 0; the job total is marked partial" is "$(mf "$idU" '"\(.status) \(.run_log[0].usage.cost_usd) \(.run_log[0].usage.cost_basis) \(.cost_basis)"')" "done null null partial"
check "ap result marks an unknown cost incomplete" grep -q "| cost \$0+ (incomplete" <<<"$(ap result "$idU")"
# A priced run, then a followup on a model without a price: the job total is a lower bound, not exact
idPa=$(echo "priced first" | ap start --profile small --provider orx --model openai/gpt-6 2>/dev/null); ap wait "$idPa" --timeout 60 >/dev/null
check "run 1 on a priced model: exact" is "$(mf "$idPa" '"\(.status) \(.cost_basis)"')" "done exact"
c1=$(mf "$idPa" .cost_usd)
echo "then unpriced" | ap followup "$idPa" --model vendor/no-price >/dev/null 2>&1; ap wait "$idPa" --timeout 60 >/dev/null
check "followup on a model without a price: cost_basis partial, the total keeps run 1" is "$(mf "$idPa" '"\(.runs) \(.run_log[1].usage.cost_usd) \(.cost_basis) \(.cost_usd)"')" "2 null partial $c1"
check "ap result: the total is marked incomplete" grep -q "| cost \$[0-9.]*+ (incomplete" <<<"$(ap result "$idPa")"
check "result --json: cost_basis partial" is "$(ap result "$idPa" --json | jq -r .cost_basis)" partial
idF=$(echo "fixture" | FAKE_CLAUDE_RESULT_FILE="$ROOT/tests/fixtures/claude/result-modelusage.json" ap start --profile small --provider dsx 2>/dev/null); ap wait "$idF" --timeout 60 >/dev/null
check "captured modelUsage: config prices per model, [1m] key matched exactly" is "$(mf "$idF" '"\(.cost_usd) \(.cost_basis)"')" "0.0407 exact"
check "captured modelUsage: subagent tokens counted" is "$(mf "$idF" '"\(.tokens_total.input) \(.tokens_total.output) \(.tokens_total.cache_read)"')" "15594 2362 40960"
# Provider cap: MAX_JOBS=1 queues a second orx job, not a deepseek or claude job
idC1=$(echo "SLEEP=10 orx cap 1" | ap start --profile small --provider orx 2>/dev/null)
wait_status "$idC1" running
idC2=$(echo "orx cap 2" | ap start --profile small --provider orx 2>"$T/c2p.err")
idC3=$(echo "SLEEP=2 dsx beside" | ap start --profile small --provider dsx 2>/dev/null)
idC4=$(echo "SLEEP=2 claude beside" | ap start --profile small 2>/dev/null)
sleep 2
check "2nd orx job queued: harness limit (provider:orx: max 1 concurrent)" is "$(st "$idC2"):$(mf "$idC2" .waiting_for)" "queued:harness limit (provider:orx: max 1 concurrent)"
check "start explains the provider cap" grep -q "starts when a running orx job finishes (PROVIDER_orx_MAX_JOBS=1)" "$T/c2p.err"
check "a deepseek-style provider job is not held by it" matches "$(st "$idC3")" '^(running|done)$'
check "a claude job is not held by it" matches "$(st "$idC4")" '^(running|done)$'
check "capacity --json: providers with cap and running count" is "$("$AC" capacity --json | jq -c '.providers.orx')" '{"max_jobs":1,"running":1}'
ap wait "$idC2" --timeout 60 >/dev/null
check "the queued orx job runs once the first is done" is "$(st "$idC1") $(st "$idC2")" "done done"
for j in "$idC3" "$idC4"; do ap wait "$j" --timeout 60 >/dev/null || true; done
# Unset _MAX_JOBS = the documented-limit default: 2, except DeepSeek's own host (its
# documented limit is far above any job count: the ceiling PROVIDER_MAX_JOBS_CAP, default 4); an
# explicit 0 = the ceiling too; with PROVIDER_MAX_JOBS_CAP=0 (no ceiling) both mean no cap.
printf 'PROVIDER_dfl_URL=https://api.dfl.example/anthropic\nPROVIDER_dfl_DEFAULT=dfl-model\nPROVIDER_dsk_URL=https://api.deepseek.com/anthropic\nPROVIDER_dsk_DEFAULT=deepseek-flash\nPROVIDER_dz_URL=https://api.dz.example/anthropic\nPROVIDER_dz_MAX_JOBS=0\n' >> "$AGENT_POOL_CONFIG"
check "capacity --json: unset = 2, deepseek's host and an explicit 0 = the ceiling (4)" is "$("$AC" capacity --json | jq -c '[.providers.dfl.max_jobs, .providers.dsk.max_jobs, .providers.dz.max_jobs]')" '[2,4,4]'
cp "$AGENT_POOL_CONFIG" "$T/cfg-nocap"; echo "PROVIDER_MAX_JOBS_CAP=0" >> "$T/cfg-nocap"
check "PROVIDER_MAX_JOBS_CAP=0: no ceiling (deepseek's host and an explicit 0 = no cap)" is "$(AGENT_POOL_CONFIG="$T/cfg-nocap" "$AC" capacity --json | jq -c '[.providers.dfl.max_jobs, .providers.dsk.max_jobs, .providers.dz.max_jobs]')" '[2,0,0]'
idD1=$(echo "SLEEP=10 dfl 1" | ap start --profile small --provider dfl 2>/dev/null)
idD2=$(echo "SLEEP=10 dfl 2" | ap start --profile small --provider dfl 2>/dev/null)
wait_status "$idD1" running; wait_status "$idD2" running
idD3=$(echo "dfl 3" | ap start --profile small --provider dfl 2>"$T/d3.err")
sleep 2
check "3rd job on a provider without _MAX_JOBS queued: harness limit (provider:dfl: max 2 concurrent)" is "$(st "$idD3"):$(mf "$idD3" .waiting_for)" "queued:harness limit (provider:dfl: max 2 concurrent)"
check "start says the cap is the default" grep -q "starts when a running dfl job finishes (PROVIDER_dfl_MAX_JOBS=2, the default)" "$T/d3.err"
for j in "$idD1" "$idD2" "$idD3"; do ap wait "$j" --timeout 60 >/dev/null || true; done
check "the queued dfl job runs once one is done" is "$(st "$idD1") $(st "$idD2") $(st "$idD3")" "done done done"
# set-key fetches the public catalog; the built-in openrouter service warning
: > "$FAKE_HTTP_DIR/calls.log"
out=$(echo "sk-TESTSECRET-or" | "$AC" provider set-key orx 2>&1)
check "set-key: key stored under the legacy placeholder for openrouter.ai" grep -q "^openrouter.ai agentpool-provider-orx$" "$FAKE_SBX_DIR/secrets"
check "set-key: the public catalog is fetched at once" grep -q "model catalog: 8 models" <<<"$out"
nope "the key never reaches the catalog fetch" grep -rq "sk-TESTSECRET-or" "$FAKE_HTTP_DIR" "$T/state"
echo "dummy" | "$SBX" secret set openrouter
check "provider list warns about the built-in openrouter service secret" grep -q "warning: the built-in sbx 'openrouter' service secret is stored" <<<"$(ap providers)"
check "set-key on openrouter.ai warns too" grep -q "built-in sbx 'openrouter'" <<<"$(echo "sk-x-or-key-2" | "$AC" provider set-key orx 2>&1)"
sed -i '/^service openrouter$/d' "$FAKE_SBX_DIR/secrets"
for j in "$idO" "$idG" "$idN" "$idU" "$idF" "$idC1" "$idC2" "$idC3" "$idC4"; do ap delete "$j" >/dev/null 2>&1 || true; done
cp "$T/config.before-p2" "$AGENT_POOL_CONFIG"
if $hadPF2; then cp "$T/policy.before-p2" "$PF2"; else rm -f "$PF2"; fi

echo "59. provider registry: migrate, add/edit/set-key/test/rotate/rm, host states, collisions, key-mode catalogs, tick, export, secret hygiene"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-p3"
export FAKE_HTTP_DIR="$T/http3"; mkdir -p "$FAKE_HTTP_DIR"; : > "$FAKE_HTTP_DIR/routes"
FX="$ROOT/tests/fixtures/providers"
PFILE="$T/state/providers.json"; PLOG="$T/state/providers.log"
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
store_has() { grep -qxF "$1"$'\t'"$2" "$FAKE_SBX_DIR/secret-store"; }   # PLACEHOLDER VALUE
reg() { jq -r "$1" "$PFILE"; }
route() { printf '%s\t%s\t%s\t%s\n' "$@" >> "$FAKE_HTTP_DIR/routes"; }   # SUBSTRING STATUS BODY [KEY-SHA]
PF3="$T/state/model-policy.json"; hadPF3=false; [[ -e "$PF3" ]] && { hadPF3=true; cp "$PF3" "$T/policy.before-p3"; }
cat >> "$AGENT_POOL_CONFIG" <<'EOF'
POOL_CPUS=10
POOL_MEM_GB=40
HOST_MAX_LOAD_PCT=0
PROVIDER_HOSTS_ALLOWED="openrouter.ai api.deepseek.com api.vendor.example api.shared.example"
PROVIDER_MAX=7
PROVIDER_deepseek_URL=https://api.deepseek.com/anthropic
PROVIDER_deepseek_MODELS="deepseek-flash deepseek-flash[1m] deepseek-v4-pro"
PROVIDER_deepseek_DEFAULT="deepseek-flash[1m]"
PROVIDER_deepseek_SMALL=deepseek-flash
PROVIDER_deepseek_PRICES="deepseek-flash=0.3,1.2,0.3,0.006 deepseek-flash[1m]=0.3,1.2,0.3,0.006"
PROVIDER_deepseek_ENV="PROVIDER_TEST_EXTRA=ds"
PROVIDER_openrouter_URL=https://openrouter.ai/api
PROVIDER_openrouter_DEFAULT=anthropic/claude-sonnet-5.5
PROVIDER_openrouter_SMALL=anthropic/claude-haiku-5.5
PROVIDER_openrouter_MODELS_URL=https://openrouter.ai/api/v1/models?supported_parameters=tools
PROVIDER_openrouter_MODELS_SHAPE=openrouter
PROVIDER_openrouter_PRICES=auto
PROVIDER_openrouter_MAX_JOBS=2
EOF
route "openrouter.ai/api/v1/models" 200 "$FX/openrouter-models.json"
: > "$FAKE_SBX_DIR/calls.log"
rm -f "$PFILE" "$PLOG"
# The live server before migrate: two root-config providers, keys stored under the legacy
# placeholders, both hosts allowed, a policy naming provider:deepseek and provider:openrouter.
echo "sk-legacy-deepseek-0001" | "$AC" provider set-key deepseek >/dev/null 2>&1
echo "sk-legacy-openrouter-01" | "$AC" provider set-key openrouter >/dev/null 2>&1
check "legacy set-key (before migrate): keys under the legacy placeholders" bash -c "store_has() { grep -qxF \"\$1\"\$'\t'\"\$2\" '$FAKE_SBX_DIR/secret-store'; }
  store_has agentpool-provider-deepseek sk-legacy-deepseek-0001 && store_has agentpool-provider-openrouter sk-legacy-openrouter-01"
nope "legacy set-key refuses a key with a line break or a space (header injection)" bash -c "printf 'sk-abc\r\nX-Evil: 1' | '$AC' provider set-key deepseek >/dev/null 2>&1 || exit 1; exit 0"
nope "legacy set-key refuses a short key" bash -c "echo short | '$AC' provider set-key deepseek >/dev/null 2>&1"
prevrev=$(jq .rev "$PF3" 2>/dev/null || { ls "$T/state/model-policy.revs" 2>/dev/null | sed -n 's/^rev-\([0-9]*\)\.json$/\1/p' | sort -n | tail -1; } || true); prevrev=${prevrev:-0}
jq -n '{schema: 1, targets: {"provider:deepseek": {order: ["deepseek-flash[1m]", "deepseek-flash"], unlisted: "block"},
  "provider:openrouter": {order: ["anthropic/claude-sonnet-5.5", "anthropic/claude-haiku-5.5"], unlisted: "block"}}}' \
  | "$AC" models set --stdin --base-rev "$prevrev" >/dev/null 2>&1 || true
check "policy with provider:deepseek and provider:openrouter targets" jqq '.targets | has("provider:deepseek") and has("provider:openrouter")' "$PF3"
polsha=$(sha256sum "$PF3" | cut -d' ' -f1)
idL=$(echo "before migrate" | ap start --profile small --provider deepseek 2>/dev/null); ap wait "$idL" --timeout 60 >/dev/null
check "a deepseek job before migrate: legacy placeholder" grep -q "env base=https://api.deepseek.com/anthropic auth=agentpool-provider-deepseek " "$FAKE_SBX_DIR/ap-$idL/home/agent/claude-args.log"
# migrate refuses when it cannot list the stored keys (nothing would correct key.set=false later)
err=$(FAKE_SBX_SECRET_LS_FAIL=1 "$AC" provider migrate 2>&1) && rc=0 || rc=$?
check "migrate with a failing 'sbx secret ls': refused, nothing written" is "$rc $(grep -c 'cannot list sbx secrets' <<<"$err") $(test -e "$PFILE" && echo written || echo none)" "2 1 none"
# migrate --dry-run, then migrate
out=$("$AC" provider migrate --dry-run 2>&1) && rc=0 || rc=$?
check "migrate --dry-run: exit 0, nothing written" is "$rc $(test -e "$PFILE" && echo written || echo none)" "0 none"
check "migrate --dry-run shows both entries and the lines to delete" bash -c 'grep -q "\"deepseek\": {" <<<"$1" && grep -q "\"openrouter\": {" <<<"$1" && grep -q "^  PROVIDER_deepseek_URL$" <<<"$1" && ! grep -q "PROVIDER_deepseek_MODELS$" <<<"$1" && ! grep -q "PROVIDER_deepseek_ENV" <<<"$1"' _ "$out"
out=$("$AC" provider migrate 2>&1) && rc=0 || rc=$?
check "migrate: exit 0" is "$rc" 0
check "migrate keeps agentpool-provider-deepseek and agentpool-provider-openrouter" is "$(reg '[.providers.deepseek.key.placeholder, .providers.openrouter.key.placeholder] | join(" ")')" "agentpool-provider-deepseek agentpool-provider-openrouter"
check "migrate: stored keys found, hosts allowed with their rule ids, presets, provenance" jqq '.updated_by == "migrate" and .rev == 1
  and ([.providers[] | .key.set and .net.allowed and (.net.rule_id | type) == "string" and .host_state == "allowed" and .created_by == "migrate"] | all)
  and .providers.deepseek.preset == "deepseek" and .providers.openrouter.preset == "openrouter"' "$PFILE"
check "migrate: config values carried over (defaults, prices, catalog, caps: deepseek 0 = the ceiling, not baked in)" is \
  "$(reg '[.providers.deepseek.default, .providers.deepseek.small, .providers.deepseek.prices, .providers.deepseek.max_jobs, .providers.deepseek.discovery.mode, .providers.openrouter.max_jobs, .providers.openrouter.prices, .providers.openrouter.discovery.mode, .providers.openrouter.discovery.shape] | map(tostring) | join("|")')" \
  "deepseek-flash[1m]|deepseek-flash|deepseek-flash=0.3,1.2,0.3,0.006 deepseek-flash[1m]=0.3,1.2,0.3,0.006|0|none|2|auto|public|openrouter"
cp "$AGENT_POOL_CONFIG" "$T/cfg-cap0"; echo "PROVIDER_MAX_JOBS_CAP=0" >> "$T/cfg-cap0"
check "after migrate PROVIDER_MAX_JOBS_CAP=0 still means no cap for deepseek (4 with the default cap)" is \
  "$("$AC" provider list --json | jq -c '[.providers[] | select(.name == "deepseek") | .max_jobs]') $(AGENT_POOL_CONFIG="$T/cfg-cap0" "$AC" provider list --json | jq -c '[.providers[] | select(.name == "deepseek") | .max_jobs]')" "[4] [0]"
check "registry file: mode 0640, no key material" bash -c "[[ \$(stat -c %a '$PFILE') == 640 ]] && ! grep -q 'sk-legacy' '$PFILE'"
check "migrate: the policy is untouched (same targets)" is "$(sha256sum "$PF3" | cut -d' ' -f1)" "$polsha"
check "models --json still has provider:deepseek and provider:openrouter" jqq '[.targets[].key] | index("provider:deepseek") != null and index("provider:openrouter") != null' <<<"$("$AC" models --json)"
check "migrate again: nothing to do" grep -q "nothing to migrate" <<<"$("$AC" provider migrate 2>&1)"
check "providers.log: one migrate line per endpoint" is "$(jq -r 'select(.op == "migrate") | .name' "$PLOG" | sort | xargs)" "deepseek openrouter"
idM=$(echo "after migrate" | ap start --profile small --provider deepseek 2>"$T/p3m.err"); ap wait "$idM" --timeout 60 >/dev/null
pl="$FAKE_SBX_DIR/ap-$idM/home/agent/claude-args.log"
check "a deepseek job after migrate: same placeholder, policy default, PROVIDER_deepseek_ENV still applies" bash -c "grep -q 'env base=https://api.deepseek.com/anthropic auth=agentpool-provider-deepseek ' '$pl' && grep -q '^model=deepseek-flash\[1m\]' '$pl' && grep -q 'extra=ds' '$pl' && [[ \$(jq -r .status '$J/$idM/meta.json') == done ]]"
check "cost still from the prices (now from the registry)" jqq '.cost_usd != null and .cost_usd > 0' "$J/$idM/meta.json"
check "deepseek's cap is the ceiling now (PROVIDER_MAX_JOBS_CAP=4)" is "$("$AC" capacity --json | jq -c '[.providers.deepseek.max_jobs, .providers.openrouter.max_jobs]')" '[4,2]'
# Registry first; the config only for names the registry lacks
printf 'PROVIDER_deepseek_DEFAULT=deepseek-v4-pro\nPROVIDER_lgc_URL=https://api.lgc.example/anthropic\nPROVIDER_lgc_DEFAULT=lgc-1\n' >> "$AGENT_POOL_CONFIG"
lj=$("$AC" provider list --json)
check "list --json: the registry wins for deepseek (its default, not the config's)" is "$(jq -r '.providers[] | select(.name == "deepseek") | "\(.source) \(.default) \(.also_in_config)"' <<<"$lj")" "registry deepseek-flash[1m] true"
check "list --json: a config-only name is still served from the config" is "$(jq -r '.providers[] | select(.name == "lgc") | "\(.source) \(.usable) \(.base_url)"' <<<"$lj")" "config true https://api.lgc.example/anthropic"
check "list --json: no placeholder, no key" bash -c "! grep -q 'agentpool-provider-' <<<\"\$1\" && ! grep -q 'sk-legacy' <<<\"\$1\"" _ "$lj"
check "ap providers --json (through the ssh gate)" jqq '[.providers[] | select(.name == "deepseek") | .source == "registry" and .usable and .key.set] == [true]' <<<"$(ap providers --json)"
pl=$(ap providers)
check "list warns when a name is in both" grep -q "^warning: deepseek is defined both in the registry and in the root config" <<<"$pl"
check "list: registry line with preset, host state, key and network" grep -q "^deepseek: https://api.deepseek.com/anthropic | default deepseek-flash\[1m\] | models deepseek-flash deepseek-flash\[1m\] deepseek-v4-pro | max 4 jobs | prices config | registry (deepseek) | host api.deepseek.com: allowed | key: set, test untested | network allowed$" <<<"$pl"
check "list: a config-only line is unchanged" grep -q "^lgc: https://api.lgc.example/anthropic | default lgc-1 | models  | max 2 jobs$" <<<"$pl"
# rm of a migrated endpoint the root config still defines: the config fallback sends the same legacy
# placeholder, so its key stays (not retired, never deleted by the tick); migrate brings it back.
cp "$AGENT_POOL_CONFIG" "$T/cfg-nolgc"; sed -i '/^PROVIDER_lgc_/d' "$T/cfg-nolgc"
out=$(AGENT_POOL_CONFIG="$T/cfg-nolgc" "$AC" provider rm openrouter 2>&1) && rc=0 || rc=$?
check "rm openrouter (still in the config): ok, says the stored key stays" is "$rc $(grep -c 'its stored key (agentpool-provider-openrouter) stays' <<<"$out")" "0 1"
check "... the legacy placeholder is not retired" jqq '(.providers | has("openrouter") | not) and ([.retired[]? | select(.placeholder == "agentpool-provider-openrouter")] | length == 0)' "$PFILE"
AGENT_POOL_CONFIG="$T/cfg-nolgc" "$AC" tick >/dev/null 2>&1
check "... after a tick the key the config fallback uses is still stored, its host still allowed" bash -c "grep -qxF agentpool-provider-openrouter$'\t'sk-legacy-openrouter-01 '$FAKE_SBX_DIR/secret-store' && jq -e 'any(.rules[]; .resources == [\"openrouter.ai\"])' '$FAKE_SBX_DIR/rules.json' >/dev/null"
check "... a retire entry written earlier is spared by the tick too" bash -c "jq '.retired += [{name: \"openrouter\", placeholder: \"agentpool-provider-openrouter\", host: \"openrouter.ai\", retired_at: 0, reason: \"rm\"}]' '$PFILE' > '$T/pr.json' && cp '$T/pr.json' '$PFILE' && AGENT_POOL_CONFIG='$T/cfg-nolgc' '$AC' tick >/dev/null 2>&1; grep -qxF agentpool-provider-openrouter$'\t'sk-legacy-openrouter-01 '$FAKE_SBX_DIR/secret-store'"
jq '.retired = []' "$PFILE" > "$T/pr.json" && cp "$T/pr.json" "$PFILE"
AGENT_POOL_CONFIG="$T/cfg-nolgc" "$AC" provider migrate >/dev/null 2>&1
check "... migrate again: openrouter back in the registry with its key" jqq '.providers.openrouter | .key.set and .key.placeholder == "agentpool-provider-openrouter" and .net.allowed and .max_jobs == 2' "$PFILE"
# An unreadable registry fails closed: no fallback to the config definition of the same name
cp "$PFILE" "$T/providers.json.good"; echo '{"schema":1,"rev":3,"providers":{"x":{"discovery":"oops"}}' > "$PFILE"
check "unreadable registry: a job on a name the config also defines is refused" bash -c "! echo x | ap start --profile small --provider deepseek >/dev/null 2>&1"
check "unreadable registry: provider set-key (the legacy path too) is refused" bash -c "out=\$(echo sk-corrupt-key-0001 | '$AC' provider set-key deepseek 2>&1); [[ \$? != 0 ]] && grep -q 'unreadable' <<<\"\$out\" && ! grep -q sk-corrupt-key-0001 '$FAKE_SBX_DIR/secret-store'"
check "unreadable registry: provider list warns and offers nothing usable" bash -c "ap providers | grep -q '^warning: provider registry unreadable' && [[ \$('$AC' provider list --json | jq '[.providers[] | select(.usable)] | length') == 0 ]]"
cp "$T/providers.json.good" "$PFILE"
# The owner deletes the lines migrate printed: nothing changes for the jobs.
sed -i -E '/^PROVIDER_(deepseek|openrouter)_(URL|DEFAULT|SMALL|PRICES|MODELS_URL|MODELS_SHAPE|MAX_JOBS)=/d; /^PROVIDER_lgc_/d' "$AGENT_POOL_CONFIG"
nope "after deleting the config lines: no warning" grep -q "^warning:" <<<"$(ap providers)"
check "... and deepseek, openrouter are still offered" is "$(ap providers | cut -d: -f1 | xargs)" "deepseek openrouter"
check "start --provider openrouter still works (policy default)" bash -c "id=\$(echo x | ap start --profile small --provider openrouter 2>/dev/null) && ap wait \$id --timeout 60 >/dev/null && grep -q 'auth=agentpool-provider-openrouter ' '$FAKE_SBX_DIR/ap-'\$id/home/agent/claude-args.log"
# CLI: admin only; the ssh gate allows `provider list` (also --json) and nothing else
check "provider add/edit/set-key/migrate/export are admin-only" bash -c "! AGENT_POOL_OWNER=laptop '$AC' provider add x --url https://api.vendor.example/a >/dev/null 2>&1 && ! AGENT_POOL_OWNER=laptop '$AC' provider migrate >/dev/null 2>&1 && ! AGENT_POOL_OWNER=laptop '$AC' provider export-config >/dev/null 2>&1 && ! echo sk-12345678 | AGENT_POOL_OWNER=laptop '$AC' provider set-key deepseek >/dev/null 2>&1"
check "ssh gate: provider list --json allowed, provider add rejected" bash -c "SSH_ORIGINAL_COMMAND='agentctl provider list --json' '$ROOT/bin/agentctl-ssh' laptop </dev/null | jq -e '.providers | length == 2' >/dev/null && ! SSH_ORIGINAL_COMMAND='agentctl provider add x --url https://api.vendor.example/a' '$ROOT/bin/agentctl-ssh' laptop </dev/null >/dev/null 2>&1"
# add: refusals (host, wire, PROVIDER_MAX, bad URLs, names)
cp "$AGENT_POOL_CONFIG" "$T/cfg-off"; echo "PROVIDER_HOSTS_DASHBOARD=off" >> "$T/cfg-off"
err=$(AGENT_POOL_CONFIG="$T/cfg-off" "$AC" provider add nh --url https://api.nothere.example/anthropic 2>&1) && rc=0 || rc=$?
check "a host outside PROVIDER_HOSTS_ALLOWED with HOSTS_DASHBOARD=off: host_not_allowed" is "$rc $(grep -c 'host_not_allowed' <<<"$err")" "1 1"
check "a wire outside PROVIDER_WIRES_ALLOWED: wire_not_allowed" grep -q "wire_not_allowed" <<<"$("$AC" provider add w1 --url https://api.vendor.example/anthropic --wire openai-chat 2>&1)"
cp "$AGENT_POOL_CONFIG" "$T/cfg-max"; echo "PROVIDER_MAX=2" >> "$T/cfg-max"
check "PROVIDER_MAX: too_many" grep -q "too_many" <<<"$(AGENT_POOL_CONFIG="$T/cfg-max" "$AC" provider add m1 --url https://api.vendor.example/anthropic 2>&1)"
for u in https://10.1.2.3/anthropic https://203.0.113.9/x "https://[::1]/x" http://api.vendor.example/anthropic https://user@api.vendor.example/x https://api.vendor.example:8443/x "https://api.vendor.example/x?q=1"; do
  check "bad_url: $u" grep -q "bad_url" <<<"$("$AC" provider add u1 --url "$u" 2>&1)"
done
check "a reserved name is refused" grep -q "bad_name" <<<"$("$AC" provider add claude --url https://api.vendor.example/anthropic 2>&1)"
check "an existing name is refused" grep -q "exists" <<<"$("$AC" provider add deepseek --url https://api.vendor.example/anthropic 2>&1)"
check "--max-jobs above PROVIDER_MAX_JOBS_CAP is refused" grep -q "above PROVIDER_MAX_JOBS_CAP=4" <<<"$("$AC" provider add mj --url https://api.vendor.example/anthropic --max-jobs 9 2>&1)"
check "--max-usd-day is refused (no cost caps)" grep -q "no cost caps" <<<"$("$AC" provider add mj --url https://api.vendor.example/anthropic --max-usd-day 5 2>&1)"
nope "no refused add left an entry" jqq '.providers | has("nh") or has("w1") or has("m1") or has("u1") or has("mj") or has("claude")' "$PFILE"
# Collisions: OpenAI/ChatGPT login hosts; the built-in openrouter service secret
check "collision: chatgpt.com (codex login host)" grep -q "host_collision" <<<"$("$AC" provider add cx --url https://chatgpt.com/backend 2>&1)"
check "collision: a subdomain of a wildcard login host" grep -q "host_collision" <<<"$("$AC" provider add cx --url https://x.oaiusercontent.com/a 2>&1)"
check "collision: api.openai.com" grep -q "host_collision" <<<"$("$AC" provider add cx --url https://api.openai.com/v1 2>&1)"
echo "dummy-service-key" | "$SBX" secret set openrouter
check "collision: openrouter.ai while the built-in openrouter service secret is stored" grep -q "host_collision.*'openrouter' service" <<<"$("$AC" provider add or2 --preset openrouter 2>&1)"
check "... set-key on the migrated openrouter is refused too" grep -q "host_collision" <<<"$(echo sk-orx-key-0002 | "$AC" provider set-key openrouter 2>&1)"
check "... and the stored key is untouched" store_has agentpool-provider-openrouter sk-legacy-openrouter-01
sed -i '/^service openrouter$/d' "$FAKE_SBX_DIR/secrets"
err=$(FAKE_SBX_SECRET_LS_FAIL=1 "$AC" provider add cf --url https://api.vendor.example/cf 2>&1) && rc=0 || rc=$?
check "the collision check fails closed: 'sbx secret ls' failing refuses add (sbx_failed), no entry" is "$rc $(grep -c 'sbx_failed: cannot check secret collisions' <<<"$err") $(reg '.providers | has("cf")')" "1 1 false"
check "... and set-key on openrouter.ai, nothing stored" bash -c "out=\$(echo sk-orx-key-0003 | FAKE_SBX_SECRET_LS_FAIL=1 '$AC' provider set-key openrouter 2>&1); grep -q sbx_failed <<<\"\$out\" && ! grep -q sk-orx-key-0003 '$FAKE_SBX_DIR/secret-store'"
# add a custom endpoint with a key-mode catalog: random placeholder
out=$("$AC" provider add vnd --url https://api.vendor.example/anthropic --default vendor/model-a1 --small vendor/model-a2 --models-shape anthropic --discovery key --prices "vendor/model-a1=1,2" 2>&1) && rc=0 || rc=$?
check "add vnd: ok, host allowed" is "$rc $(grep -c 'endpoint vnd added (preset custom, host api.vendor.example: allowed)' <<<"$out")" "0 1"
PHV=$(reg .providers.vnd.key.placeholder)
check "a new endpoint gets agentpool-provider-NAME- + 16 hex" matches "$PHV" '^agentpool-provider-vnd-[0-9a-f]{16}$'
check "vnd: no key yet, network not allowed, key-mode anthropic catalog" is "$(reg '.providers.vnd | "\(.key.set) \(.net.allowed) \(.discovery.mode) \(.discovery.shape) \(.max_jobs)"')" "false false key anthropic 2"
# set-key: the test sends exactly Bearer (stdin, never argv), a probe-only 401 needs --force-untested
K1=sk-vendor-key-AAAA1111; K2=sk-vendor-key-BBBB2222
route "after_id=vendor/model-b2" 200 "$FX/anthropic-page3.json" "$(sha "$K1")"
route "after_id=vendor/model-a2" 200 "$FX/anthropic-page2.json" "$(sha "$K1")"
route "api.vendor.example/anthropic/v1/models?limit=1000" 200 "$FX/anthropic-page1.json" "$(sha "$K1")"
route "api.vendor.example/anthropic/v1/models?limit=1" 200 "$FX/anthropic-page1.json" "$(sha "$K1")"
: > "$FAKE_HTTP_DIR/calls.log"; : > "$FAKE_HTTP_DIR/urls.log"; : > "$FAKE_HTTP_DIR/auth.log"
err=$(echo "$K2" | "$AC" provider set-key vnd 2>&1) && rc=0 || rc=$?
check "a probe-only 401 (no definite key check): refused without --force-untested" is "$rc $(grep -c 'untested: HTTP 401 on the models probe.*--force-untested' <<<"$err")" "1 1"
nope "... nothing stored" grep -q "$PHV" "$FAKE_SBX_DIR/secrets"
check "... the refused probe sent the key it was given, as Bearer" is "$(cut -f2 "$FAKE_HTTP_DIR/auth.log" | sort -u)" "Authorization: Bearer sha256=$(sha "$K2")"
: > "$FAKE_HTTP_DIR/calls.log"; : > "$FAKE_HTTP_DIR/urls.log"; : > "$FAKE_HTTP_DIR/auth.log"
out=$(echo "$K1" | "$AC" provider set-key vnd 2>&1) && rc=0 || rc=$?
check "set-key vnd: ok, stored, allowed, key-mode catalog read (3 pages)" bash -c "[[ $rc == 0 ]] && grep -q 'test: ok' <<<\"\$1\" && grep -q 'api.vendor.example allowed' <<<\"\$1\" && grep -q 'catalog: 5 models (anthropic catalog)' <<<\"\$1\"" _ "$out"
check "the key went to the sbx store under the random placeholder" store_has "$PHV" "$K1"
check "the test and the catalog sent Authorization: Bearer <key> on stdin" is "$(cut -f2 "$FAKE_HTTP_DIR/auth.log" | sort -u)" "Authorization: Bearer sha256=$(sha "$K1")"
nope "never x-api-key, never the key in curl's argv or a URL" grep -rqiE "x-api-key|$K1|$K2" "$FAKE_HTTP_DIR/calls.log" "$FAKE_HTTP_DIR/urls.log" "$FAKE_HTTP_DIR/auth.log"
check "curl got the header from stdin (-H @-), under the outbound rules" bash -c "grep -F -- '-H @- -H anthropic-version:\\ 2023-06-01 --url https://api.vendor.example/anthropic/v1/models\\?limit=1 ' '$FAKE_HTTP_DIR/calls.log' | grep -qF -- '--proto =https --max-redirs 0 --connect-timeout 5 --max-time 15 --max-filesize 4M -sS --resolve api.vendor.example:443:203.0.113.7 -o '"
check "registry: key set, last4, test ok, network allowed with the rule id sbx printed" jqq --slurpfile r "$FAKE_SBX_DIR/rules.json" '.providers.vnd as $p | $p.key.set and $p.key.last4 == "1111" and $p.key.test == "ok"
  and $p.net.allowed and ($r[0].rules | any(.id == $p.net.rule_id and .resources == ["api.vendor.example"] and .scope == "global"))' "$PFILE"
check "the key-mode catalog is in the model list" jqq '.targets[] | select(.key == "provider:vnd") | .list_count == 5 and (.catalog | any(.name == "vendor/model-c1" and .source == "live"))' <<<"$("$AC" models --json)"
check "providers.log: set_key lines with outcome and last4 only" is "$(jq -r 'select(.name == "vnd" and .op == "set_key") | "\(.actor) \(.outcome) \(.last4)"' "$PLOG" | xargs)" "cli untested_refused 2222 cli ok 1111"
# The tick never fetches a key-mode catalog (it has no key)
jq '.fetched_at -= 900000 | .attempted_at -= 900000' "$T/state/provider-vnd-models.json" > "$T/x.json" && mv "$T/x.json" "$T/state/provider-vnd-models.json"
: > "$FAKE_HTTP_DIR/urls.log"; "$AC" tick >/dev/null 2>&1
nope "the tick does not refetch a key-mode catalog" grep -q "api.vendor.example" "$FAKE_HTTP_DIR/urls.log"
check "refresh of a key-mode catalog reads the key from stdin" bash -c "echo '$K1' | '$AC' provider refresh vnd | grep -q '^vnd: 5 models'"
# A new endpoint's job sees its random placeholder
idV=$(echo "on vnd" | ap start --profile small --provider vnd 2>/dev/null); ap wait "$idV" --timeout 60 >/dev/null
check "the random placeholder reaches the new endpoint's job env" grep -q "env base=https://api.vendor.example/anthropic auth=$PHV .*haiku=vendor/model-a2" "$FAKE_SBX_DIR/ap-$idV/home/agent/claude-args.log"
# Definite key check (preset deepseek): a 401 keeps the old value
KD1=sk-deepseek-new-0003; KD2=sk-deepseek-bad-0004
route "api.deepseek.com/user/balance" 200 "$FX/key-ok.json" "$(sha "$KD1")"
out=$(echo "$KD1" | "$AC" provider set-key deepseek 2>&1) && rc=0 || rc=$?
check "deepseek: definite key check ok; rotated in place (same placeholder)" bash -c "[[ $rc == 0 ]] && grep -q 'test: ok' <<<\"\$1\"" _ "$out"
check "... the store has the new value under agentpool-provider-deepseek" store_has agentpool-provider-deepseek "$KD1"
check "... the definite check was /user/balance with Bearer" grep -q "^https://api.deepseek.com/user/balance"$'\t'"Authorization: Bearer sha256=$(sha "$KD1")$" "$FAKE_HTTP_DIR/auth.log"
err=$(echo "$KD2" | "$AC" provider set-key deepseek 2>&1) && rc=0 || rc=$?
check "a definite 401: auth_failed" is "$rc $(grep -c 'auth_failed' <<<"$err")" "1 1"
check "... the old value stays" store_has agentpool-provider-deepseek "$KD1"
check "... registry still says ok with the old last4" is "$(reg '.providers.deepseek.key | "\(.set) \(.last4) \(.test)"')" "true 0003 ok"
check "a 200 with a {code: 401} body (z.ai's trap) counts as a rejected key" bash -c "printf '%s\t%s\t%s\n' 'api.deepseek.com/user/balance' 200 '$FX/http200-code401.json' > '$FAKE_HTTP_DIR/routes.z'; cat '$FAKE_HTTP_DIR/routes' >> '$FAKE_HTTP_DIR/routes.z'; cp '$FAKE_HTTP_DIR/routes' '$FAKE_HTTP_DIR/routes.keep'; mv '$FAKE_HTTP_DIR/routes.z' '$FAKE_HTTP_DIR/routes'
  echo '$KD1' | '$AC' provider set-key deepseek 2>&1 | grep -q auth_failed; r=\$?; mv '$FAKE_HTTP_DIR/routes.keep' '$FAKE_HTTP_DIR/routes'; exit \$r"
check "an unreachable endpoint: stored, flagged, network not allowed yet" bash -c "
  '$AC' provider add unr --url https://api.shared.example/unr >/dev/null && out=\$(echo sk-unreachable-05 | FAKE_HTTP_FAIL=1 '$AC' provider set-key unr 2>&1) && grep -q 'test: unreachable' <<<\"\$out\" && grep -q 'not allowed yet' <<<\"\$out\" \
  && [[ \$(jq -r '.providers.unr | \"\(.key.set) \(.key.test) \(.net.allowed)\"' '$PFILE') == 'true unreachable false' ]]"
"$AC" provider rm unr >/dev/null 2>&1
check "a host that resolves to a private address: refused, nothing stored" bash -c "out=\$(echo sk-private-addr-6 | FAKE_RESOLVE_ADDR=10.0.0.5 '$AC' provider set-key vnd 2>&1); grep -q private_address <<<\"\$out\" && ! grep -q sk-private-addr-6 '$FAKE_SBX_DIR/secret-store'"
check "set-key refuses a key with CR/LF or a space (header injection) and a short key: bad_key" bash -c "printf 'sk-abcdefgh\r\nX: y' | '$AC' provider set-key vnd 2>&1 | grep -q bad_key && echo 'sk-abc defgh' | '$AC' provider set-key vnd 2>&1 | grep -q bad_key && echo sk-1 | '$AC' provider set-key vnd 2>&1 | grep -q bad_key"
check "provider test: re-tests a key (stdin) without storing it" bash -c "echo '$K1' | '$AC' provider test vnd | grep -q '^vnd: ok'"
# Pending host: refused until approved (the CLI twin of the dashboard confirmation)
out=$("$AC" provider add pnd --url https://api.pending.example/anthropic 2>&1)
check "a host outside the list with HOSTS_DASHBOARD=approve: added as pending" grep -q "host api.pending.example: pending" <<<"$out"
check "... jobs can't use it" bash -c "! echo x | ap start --profile small --provider pnd --model m1 >/dev/null 2>&1"
check "... set-key: host_pending" grep -q "host_pending" <<<"$(echo sk-pending-key-07 | "$AC" provider set-key pnd 2>&1)"
check "approve-host without the typed host is refused" grep -q "confirm by typing the host" <<<"$("$AC" provider approve-host pnd 2>&1)"
check "approve-host with HOSTS_DASHBOARD=off is refused" grep -q "host_not_allowed" <<<"$(AGENT_POOL_CONFIG="$T/cfg-off" "$AC" provider approve-host pnd --confirm api.pending.example 2>&1)"
check "approve-host --confirm HOST: approved" grep -q "host api.pending.example approved for pnd" <<<"$("$AC" provider approve-host pnd --confirm api.pending.example 2>&1)"
route "api.pending.example/anthropic/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
check "... now set-key works" grep -q "test: ok" <<<"$(echo sk-pending-key-07 | "$AC" provider set-key pnd 2>&1)"
check "... an approval stops counting once the root config turns approvals off" bash -c "! AGENT_POOL_CONFIG='$T/cfg-off' '$AC' provider list --json | jq -e '.providers[] | select(.name == \"pnd\") | .usable' >/dev/null"
# Two endpoints on one host: own placeholders, one network rule
route "api.shared.example/anthropic/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
"$AC" provider add sh1 --url https://api.shared.example/anthropic >/dev/null; "$AC" provider add sh2 --url https://api.shared.example/anthropic >/dev/null
echo sk-shared-one-0008 | "$AC" provider set-key sh1 >/dev/null 2>&1; echo sk-shared-two-0009 | "$AC" provider set-key sh2 >/dev/null 2>&1
PS1H=$(reg .providers.sh1.key.placeholder); PS2H=$(reg .providers.sh2.key.placeholder)
check "two endpoints on one host: two placeholders, two values in the store" bash -c "[[ '$PS1H' != '$PS2H' ]] && grep -qxF '$PS1H'$'\t'sk-shared-one-0008 '$FAKE_SBX_DIR/secret-store' && grep -qxF '$PS2H'$'\t'sk-shared-two-0009 '$FAKE_SBX_DIR/secret-store'"
check "... and one network rule for the host" is "$(jq '[.rules[] | select(.resources == ["api.shared.example"])] | length' "$FAKE_SBX_DIR/rules.json")" 1
"$AC" provider rm-key sh1 >/dev/null
check "rm-key sh1: the shared rule stays (sh2 uses it)" is "$(jq '[.rules[] | select(.resources == ["api.shared.example"])] | length' "$FAKE_SBX_DIR/rules.json")" 1
check "rm-key sh1: key unset, its placeholder retired" jqq --arg p "$PS1H" '.providers.sh1.key.set == false and any(.retired[]; .placeholder == $p and .reason == "rm_key")' "$PFILE"
"$AC" provider rm sh2 >/dev/null
check "rm sh2 (the last user of the host): the rule is removed" is "$(jq '[.rules[] | select(.resources == ["api.shared.example"])] | length' "$FAKE_SBX_DIR/rules.json")" 0
check "rm sh2: entry gone, placeholder retired" jqq --arg p "$PS2H" '(.providers | has("sh2") | not) and any(.retired[]; .placeholder == $p and .reason == "rm")' "$PFILE"
"$AC" tick >/dev/null 2>&1
check "the tick deletes retired secrets no job uses" bash -c "! grep -q '$PS1H' '$FAKE_SBX_DIR/secrets' && ! grep -q '$PS2H' '$FAKE_SBX_DIR/secrets' && ! grep -q '$PS1H' '$FAKE_SBX_DIR/secret-store' && [[ \$(jq '.retired | length' '$PFILE') == 0 ]]"
check "set-key after rm-key brings the same placeholder back" bash -c "echo sk-shared-one-0010 | '$AC' provider set-key sh1 >/dev/null 2>&1 && [[ \$(jq -r .providers.sh1.key.placeholder '$PFILE') == '$PS1H' ]] && grep -qxF '$PS1H'$'\t'sk-shared-one-0010 '$FAKE_SBX_DIR/secret-store'"
# A failed store after rm-key puts the placeholder back on the retired list (the old secret goes on the tick)
"$AC" provider rm-key sh1 >/dev/null
err=$(echo sk-shared-one-0010 | FAKE_SBX_SECRET_FAIL=1 "$AC" provider set-key sh1 2>&1) && rc=0 || rc=$?
check "set-key whose sbx store fails after rm-key: sbx_failed, the placeholder retired again" bash -c "[[ $rc == 1 ]] && grep -q sbx_failed <<<\"\$1\" && jq -e --arg p '$PS1H' '.providers.sh1.key.set == false and any(.retired[]; .placeholder == \$p and .reason == \"rm_key\")' '$PFILE' >/dev/null" _ "$err"
echo sk-shared-one-0010 | "$AC" provider set-key sh1 >/dev/null 2>&1
check "... set-key again: stored, off the retired list" bash -c "jq -e --arg p '$PS1H' '.providers.sh1.key.set and ([.retired[] | select(.placeholder == \$p)] | length == 0)' '$PFILE' >/dev/null && grep -qxF '$PS1H'$'\t'sk-shared-one-0010 '$FAKE_SBX_DIR/secret-store'"
# A network rule agent-pool did not record (the owner's) is never removed by rm or a host change
"$SBX" policy allow network api.owner.example >/dev/null
ownrule=$(jq -r '.rules[] | select(.resources == ["api.owner.example"]) | .id' "$FAKE_SBX_DIR/rules.json")
"$AC" provider add own --url https://api.owner.example/a >/dev/null 2>&1; "$AC" provider rm own >/dev/null 2>&1
"$AC" provider add own2 --url https://api.owner.example/b >/dev/null 2>&1; "$AC" provider edit own2 --url https://api.shared.example/own2 >/dev/null 2>&1
"$AC" provider rm own2 >/dev/null 2>&1
check "rm / edit --url of an endpoint that never allowed its host: the owner's rule for it stays" bash -c "[[ -n '$ownrule' ]] && jq -e --arg id '$ownrule' 'any(.rules[]; .id == \$id)' '$FAKE_SBX_DIR/rules.json' >/dev/null && ! jq -e '.providers | has(\"own\") or has(\"own2\")' '$PFILE' >/dev/null"
check "... and the shared host's rule (sh1 uses it) stays too" jqq --slurpfile p "$PFILE" 'any(.rules[]; .id == $p[0].providers.sh1.net.rule_id and .resources == ["api.shared.example"])' "$FAKE_SBX_DIR/rules.json"
"$SBX" policy rm network --id "$ownrule" >/dev/null 2>&1 || true
# Rotation while a job runs: same placeholder, value replaced in place, no secret rm
idR=$(echo "SLEEP=6 long job on vnd" | ap start --profile small --provider vnd 2>/dev/null)
wait_status "$idR" running
: > "$FAKE_SBX_DIR/calls.log"
sed -i "s/\t$(sha "$K1")\$/\t$(sha "$K2")/" "$FAKE_HTTP_DIR/routes"
out=$(echo "$K2" | "$AC" provider set-key vnd 2>&1) && rc=0 || rc=$?
check "rotation while a job runs: ok" is "$rc $(grep -c 'test: ok' <<<"$out")" "0 1"
check "... the placeholder is unchanged" is "$(reg .providers.vnd.key.placeholder)" "$PHV"
check "... the fake proxy store has the new value under it (one entry)" bash -c "grep -qxF '$PHV'$'\t''$K2' '$FAKE_SBX_DIR/secret-store' && [[ \$(grep -c '^$PHV'$'\t' '$FAKE_SBX_DIR/secret-store') == 1 ]]"
nope "... no secret rm, no second network rule" grep -qE "secret rm|policy allow" "$FAKE_SBX_DIR/calls.log"
ap wait "$idR" --timeout 60 >/dev/null
check "... the running job finished with the placeholder it started with" bash -c "[[ \$(jq -r .status '$J/$idR/meta.json') == done ]] && grep -q 'auth=$PHV ' '$FAKE_SBX_DIR/ap-$idR/home/agent/claude-args.log'"
check "every sbx secret/policy/create/stop/rm/ls call carries --no-input (sbx_q)" bash -c "! grep -E '^sbx (secret|policy|create|stop|rm|ls)( |$)' '$FAKE_SBX_DIR/calls.log' && grep -q '^sbx --no-input secret set-custom' '$FAKE_SBX_DIR/calls.log'"
# A host change retires the placeholder; the tick deletes it only once no job uses the provider
idH=$(echo "SLEEP=8 job across the host change" | ap start --profile small --provider vnd 2>/dev/null)
wait_status "$idH" running
oldrule=$(reg .providers.vnd.net.rule_id)
out=$("$AC" provider edit vnd --url https://api.shared.example/v2 2>&1) && rc=0 || rc=$?
check "edit --url to another host: the key is unbound" bash -c "[[ $rc == 0 ]] && grep -q 'host changed from api.vendor.example to api.shared.example' <<<\"\$1\"" _ "$out"
PHV2=$(reg .providers.vnd.key.placeholder)
check "... a new placeholder, key.set false, network reset, the old one retired" jqq --arg o "$PHV" --arg n "$PHV2" '$n != $o and ($n | test("^agentpool-provider-vnd-[0-9a-f]{16}$")) and .providers.vnd.key.set == false and .providers.vnd.net.allowed == false
  and .providers.vnd.host == "api.shared.example" and .providers.vnd.discovery.mode == "none" and any(.retired[]; .placeholder == $o and .reason == "host_change" and .host == "api.vendor.example")' "$PFILE"
check "... the old host's network rule is gone" bash -c "! jq -e --arg id '$oldrule' 'any(.rules[]; .id == \$id)' '$FAKE_SBX_DIR/rules.json' >/dev/null"
"$AC" tick >/dev/null 2>&1
check "the tick keeps the retired secret while a job on vnd runs" store_has "$PHV" "$K2"
ap wait "$idH" --timeout 60 >/dev/null
"$AC" tick >/dev/null 2>&1
check "... and deletes it once no job uses vnd" bash -c "! grep -q '$PHV' '$FAKE_SBX_DIR/secret-store' && ! grep -q '$PHV' '$FAKE_SBX_DIR/secrets' && [[ \$(jq '.retired | length' '$PFILE') == 0 ]]"
check "the tick's delete went through sbx secret rm --placeholder" grep -q "^sbx --no-input secret rm --placeholder $PHV -f$" "$FAKE_SBX_DIR/calls.log"
check "edit on the same host (path only) keeps the key and placeholder" bash -c "'$AC' provider edit sh1 --url https://api.shared.example/anthropic/ --default m-x >/dev/null && jq -e --arg p '$PS1H' '.providers.sh1 | .key.set and .key.placeholder == \$p and .default == \"m-x\"' '$PFILE' >/dev/null"
# Disable, rm in use; a lowered PROVIDER_MAX_JOBS_CAP does not block an unrelated edit
cp "$AGENT_POOL_CONFIG" "$T/cfg-cap1"; echo "PROVIDER_MAX_JOBS_CAP=1" >> "$T/cfg-cap1"
check "edit --max-jobs above a lowered cap is refused" grep -q "above PROVIDER_MAX_JOBS_CAP=1" <<<"$(AGENT_POOL_CONFIG="$T/cfg-cap1" "$AC" provider edit sh1 --max-jobs 2 2>&1)"
check "edit --disable with a stored max_jobs above a lowered cap: ok" bash -c "AGENT_POOL_CONFIG='$T/cfg-cap1' '$AC' provider edit sh1 --disable >/dev/null && jq -e '.providers.sh1.enabled == false and .providers.sh1.max_jobs == 2' '$PFILE' >/dev/null"
check "a disabled endpoint: listed as DISABLED, start refused" bash -c "ap providers | grep -q '^sh1: .*| DISABLED\$' && ! echo x | ap start --profile small --provider sh1 --model m-x >/dev/null 2>&1"
"$AC" provider edit sh1 --enable >/dev/null
idU=$(echo "SLEEP=4 in use" | ap start --profile small --provider sh1 --model m-x 2>/dev/null); wait_status "$idU" running
check "rm while a job uses the endpoint: in_use" grep -q "in_use" <<<"$("$AC" provider rm sh1 2>&1)"
ap wait "$idU" --timeout 60 >/dev/null
# Tick reconcile: a stored key that sbx lost is flagged
sed -i "/ $PS1H\$/d" "$FAKE_SBX_DIR/secrets"; rm -f "$T/state/.providers-reconcile"
"$AC" tick >/dev/null 2>&1
check "the tick flags a key missing in sbx" is "$(reg '.providers.sh1.key.drift')" "key missing in sbx"
check "provider list shows it" grep -q "^sh1: .*key: set …0010, test ok (key missing in sbx)" <<<"$(ap providers)"
echo sk-shared-one-0010 | "$AC" provider set-key sh1 >/dev/null 2>&1
check "set-key again clears the flag" is "$(reg '.providers.sh1.key.drift')" null
# export-config round trip: its lines rebuild the same endpoints from the config alone
"$AC" provider export-config > "$T/export.txt"
check "export-config: a re-key line for random placeholders, none for migrated ones" bash -c "grep -q '^#   sbx secret set-custom --host api.shared.example --placeholder agentpool-provider-sh1 --value-stdin$' '$T/export.txt' && ! grep -q 'placeholder agentpool-provider-deepseek --value-stdin' '$T/export.txt'"
check "export-config: the sbx state the old code doesn't know (secrets, rules, approved hosts)" bash -c "grep -q '^#   secret $PS1H' '$T/export.txt' && grep -q '^#   network rule .* allows api.deepseek.com' '$T/export.txt' && grep -q '^#   approved host api.pending.example (pnd)' '$T/export.txt'"
before=$("$AC" provider list --json | jq -c '[.providers[] | {name, base_url, host, default, small, prices, max_jobs, models, d: (if .discovery.mode == "public" then .discovery else null end)}]')
cp "$AGENT_POOL_CONFIG" "$T/cfg-rt"; grep '^PROVIDER_' "$T/export.txt" >> "$T/cfg-rt"
mv "$PFILE" "$T/providers.json.keep"
after=$(AGENT_POOL_CONFIG="$T/cfg-rt" "$AC" provider list --json | jq -c '[.providers[] | {name, base_url, host, default, small, prices, max_jobs, models, d: (if .discovery.mode == "public" then .discovery else null end)}]')
mv "$T/providers.json.keep" "$PFILE"
check "export-config round-trips (the config alone gives the same endpoints)" is "$after" "$before"
check "... including deepseek's and openrouter's values" bash -c "jq -e 'map(select(.name == \"deepseek\" or .name == \"openrouter\")) | length == 2' <<<'$after' >/dev/null"
# The secret-hygiene test: the sentinel through set-key, a rotation and the legacy path
SENT=sk-TESTSECRET-9f8e7d6c
# Temp files of the provider code (agentpool-kt/-cat/-preq) land under $T too, so the sweep sees them.
oldTMPDIR=${TMPDIR-}; export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"
"$AC" provider add hyg --url https://api.shared.example/hyg --models-shape anthropic --discovery key >/dev/null
# The keyed catalog (only with the sentinel) before the probe route, which is a substring of it.
route "api.shared.example/hyg/v1/models?limit=1000" 200 "$FX/anthropic-page3.json" "$(sha "$SENT")"
route "api.shared.example/hyg/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
echo "$SENT" | "$AC" provider set-key hyg > "$T/hyg-out.txt" 2>&1
echo "sk-hyg-other-key-11" | "$AC" provider set-key hyg >> "$T/hyg-out.txt" 2>&1
echo "$SENT" | "$AC" provider set-key hyg >> "$T/hyg-out.txt" 2>&1
echo "$SENT" | "$AC" provider test hyg >> "$T/hyg-out.txt" 2>&1
echo "$SENT" | "$AC" provider refresh hyg >> "$T/hyg-out.txt" 2>&1
printf 'PROVIDER_lgh_URL=https://api.shared.example/lgh\n' >> "$AGENT_POOL_CONFIG"
echo "$SENT" | "$AC" provider set-key lgh >> "$T/hyg-out.txt" 2>&1
# The inbox leg of the secret-hygiene test: a fake dashboard request carrying the sentinel. It must be
# applied through provider_apply, leave no request file behind, and keep the sentinel out of
# everything the sweep below greps (the sweep includes this inbox/result area under $T).
printf 'APDASH_WRITE=on\nAPDASH_SECRETS=on\nAPDASH_SECRETS_INBOX=%s\nAPDASH_SECRETS_RESULT=%s\n' "$T/hygsec/request.json" "$T/hygsec/result.json" >> "$AGENT_POOL_CONFIG"
mkdir -p "$T/hygsec"
jq -n --argjson rev "$(jq .rev "$PFILE")" --arg k "$SENT" \
  '{request_id: "abcdef0123456789abcdef01", base_rev: $rev, op: "set_key", name: "hyg", key: $k}' > "$T/hygsec/request.json"
XDG_RUNTIME_DIR="$T/tmp" "$AC" provider apply-inbox >> "$T/hyg-out.txt" 2>&1
check "hygiene: the inbox leg applied (ok, code ok) and the request file is gone" \
  is "$(jq -c '{request_id, ok, code}' "$T/hygsec/result.json") $(test -e "$T/hygsec/request.json" && echo left || echo gone)" \
     '{"request_id":"abcdef0123456789abcdef01","ok":true,"code":"ok"} gone'
idY=$(echo "hygiene job" | ap start --profile small --provider hyg --model vendor/model-c1 2>/dev/null); ap wait "$idY" --timeout 60 >/dev/null
"$AC" tick > "$T/hyg-tick.log" 2>&1; "$AC" snapshot --json > "$T/hyg-snap.json" 2>/dev/null; ap providers > "$T/hyg-list.txt" 2>&1; "$AC" provider list --json >> "$T/hyg-list.txt"
"$AC" provider export-config >> "$T/hyg-list.txt" 2>&1; ap result "$idY" >> "$T/hyg-list.txt" 2>&1
if [[ -n "$oldTMPDIR" ]]; then export TMPDIR="$oldTMPDIR"; else unset TMPDIR; fi
check "hygiene: the keyed catalog ran with the sentinel (set-key, test, refresh)" bash -c "grep -q '^hyg: 1 models' '$T/hyg-out.txt' && [[ \$(grep -c \"^https://api.shared.example/hyg/v1/models?limit=1000\"$'\t'\"Authorization: Bearer sha256=$(sha "$SENT")\$\" '$FAKE_HTTP_DIR/auth.log') -ge 3 ]] && jq -e '.models | length == 1' '$T/state/provider-hyg-models.json' >/dev/null"
check "hygiene: the sentinel reached the fake sbx store (set-key, rotation, legacy)" bash -c "grep -qF '$SENT' '$FAKE_SBX_DIR/secret-store'"
check "hygiene: and nowhere else (state dir, providers.json/.log, job logs and results, snapshot, outputs, curl and sbx argv logs)" \
  is "$(grep -rlF "$SENT" "$T" 2>/dev/null | sort | xargs)" "$FAKE_SBX_DIR/secret-store"
check "hygiene: the outputs show last4 at most" bash -c "grep -q '…7d6c' '$T/hyg-out.txt' && ! grep -q 'TESTSECRET' '$T/hyg-out.txt'"
pcode=$(awk '/^# ---------- provider registry: writes/,/^# Antigravity \(agy\) harness management/' "$AC"; awk '/^# ---------- live provider catalogs/,/^# Is the built-in sbx/' "$AC")
check "hygiene (static): the provider code has no jq --arg key, set -x, curl -v" bash -c "[[ -n \"\$1\" ]] && ! grep -qE 'jq[^|]*--arg[s]? +(key|PA_KEY|PH_KEY)|set -x|set -o xtrace|curl[^|]* -v( |\$)|--verbose|--trace' <<<\"\$1\"" _ "$pcode"
cat > "$T/keyuse.allow" <<'ALLOW'
\[\[ -n "\$\{PH_KEY:-\}" \]\] \|\| \{ PH_ERR=bad_key; return 1; \}$
printf 'Authorization: Bearer %s\\n' "\$PH_KEY" \| provider_http_get "\$url" "\$out" -H @- "\$@" \|\| true$
\[\[ "\$mode" != key \|\| -n "\$\{PH_KEY:-\}" \]\] \|\|
provider_key_ok "\$PA_KEY" \|\|
l4=\$\{PA_KEY: -4\}$
^[0-9]+: +PH_KEY=\$PA_KEY(; PA_KEY="")?$
printf '%s' "\$PA_KEY" \| sbx_q secret set-custom --host "\$h" --placeholder "\$ph" --value-stdin
printf '%s' "\$PA_KEY" \| provider_key_put "\$n"; then$
key=\$PA_KEY; PA_KEY=""$
ALLOW
check "hygiene (static): the key variables only go to printf pipes, the key check and last4" is "$(grep -nE '\$\{?(PA_KEY|PH_KEY)\b' "$AC" | grep -vEf "$T/keyuse.allow")" ""
check "hygiene: the job's VM saw the placeholder, not the key" bash -c "grep -q 'auth=agentpool-provider-hyg-' '$FAKE_SBX_DIR/ap-$idY/home/agent/claude-args.log'"
# --- an endpoint on api.anthropic.com: its key only ever goes to its own jobs' sandboxes (a custom secret for that
# host makes sbx's claude kit drop every other job's login there) ---
SC="$FAKE_SBX_DIR/scoped"; SCL="$FAKE_SBX_DIR/scoped.log"; KF="$T/state/provider-keys/capi"; AK=sk-ant-api03-own-key-0021
echo 'PROVIDER_MAX=20' >> "$AGENT_POOL_CONFIG"
route "api.anthropic.com/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
"$AC" provider add capi --url https://api.anthropic.com --default claude-haiku-5-5 --small claude-haiku-5-5 --prices "claude-haiku-5-5=0.1,0.5,0.125,0.01" >/dev/null
"$AC" provider approve-host capi --confirm api.anthropic.com >/dev/null 2>&1 || true
err=$(echo x | ap start --profile small --provider capi 2>&1) && rc=0 || rc=$?
check "claude api: a start without a stored key is refused" bash -c '[[ $1 != 0 ]] && grep -q "no key is stored for provider capi" <<<"$2"' _ "$rc" "$err"
# As an older agentctl left it: the key as a custom secret, which logs every Claude job out.
PHC=$(reg .providers.capi.key.placeholder)
cp "$FAKE_SBX_DIR/secrets" "$T/secrets.before"; echo "api.anthropic.com $PHC" >> "$FAKE_SBX_DIR/secrets"; cp "$FAKE_SBX_DIR/policy" "$T/policy.calls"
out=$(echo "$AK" | "$AC" provider set-key capi 2>&1) || true
check "claude api: set-key says where the key is, and shows its end only" bash -c 'grep -q "stored on this server (…0021; the proxy uses it for the sandboxes of capi jobs only" <<<"$1" && ! grep -q "$2" <<<"$1"' _ "$out" "$AK"
check "... the key is in a private file" is "$(stat -c %a "$KF" "${KF%/*}" | xargs) $(cat "$KF")" "600 700 $AK"
check "... an older custom secret is gone, no network rule for the host" bash -c "cmp -s '$FAKE_SBX_DIR/secrets' '$T/secrets.before' && ! grep -q anthropic '$FAKE_SBX_DIR/secret-store' && ! diff '$FAKE_SBX_DIR/policy' '$T/policy.calls' | grep -q 'allow network api.anthropic.com'"
capi_idle() { local _; for _ in $(seq 80); do ! pgrep -f "agentctl _run $idC" >/dev/null || { sleep 0.2; continue; }; break; done; }
capi_end() { for _ in $(seq 60); do [[ "$(tail -1 "$SCL")" == "rm anthropic ap-$1" ]] && return 0; sleep 0.25; done; return 1; }
rm -f "$T/capi.seen"; idC=$(echo "paid job SLEEP=3" | ap start --profile small --provider capi 2>/dev/null)
for _ in $(seq 80); do [[ -s "$SC/anthropic@ap-$idC" ]] && { cat "$SC/anthropic@ap-$idC" > "$T/capi.seen"; break; }; sleep 0.1; done
check "claude api: the job's own sandbox gets the key" is "$(cat "$T/capi.seen" 2>/dev/null)" "$AK"
ap wait "$idC" --timeout 60 >/dev/null || true
check "... its Claude sends the placeholder, not a login" grep -q "env base=https://api.anthropic.com auth=agentpool-provider-capi-[0-9a-f]* oauth=none" "$FAKE_SBX_DIR/ap-$idC/home/agent/claude-args.log"
check "... the key is taken back when the run ends" capi_end "$idC"
check "... and the job is done" is "$(mf "$idC" .status)" done
# While such a job runs, its scoped secret is no collision for the endpoint, a global one is.
mkdir -p "$SC"; echo k > "$SC/anthropic@ap-other"
check "claude api: a running job's own secret doesn't block a new key" bash -c "echo sk-ant-api03-own-key-0022 | '$AC' provider set-key capi 2>&1 | grep -q '…0022'"
rm -f "$SC/anthropic@ap-other"; echo "service anthropic" >> "$FAKE_SBX_DIR/secrets"
check "... a global anthropic secret does" bash -c "echo sk-ant-api03-own-key-0023 | '$AC' provider set-key capi 2>&1 | grep -q host_collision"
cp "$T/secrets.before" "$FAKE_SBX_DIR/secrets"
capi_idle; : > "$SCL"; rm -f "$T/capi.seen"; echo "go on SLEEP=3" | ap followup "$idC" >/dev/null 2>&1
for _ in $(seq 80); do [[ -s "$SC/anthropic@ap-$idC" ]] && { cat "$SC/anthropic@ap-$idC" > "$T/capi.seen"; break; }; sleep 0.1; done
check "claude api: a followup sends the key stored now" is "$(cat "$T/capi.seen" 2>/dev/null)" sk-ant-api03-own-key-0022
ap wait "$idC" --timeout 60 >/dev/null || true; capi_end "$idC" || true
idC2=$(echo "subscription job" | ap start --profile small 2>/dev/null); ap wait "$idC2" --timeout 60 >/dev/null || true
nope "claude api: a job without the provider gets no key" grep -q "$idC2" "$SCL"
capi_idle; touch "$FAKE_SBX_DIR/scoped.fail"; n0=$(wc -l < "$FAKE_SBX_DIR/ap-$idC/home/agent/claude-args.log"); cost0=$(mf "$idC" '"\(.cost_usd) \(.tokens_total.output)"')
echo "again" | ap followup "$idC" >/dev/null 2>&1; ap wait "$idC" --timeout 60 >/dev/null || true; rm -f "$FAKE_SBX_DIR/scoped.fail"
check "claude api: sbx refuses the key: the run fails with the reason, Claude is not started" is "$(mf "$idC" '"\(.status) \(.error)"') $(wc -l < "$FAKE_SBX_DIR/ap-$idC/home/agent/claude-args.log")" "failed could not give the sandbox the key of capi (sbx secret set failed) $n0"
check "... and the run before it is not billed again" is "$(mf "$idC" '"\(.cost_usd) \(.tokens_total.output)"')" "$cost0"
# A stopped run, and one whose runner was killed: the key goes back, too.
capi_run() { local _; capi_idle; echo "$1" | ap followup "$idC" >/dev/null 2>&1; for _ in $(seq 80); do [[ -s "$SC/anthropic@ap-$idC" ]] && return 0; sleep 0.1; done; return 1; }
check "claude api: a long run has the key" capi_run "long SLEEP=60"
"$AC" tick >/dev/null 2>&1 || true
check "... a tick leaves a running job's key alone" is "$(ls "$SC" | wc -l) $(mf "$idC" '"\(.status) \(.own_key)"')" "1 running true"
cost1=$(mf "$idC" .cost_usd); touch "$FAKE_SBX_DIR/scoped.rmfail"; ap stop "$idC" >/dev/null 2>&1
check "... sbx can't take it back: the job remembers it" is "$(ls "$SC" | wc -l) $(mf "$idC" .own_key)" "1 true"
capi_idle; ap followup "$idC" --run "touch '$T/capi.ran'" >/dev/null 2>&1; ap wait "$idC" --timeout 60 >/dev/null || true
check "... and a script step is not run with it" is "$(test -e "$T/capi.ran" && echo ran || echo no) $(mf "$idC" .error)" "no the API key of an earlier run could not be taken out of the sandbox; script not run"
check "... nor billed" is "$(mf "$idC" .cost_usd)" "$cost1"
rm -f "$FAKE_SBX_DIR/scoped.rmfail"; capi_idle; "$AC" tick >/dev/null 2>&1 || true
check "... the next tick takes it back" is "$(ls "$SC" | wc -l) $(mf "$idC" '.own_key // "-"')" "0 -"
capi_run "long SLEEP=60" || true; ap stop "$idC" >/dev/null 2>&1
check "... ap stop takes it back" is "$(ls "$SC" | wc -l) $(mf "$idC" '.own_key // "-"')" "0 -"
check "... and again" capi_run "long SLEEP=60"
sed -i 's/^AUTO_RESUME=.*//' "$AGENT_POOL_CONFIG"; echo AUTO_RESUME=off >> "$AGENT_POOL_CONFIG"
kill -KILL "$(mf "$idC" .runner_pid)"; pkill -f 'sleep 60' || true; sleep 0.5; "$AC" tick >/dev/null 2>&1 || true
check "... after a killed runner the tick does" is "$(ls "$SC" | wc -l) $(mf "$idC" '"\(.status) \(.own_key // "-")"')" "0 failed -"
# Left behind all the same (say, sbx was down): not there for a script step.
"$AC" status "$idC" >/dev/null; jq '.own_key = true' "$T/state/jobs/$idC/meta.json" > "$T/m.json" && cp "$T/m.json" "$T/state/jobs/$idC/meta.json"; echo "$AK" > "$SC/anthropic@ap-$idC"
ap followup "$idC" --run "ls '$SC' | wc -l > '$T/capi.left'" >/dev/null 2>&1; ap wait "$idC" --timeout 60 >/dev/null || true
check "claude api: a script step never has the key" is "$(cat "$T/capi.left" 2>/dev/null)" 0
"$AC" provider edit capi --disable >/dev/null 2>&1; capi_idle; echo "x" | ap followup "$idC" >/dev/null 2>&1; ap wait "$idC" --timeout 60 >/dev/null || true
check "claude api: a disabled endpoint's followup fails" is "$(mf "$idC" .error)" "provider capi is disabled or its host is not approved"
"$AC" provider edit capi --enable >/dev/null 2>&1
rm -f "$T/state/.providers-reconcile"; "$AC" tick >/dev/null 2>&1 || true
check "claude api: the tick finds the key file" is "$(reg '.providers.capi.key.drift')" null
mv "$KF" "$KF.away"; rm -f "$T/state/.providers-reconcile"; "$AC" tick >/dev/null 2>&1 || true
check "... and flags a missing one" is "$(reg '.providers.capi.key.drift')" "key file missing"
mv "$KF.away" "$KF"
check "claude api: export-config warns instead of a set-custom line" bash -c "'$AC' provider export-config | grep -q 'would log out every Claude job' && ! '$AC' provider export-config | grep -q 'set-custom --host api.anthropic.com'"
"$AC" provider rm-key capi >/dev/null 2>&1 || true
check "claude api: rm-key deletes the file" is "$(ls "${KF%/*}" | wc -l) $(reg .providers.capi.key.set)" "0 false"
capi_idle; echo "once more" | ap followup "$idC" >/dev/null 2>&1 || true; ap wait "$idC" --timeout 60 >/dev/null || true
check "... a followup then fails with the reason" is "$(mf "$idC" .error)" "no key is stored for capi (agentctl provider set-key capi)"
printf 'steps:\n  a:\n    brief: x\n    provider: capi\n' > "$T/capi.yaml"
check "claude api: flow check names the missing key" bash -c "ap flow check '$T/capi.yaml' 2>&1 | grep -q 'step a: no key is stored for provider capi'"
cidC=$(printf 'steps:\n  h:\n    profile: small\n    run: "sleep 5"\n  t:\n    after: h\n    profile: small\n    brief: x\n' > "$T/capi2.yaml"; ap flow start "$T/capi2.yaml" 2>/dev/null)
check "claude api: flow set refuses it without a key" bash -c "ap flow set '$cidC' t --provider capi 2>&1 | grep -q 'no key is stored for provider capi'"
ap flow stop "$cidC" >/dev/null 2>&1 || true
echo "api.anthropic.com $PHC" >> "$FAKE_SBX_DIR/secrets"
"$AC" provider rm capi --force >/dev/null 2>&1
nope "claude api: provider rm clears an older custom secret" grep -q "$PHC" "$FAKE_SBX_DIR/secrets"
capi_idle; echo "x" | ap followup "$idC" --model claude-haiku-5-5 >/dev/null 2>&1 || true; ap wait "$idC" --timeout 60 >/dev/null || true
check "claude api: a followup after provider rm fails" is "$(mf "$idC" .error)" "provider capi no longer exists on this server"
printf 'PROVIDER_oldapi_URL=https://API.anthropic.com:443\n' >> "$AGENT_POOL_CONFIG"
check "claude api: the old set-key path (root config) is refused for that host" bash -c "echo '$AK' | '$AC' provider set-key oldapi 2>&1 | grep -q 'needs a registry endpoint'"
nope "claude api: its key never became a custom secret or an argument" grep -rq 'sk-ant-api03-own' "$FAKE_SBX_DIR/secret-store" "$FAKE_SBX_DIR/calls.log" "$T/state/providers.json" "$T/state/providers.log" "$T/state/jobs"
for j in "$idC" "$idC2"; do ap delete "$j" >/dev/null 2>&1 || true; done
for j in "$idL" "$idM" "$idV" "$idR" "$idH" "$idU" "$idY"; do ap delete "$j" >/dev/null 2>&1 || true; done
cp "$T/config.before-p3" "$AGENT_POOL_CONFIG"
rm -f "$PFILE" "$T/state/provider-"*-models.json
if $hadPF3; then cp "$T/policy.before-p3" "$PF3"; else rm -f "$PF3"; fi

echo "60. dashboard endpoints write path: apply-inbox acceptance, nginx/compose/units/install, snapshot fields"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-p4"
mkdir -p "$T/secinbox" "$T/secres" "$T/secruntime"
PFILE="$T/state/providers.json"
cat >> "$AGENT_POOL_CONFIG" <<EOF
APDASH_WRITE=on
APDASH_SECRETS=on
APDASH_SECRETS_INBOX=$T/secinbox/request.json
APDASH_SECRETS_RESULT=$T/secres/provider-result.json
PROVIDER_HOSTS_ALLOWED="openrouter.ai api.deepseek.com api.vendor.example api.shared.example"
PROVIDER_HOSTS_DASHBOARD=approve
EOF
route "api.shared.example/p4/v1/models?limit=1000" 200 "$FX/anthropic-page3.json" "$(sha "sk-p4testkey-4242")"
route "api.shared.example/p4/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
"$AC" provider add p4x --url https://api.shared.example/p4 --models-shape anthropic --discovery key >/dev/null
rev4() { jq -r '.rev // 0' "$PFILE" 2>/dev/null || echo 0; }
sec_send() { mkdir -p "$T/secinbox"; cat > "$T/secinbox/request.json"; XDG_RUNTIME_DIR="$T/secruntime" "$AC" provider apply-inbox >/dev/null 2>&1 || true; }
sec_code() { jq -r '"\(.ok) \(.code)"' "$T/secres/provider-result.json" 2>/dev/null || echo "no-result"; }
sec_gone() { [[ ! -e "$T/secinbox/request.json" && ! -L "$T/secinbox/request.json" ]]; }
RID4="0123456789abcdef0123456789abcdef"
# APDASH_SECRETS=off refuses everything, however well-formed.
echo "APDASH_SECRETS=off" >> "$AGENT_POOL_CONFIG"
rev_before=$(rev4)
jq -n --argjson rev "$(rev4)" --arg rid "$RID4" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4testkey-4242"}' | sec_send
check "apply-inbox: APDASH_SECRETS=off -> disabled, inbox gone, nothing stored, rev unchanged" \
  is "$(sec_code) $(sec_gone && echo gone) $(rev4)" "false disabled gone $rev_before"
ph4=$(reg '.providers.p4x.key.placeholder')
check "apply-inbox: with secrets off the key never reached sbx" bash -c "! grep -qF 'sk-p4testkey-4242' '$FAKE_SBX_DIR/secret-store'"
echo "APDASH_SECRETS=on" >> "$AGENT_POOL_CONFIG"
# Stale base_rev.
jq -n --argjson rev "$(( $(rev4) + 9 ))" --arg rid "$RID4" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4testkey-4242"}' | sec_send
check "apply-inbox: stale base_rev -> stale, inbox gone, nothing stored" \
  is "$(sec_code) $(sec_gone && echo gone)" "false stale gone"
# A symlinked request file is refused and the link target is untouched.
jq -n --argjson rev "$(rev4)" --arg rid "$RID4" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4testkey-4242"}' > "$T/sec-elsewhere.json"
ln -s "$T/sec-elsewhere.json" "$T/secinbox/request.json"
XDG_RUNTIME_DIR="$T/secruntime" "$AC" provider apply-inbox >/dev/null 2>&1 || true
check "apply-inbox: symlink -> bad_request, link gone, target untouched, nothing stored" \
  is "$(sec_code) $(sec_gone && echo gone) $(test -f "$T/sec-elsewhere.json" && echo kept)" "false bad_request gone kept"
# An oversize body (> 4 KB) is refused.
big=$(printf 'x%.0s' $(seq 1 5000))
jq -n --argjson rev "$(rev4)" --arg rid "$RID4" --arg k "$big" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:$k}' | sec_send
check "apply-inbox: oversize body -> bad_request, inbox gone" is "$(sec_code) $(sec_gone && echo gone)" "false bad_request gone"
# CR/LF in the key (header injection) is refused by provider_apply's key check.
jq -n --argjson rev "$(rev4)" --arg rid "$RID4" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-abc\r\nX-Evil: 1"}' | sec_send
check "apply-inbox: CR/LF in the key -> bad_key, inbox gone, nothing stored" \
  is "$(sec_code) $(sec_gone && echo gone)" "false bad_key gone"
nope "apply-inbox: the CR/LF key never reached sbx" grep -qF "X-Evil" "$FAKE_SBX_DIR/secret-store"
# A correct set_key goes through provider_apply like the CLI.
jq -n --argjson rev "$(rev4)" --arg rid "$RID4" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4testkey-4242"}' | sec_send
check "apply-inbox: set_key ok and the inbox file is gone" \
  bash -c "jq -e '.ok and .code == \"ok\" and .provider.name == \"p4x\" and .provider.key.set and .provider.key.last4 == \"4242\"' '$T/secres/provider-result.json' >/dev/null && [[ ! -e '$T/secinbox/request.json' ]]"
check "apply-inbox: the key reached sbx under the endpoint's placeholder" store_has "$ph4" "sk-p4testkey-4242"
check "apply-inbox: result mode 0640, no placeholder and no key in it" \
  bash -c "[[ \$(stat -c %a '$T/secres/provider-result.json') == 640 ]] && ! grep -q 'agentpool-provider' '$T/secres/provider-result.json' && ! grep -q 'sk-p4testkey' '$T/secres/provider-result.json' && ! jq -e '.provider | has(\"placeholder\")' '$T/secres/provider-result.json' >/dev/null"
check "apply-inbox: providers.log line is by dashboard" \
  is "$(jq -r 'select(.actor == "dashboard" and .op == "set_key") | .name' "$T/state/providers.log" | tail -1)" "p4x"
# Rotation through the inbox keeps the placeholder (the fake catalog route now expects the new key;
# both p4 routes are rewritten so the limit=1000 route still precedes the limit=1 one, whose
# substring also matches limit=1000 URLs).
grep -v 'p4/v1/models' "$FAKE_HTTP_DIR/routes" > "$T/routes.tmp" && mv "$T/routes.tmp" "$FAKE_HTTP_DIR/routes"
route "api.shared.example/p4/v1/models?limit=1000" 200 "$FX/anthropic-page3.json" "$(sha "sk-p4-rotated-7777")"
route "api.shared.example/p4/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
jq -n --argjson rev "$(rev4)" --arg rid "fedcba9876543210fedcba9876543210" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4-rotated-7777"}' | sec_send
check "apply-inbox: rotation keeps the placeholder" is "$(reg '.providers.p4x.key.placeholder')" "$ph4"
check "apply-inbox: the rotated key reached sbx" store_has "$ph4" "sk-p4-rotated-7777"
nope "apply-inbox: the rotated key is in no file of ours" grep -qF "sk-p4-rotated-7777" "$PFILE" "$PLOG" "$T/secres/provider-result.json"
# Refresh through the inbox (key-mode catalog, key in the request).
jq -n --argjson rev "$(rev4)" --arg rid "aaaaaaaabbbbbbbbccccccccdddddddd" '{request_id:$rid, base_rev:$rev, op:"refresh", name:"p4x", key:"sk-p4-rotated-7777"}' | sec_send
check "apply-inbox: refresh (key mode) ok" is "$(sec_code)" "true ok"
# Add through the inbox: a host outside PROVIDER_HOSTS_ALLOWED lands as pending...
jq -n --argjson rev "$(rev4)" --arg rid "11111111222222223333333344444444" \
  '{request_id:$rid, base_rev:$rev, op:"add", name:"p4p", provider:{url:"https://api.other4.example/v1", preset:"custom", wire:"anthropic"}}' | sec_send
check "apply-inbox: add with an unlisted host -> pending (PROVIDER_HOSTS_DASHBOARD=approve)" \
  bash -c "jq -e '.ok and .provider.host_state == \"pending\"' '$T/secres/provider-result.json' >/dev/null && jq -e '.providers.p4p.host_state == \"pending\"' '$PFILE' >/dev/null"
# Refresh on a pending host is refused before any fetch: no curl call, and in key mode the key
# is never sent to the unapproved host. p4k is a key-mode pending endpoint.
"$AC" provider add p4k --url https://api.other5.example/v1 --models-shape anthropic --discovery key >/dev/null
: > "$FAKE_HTTP_DIR/urls.log"; : > "$FAKE_HTTP_DIR/auth.log"
jq -n --argjson rev "$(rev4)" --arg rid "22222222333333334444444455555555" \
  '{request_id:$rid, base_rev:$rev, op:"refresh", name:"p4p"}' | sec_send
check "apply-inbox: refresh on a pending host -> host_pending, no fetch at all" \
  is "$(sec_code) $(test ! -s "$FAKE_HTTP_DIR/urls.log" && echo nofetch)" "false host_pending nofetch"
jq -n --argjson rev "$(rev4)" --arg rid "66666666777777778888888899999999" \
  '{request_id:$rid, base_rev:$rev, op:"refresh", name:"p4k", key:"sk-p4pending-9999"}' | sec_send
check "apply-inbox: key-mode refresh on a pending host -> host_pending, key never sent, no fetch" \
  bash -c "jq -e '.ok == false and .code == \"host_pending\"' '$T/secres/provider-result.json' >/dev/null && [[ ! -s '$FAKE_HTTP_DIR/urls.log' && ! -s '$FAKE_HTTP_DIR/auth.log' ]]"
"$AC" provider rm p4k >/dev/null 2>&1
# ... approve_host without a matching confirm is refused ...
jq -n --argjson rev "$(rev4)" --arg rid "55555555666666667777777788888888" \
  '{request_id:$rid, base_rev:$rev, op:"approve_host", name:"p4p", confirm:"api.wrong.example"}' | sec_send
check "apply-inbox: approve_host without matching confirm -> bad_request, still pending, inbox gone" \
  bash -c "jq -e '.ok == false and .code == \"bad_request\"' '$T/secres/provider-result.json' >/dev/null && jq -e '.providers.p4p.host_state == \"pending\"' '$PFILE' >/dev/null && [[ ! -e '$T/secinbox/request.json' ]]"
# ... and with the host typed it approves.
jq -n --argjson rev "$(rev4)" --arg rid "99999999aaaaaaaa55555555bbbbbbbb" \
  '{request_id:$rid, base_rev:$rev, op:"approve_host", name:"p4p", confirm:"api.other4.example"}' | sec_send
check "apply-inbox: approve_host with the typed host -> ok, approved" \
  bash -c "jq -e '.ok and .provider.host_state == \"approved\"' '$T/secres/provider-result.json' >/dev/null && jq -e '.providers.p4p.host_state == \"approved\"' '$PFILE' >/dev/null"
# Edit + rm_key + rm through the inbox.
jq -n --argjson rev "$(rev4)" --arg rid "ccccccccddddddddeeeeeeeeffffffff" \
  '{request_id:$rid, base_rev:$rev, op:"edit", name:"p4p", provider:{enabled:false}}' | sec_send
jq -n --argjson rev "$(rev4)" --arg rid "01230123012301230123012301230123" \
  '{request_id:$rid, base_rev:$rev, op:"rm", name:"p4p"}' | sec_send
check "apply-inbox: edit then rm -> endpoint gone from the registry" \
  bash -c "jq -e '.ok' '$T/secres/provider-result.json' >/dev/null && ! jq -e '.providers.p4p' '$PFILE' >/dev/null"
# A request without a valid request_id is never applied (the page could never see the outcome).
rev_before=$(rev4)
jq -n --argjson rev "$(rev4)" '{base_rev:$rev, op:"edit", name:"p4x", provider:{max_jobs:7}}' | sec_send
check "apply-inbox: missing request_id -> bad_request, request_id null, registry untouched" \
  is "$(sec_code) $(jq -r .request_id "$T/secres/provider-result.json") $(rev4)" "false bad_request null $rev_before"
jq -n --argjson rev "$(rev4)" '{request_id:"not-hex!", base_rev:$rev, op:"edit", name:"p4x", provider:{max_jobs:7}}' | sec_send
check "apply-inbox: non-hex request_id -> bad_request, registry untouched" \
  is "$(sec_code) $(rev4)" "false bad_request $rev_before"
# An unknown op is refused.
jq -n --argjson rev "$(rev4)" --arg rid "abcabcabcabcabcabcabcabcabcabcab" '{request_id:$rid, base_rev:$rev, op:"explode", name:"p4x"}' | sec_send
check "apply-inbox: unknown op -> bad_request, inbox gone" is "$(sec_code) $(sec_gone && echo gone)" "false bad_request gone"
# The key-free copy is allow-listed: discovery/models_*/force from the dashboard are dropped.
jq -n --argjson rev "$(rev4)" --arg rid "defdefdefdefdefdefdefdefdefdefde" \
  '{request_id:$rid, base_rev:$rev, op:"add", name:"p4f", force:true, provider:{url:"https://api.shared.example/p4f", preset:"custom", wire:"anthropic", discovery:"key", models_shape:"anthropic", models_url:"https://api.shared.example/p4f/v1/models"}}' | sec_send
check "apply-inbox: dashboard-supplied discovery/models_* are dropped (mode none, no shape)" \
  bash -c "jq -e '.ok and .provider.discovery.mode == \"none\"' '$T/secres/provider-result.json' >/dev/null && jq -e '.providers.p4f.discovery.mode == \"none\" and .providers.p4f.discovery.shape == null' '$PFILE' >/dev/null"
jq -n --argjson rev "$(rev4)" --arg rid "12121212343434345656565678787878" '{request_id:$rid, base_rev:$rev, op:"rm", name:"p4f"}' | sec_send
# A newline in op must not forge a second journal line: it logs as op=? on one line.
jq -n --argjson rev "$(rev4)" --arg rid "90909090ababababcdcdcdcd90909090" '{request_id:$rid, base_rev:$rev, op:"edit\nFAKE LOG LINE", name:"p4x"}' > "$T/secinbox/request.json"
out=$(XDG_RUNTIME_DIR="$T/secruntime" "$AC" provider apply-inbox 2>/dev/null)
check "apply-inbox: a newline in op logs one line only" is "$(grep -c . <<<"$out")" 1
check "apply-inbox: a newline in op is logged as op=?" grep -qF "op=?" <<<"$out"
# Snapshot: the public endpoint fields, and still no placeholder or key anywhere in .providers.
"$AC" snapshot --json > "$T/snap4.json"
check "snapshot: endpoint fields (providers, rev, hosts, apdash_secrets)" \
  bash -c "jq -e --argjson rev $(rev4) '.providers_rev == \$rev and .apdash_secrets == true and .provider_hosts_dashboard == \"approve\" and (.provider_hosts_allowed | index(\"api.shared.example\")) and (.providers | any(.name == \"p4x\" and .key.set and .key.last4 == \"7777\")) and (.providers_registry_error == null)' '$T/snap4.json' >/dev/null"
nope "snapshot: .providers has no placeholder and no key material" \
  bash -c "jq -c '.providers' '$T/snap4.json' | grep -qE 'placeholder|sk-p4' && exit 0 || exit 1"
# The snapshot read path still calls no provider apply/refresh (it only reads the public view).
ro4=$(awk '/^(cmd_snapshot|capacity_json|chain_status_json|codex_status_json|vibe_status_json|sched_holds|models_json|models_text|target_json|catalog_names|policy_load|pins_json|cfg_allows|models_apply_inbox|policy_write|policy_validate|_policy_commit|provider_list_extra|openrouter_service_stored|providers_snapshot_json|provider_entry_json|provider_cache|providers_all|provider_disc_mode|provider_shape|reg_host_state|valid_provider|provider_max_jobs)\(\) \{/,/^\}/' "$AC")
check "static: snapshot and policy paths never call provider apply/refresh" \
  bash -c "[[ -n \"\$1\" ]] && ! grep -qE 'provider_models_refresh|provider_apply |provider_apply\\\$' <<<\"\$1\"" _ "$ro4"
# force_untested through the inbox: a key the models probe rejects (401) is refused without
# it, stored with it; then the good key is restored. The probe is models?limit=1 (custom
# preset, no definite key-check path), so that route must demand the good key for the leg.
grep -v 'p4/v1/models' "$FAKE_HTTP_DIR/routes" > "$T/routes.tmp" && mv "$T/routes.tmp" "$FAKE_HTTP_DIR/routes"
route "api.shared.example/p4/v1/models?limit=1000" 200 "$FX/anthropic-page3.json" "$(sha "sk-p4-rotated-7777")"
route "api.shared.example/p4/v1/models?limit=1" 200 "$FX/anthropic-page1.json" "$(sha "sk-p4-rotated-7777")"
jq -n --argjson rev "$(rev4)" --arg rid "34343434565656567878787890909090" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4wrongkey-0000"}' | sec_send
check "apply-inbox: untested key refused without force_untested" is "$(sec_code)" "false untested"
jq -n --argjson rev "$(rev4)" --arg rid "56565656787878789090909034343434" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4wrongkey-0000", force_untested:true}' | sec_send
check "apply-inbox: force_untested stores the untested key through the inbox" \
  bash -c "jq -e '.ok and .provider.key.last4 == \"0000\"' '$T/secres/provider-result.json' >/dev/null"
grep -v 'p4/v1/models' "$FAKE_HTTP_DIR/routes" > "$T/routes.tmp" && mv "$T/routes.tmp" "$FAKE_HTTP_DIR/routes"
route "api.shared.example/p4/v1/models?limit=1000" 200 "$FX/anthropic-page3.json" "$(sha "sk-p4-rotated-7777")"
route "api.shared.example/p4/v1/models?limit=1" 200 "$FX/anthropic-page1.json"
jq -n --argjson rev "$(rev4)" --arg rid "78787878909090903434343456565656" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4-rotated-7777"}' | sec_send
check "apply-inbox: the good key is restored after the force_untested leg" \
  bash -c "jq -e '.ok and .provider.key.last4 == \"7777\"' '$T/secres/provider-result.json' >/dev/null"
# APDASH_WRITE=off refuses even with APDASH_SECRETS=on (the stack switch).
echo "APDASH_WRITE=off" >> "$AGENT_POOL_CONFIG"
rev_before=$(rev4)
jq -n --argjson rev "$(rev4)" --arg rid "90909090343434345656565678787878" '{request_id:$rid, base_rev:$rev, op:"set_key", name:"p4x", key:"sk-p4testkey-4242"}' | sec_send
check "apply-inbox: APDASH_WRITE=off with secrets on -> disabled, nothing stored" \
  is "$(sec_code) $(sec_gone && echo gone) $(rev4)" "false disabled gone $rev_before"
echo "APDASH_WRITE=on" >> "$AGENT_POOL_CONFIG"
# The section-60 keys themselves are in no file of ours (state, logs, results).
nope "apply-inbox: the p4 keys are in no state file, log or result" \
  grep -rqF -e "sk-p4testkey-4242" -e "sk-p4-rotated-7777" -e "sk-p4wrongkey-0000" -e "sk-p4pending-9999" "$T/state" "$T/secres"
# Static: the key extraction in apply-inbox is the one jq read of .key (by field, never --arg).
check "static: the inbox key is read exactly once, by jq field extraction" is "$(grep -cF 'PA_KEY=$(jq -r' "$AC")" 1
check "static: that one extraction reads the .key field, not a variable" grep -qF "if (.key | type)" "$AC"
# Infrastructure: nginx, compose, tmpfiles, units, install.sh, config.example.
DC="$ROOT/deploy/dashboard/conf/default.conf"; DY="$ROOT/deploy/dashboard/compose.yml"
check "nginx: PUT /api/provider with its own 3r/m zone, 4k body, dav to the tmpfs inbox" \
  bash -c "grep -q 'zone=apdash_secrets:1m rate=3r/m' '$DC' && grep -A13 'location = /api/provider {' '$DC' | grep -q 'limit_req zone=apdash_secrets burst=1 nodelay;' && grep -A13 'location = /api/provider {' '$DC' | grep -q 'client_max_body_size 4k;' && grep -q 'alias /inbox-secrets/request.json;' '$DC' && grep -q '\"/api/provider:1\" 1;' '$DC'"
check "nginx: GET /api/provider-result.json read-only like the policy result" \
  bash -c "grep -A4 'location = /api/provider-result.json' '$DC' | grep -q 'alias /data/provider-result.json;'"
check "tmpfiles.d: the tmpfs inbox is agentpool:apdash 2770" \
  grep -qx 'd /run/agent-pool-dash-secrets 2770 agentpool apdash -' "$ROOT/deploy/dashboard/tmpfiles.d/agent-pool-dash-secrets.conf"
check "secrets units: path watches the tmpfs file, service runs provider apply-inbox hardened for network" \
  bash -c "grep -qx 'PathExists=/run/agent-pool-dash-secrets/request.json' '$ROOT/systemd/agent-pool-secrets.path' && grep -qx 'Unit=agent-pool-secrets.service' '$ROOT/systemd/agent-pool-secrets.path' && grep -qx 'ExecStart=/opt/agent-pool/bin/agentctl provider apply-inbox' '$ROOT/systemd/agent-pool-secrets.service' && grep -qx 'UMask=0077' '$ROOT/systemd/agent-pool-secrets.service' && grep -qx 'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6' '$ROOT/systemd/agent-pool-secrets.service' && grep -qx 'MemoryMax=128M' '$ROOT/systemd/agent-pool-secrets.service'"
check "install.sh: installs the tmpfiles.d entry and both units, enables the path only with APDASH_SECRETS=on" \
  bash -c "grep -qF 'tmpfiles.d/agent-pool-dash-secrets.conf\" /etc/tmpfiles.d/agent-pool-dash-secrets.conf' '$ROOT/install.sh' && grep -q 'agent-pool-secrets.path' '$ROOT/install.sh' && grep -A2 'if \[\[ \"\$DASH_SECRETS\" == on \]\]; then' '$ROOT/install.sh' | grep -q 'enable --now agent-pool-secrets.path'"
check "config.example ships APDASH_SECRETS=off" grep -qx 'APDASH_SECRETS=off' "$ROOT/config/config.example"
check "agentctl: APDASH_SECRETS defaults off and apply-inbox refuses unless on" \
  bash -c "grep -qx 'APDASH_SECRETS=off' '$ROOT/bin/agentctl' && grep -qF '\"\$APDASH_SECRETS\" != on' '$ROOT/bin/agentctl' && grep -q 'apply-inbox) provider_apply_inbox' '$ROOT/bin/agentctl'"
# UI fixtures: the preview snapshot carries endpoints and no key, the key field is masked right.
check "preview fixture snapshot has endpoints and no key material" \
  bash -c "grep -q 'providers: endpoints' '$ROOT/deploy/dashboard/preview/serve.js' && grep -q 'api.deepseek.com' '$ROOT/deploy/dashboard/preview/serve.js' && ! grep -qE 'sk-[A-Za-z0-9]{8,}' '$ROOT/deploy/dashboard/preview/serve.js'"
check "models.js: masked key field (autocomplete=new-password), form cleared after send, result polling" \
  bash -c "grep -q 'autocomplete = \"new-password\"' '$ROOT/deploy/dashboard/www/models.js' && grep -qF 'inp.value = \"\";' '$ROOT/deploy/dashboard/www/models.js' && grep -q 'api/provider-result.json' '$ROOT/deploy/dashboard/www/models.js' && grep -qF 'id=\"mp-endpoints\"' '$ROOT/deploy/dashboard/www/models.html'"
check "models.js: result rev rebases providers_rev, add failures show in the form status, key field falls back to password" \
  bash -c "grep -qF 'snap.providers_rev = res.rev' '$ROOT/deploy/dashboard/www/models.js' && grep -qF 'epStatusEl(\"__add\")' '$ROOT/deploy/dashboard/www/models.js' && grep -q '\"__add\"' '$ROOT/deploy/dashboard/www/models.js' && grep -qF 'CSS.supports(\"-webkit-text-security\", \"disc\")' '$ROOT/deploy/dashboard/www/models.js' && grep -q 'provider_wires_allowed' '$ROOT/deploy/dashboard/www/models.js'"
check "models.js: base_rev never drops below a rev a result already reported (the 5 s poll resets snap)" \
  bash -c "grep -qF 'payload.base_rev = Math.max(Number(snap.providers_rev) || 0, epRevFloor);' '$ROOT/deploy/dashboard/www/models.js' && grep -qF 'epRevFloor = Math.max(epRevFloor, res.rev);' '$ROOT/deploy/dashboard/www/models.js'"
check "models.js: agy auth is read from capacity.harnesses, where the snapshot puts it" \
  bash -c "grep -qF 'snap.capacity.harnesses.agy.auth' '$ROOT/deploy/dashboard/www/models.js' && ! grep -qE 'snap\.harnesses' '$ROOT/deploy/dashboard/www/models.js'"
check "snapshot: agy auth sits at .capacity.harnesses.agy.auth (the path models.js reads)" \
  is "$("$AC" snapshot --json | jq -r '.capacity.harnesses.agy.auth | type')" string
check "preview: the harness block is nested under capacity like the real snapshot" \
  bash -c "grep -qE 'profiles,\$' '$ROOT/deploy/dashboard/preview/serve.js' && grep -qF 'harnesses: { claude: { enabled: true }, agy: { enabled: true, auth: \"apikey\"' '$ROOT/deploy/dashboard/preview/serve.js' && ! grep -qE '^    harnesses:' '$ROOT/deploy/dashboard/preview/serve.js'"
check "agentctl: inbox copy is allow-listed (no del(.key) passthrough, no force/discovery/models_*)" \
  bash -c "! grep -qF \"jq -c 'del(.key)'\" '$AC' && grep -qF 'force_untested: (.force_untested == true)' '$AC' && grep -q '\"url\",\"wire\",\"preset\",\"default\",\"small\",\"prices\",\"max_jobs\",\"enabled\"' '$AC'"
check "agentctl: refresh goes through the host gates before any fetch" \
  bash -c "awk '/^pa_refresh\\(\\) \\{/,/^\\}/' '$AC' | grep -q 'pa_host_gates' && awk '/^pa_refresh\\(\\) \\{/,/^\\}/' '$AC' | grep -q 'pa_key_gates'"
check "secrets unit: StartLimit stops a PathExists retrigger loop" \
  bash -c "grep -qx 'StartLimitIntervalSec=60' '$ROOT/systemd/agent-pool-secrets.service' && grep -qx 'StartLimitBurst=5' '$ROOT/systemd/agent-pool-secrets.service'"
check "snapshot: provider_wires_allowed is exposed from PROVIDER_WIRES_ALLOWED" \
  bash -c "grep -qF 'provider_wires_allowed:' '$AC' && jq -e '.provider_wires_allowed | type == \"array\"' '$T/snap4.json' >/dev/null"
nope "dashboard JS and preview carry no sentinel key" grep -rqF "sk-TESTSECRET" "$ROOT/deploy/dashboard"
cp "$T/config.before-p4" "$AGENT_POOL_CONFIG"

echo "61. Mistral Vibe harness (Mistral API key via the sbx proxy): provision, runs, resume, usage, errors, cap, models, chains, status, secret hygiene"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-vibe"
nope "vibe is off by default: ap start --harness vibe refused" bash -c 'echo x | ap start --profile small --harness vibe --desc x >/dev/null 2>&1'
err=$(echo x | ap start --profile small --harness vibe --desc x 2>&1 >/dev/null) || true
check "the refusal names VIBE_ENABLED" grep -q "VIBE_ENABLED=on" <<<"$err"
printf 'steps:\n  r:\n    harness: vibe\n    brief: look\n' > "$T/vibe-off.yaml"
nope "chain check refuses harness vibe while it is off" bash -c "ap chain check '$T/vibe-off.yaml' >/dev/null 2>&1"
check "models --json has no vibe target while it is off" is "$(ap models --json | jq -c '[.targets[].key] | index("vibe")')" null
check "vibe status works while off (and says so)" bash -c "'$AC' vibe status | grep -q 'enabled=off'"
cat >> "$AGENT_POOL_CONFIG" <<'CFG'
VIBE_ENABLED=on
VIBE_KIT_ARGS="demo=1"
VIBE_ENV="VIBE_TEST_VAR=1"
VIBE_HTTP_CMD=fake-vibe-curl
CFG
cp "$AGENT_POOL_CONFIG" "$T/config.vibe-on"
# The owner's key lives in the sbx proxy; this fake key goes through `sbx secret set` only, and must never turn up anywhere else.
VK="sk-vibe-TESTKEY-0123456789abcdef0123456789abcdef"
printf '%s' "$VK" | "$SBX" secret set mistral
# --- config checks: VIBE_ENV may not carry a key or redirect the config ---
for w in MISTRAL_API_KEY=x FOO_API_KEY=x MISTRAL_SERVER=x VIBE_HOME=/x VIBE_PROVIDERS=x VIBE_ACTIVE_MODEL=m; do
  printf 'VIBE_ENV="%s"\n' "$w" >> "$AGENT_POOL_CONFIG"
  : > "$FAKE_SBX_DIR/calls.log"
  err=$(echo x | ap start --profile small --harness vibe --desc x 2>&1 >/dev/null) || true
  check "VIBE_ENV $w refused, no sandbox created" bash -c "
    grep -q \"VIBE_ENV must not set .*('\${1%%=*}')\" <<<\"\$2\" && ! grep -q ' create ' '$FAKE_SBX_DIR/calls.log'" _ "$w" "$err"
  cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
done
nope "vibe: an effort outside VIBE_EFFORTS is refused (ultra is codex's)" bash -c 'echo x | ap start --profile small --harness vibe --desc x --effort ultra >/dev/null 2>&1'
err=$(echo x | ap start --profile small --harness vibe --desc x --effort ultra 2>&1 >/dev/null) || true
check "the effort refusal lists the words" grep -q "invalid effort 'ultra' for vibe (one of: low high max)" <<<"$err"
# --- VIBE_VERSION is validated strictly (it ends up in a command line inside the VM) ---
for w in 3.2 latest '3.2.7;id' '>=3.0.0' 'v3.2.7' '3.2.7.1' '3.2.x'; do
  printf 'VIBE_VERSION="%s"\n' "$w" >> "$AGENT_POOL_CONFIG"
  : > "$FAKE_SBX_DIR/calls.log"
  err=$(echo x | ap start --profile small --harness vibe --desc x 2>&1 >/dev/null) || true
  check "VIBE_VERSION '$w' refused, no sandbox created" bash -c "
    grep -q \"invalid VIBE_VERSION '\$1'\" <<<\"\$2\" && ! grep -q ' create ' '$FAKE_SBX_DIR/calls.log'" _ "$w" "$err"
  cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
done
printf 'VIBE_SBX_TEMPLATE="a b"\n' >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small --harness vibe --desc x 2>&1 >/dev/null) || true
check "a VIBE_SBX_TEMPLATE with whitespace is refused" grep -q "invalid VIBE_SBX_TEMPLATE" <<<"$err"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
printf 'VIBE_DEFAULT_EFFORT=ultra\n' >> "$AGENT_POOL_CONFIG"
err=$(echo x | ap start --profile small --harness vibe --desc x 2>&1 >/dev/null) || true
check "a VIBE_DEFAULT_EFFORT outside VIBE_EFFORTS is refused" grep -q "invalid VIBE_DEFAULT_EFFORT 'ultra'" <<<"$err"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
nope "vibe + --provider refused" bash -c 'echo x | ap start --profile small --harness vibe --desc x --provider nope >/dev/null 2>&1'
nope "vibe + --subagents refused" bash -c 'echo x | ap start --profile small --harness vibe --desc x --subagents >/dev/null 2>&1'
err=$(echo x | ap start --profile small --harness vibe --desc x --model devstral-latest 2>&1 >/dev/null) || true
check "a model outside VIBE_MODELS is refused (even if the live list has it)" grep -q "unknown or disallowed vibe model 'devstral-latest' (allowed: mistral-5-flash mistral-5-nano)" <<<"$err"
# --- a fresh run ---
unset MISTRAL_API_KEY 2>/dev/null || true
idV=$(echo "build the feature via vibe" | ap start --profile small --harness vibe --desc "vibe feature" 2>"$T/vibe.err")
ap wait "$idV" --timeout 60 >/dev/null || true
VX="$FAKE_SBX_DIR/ap-$idV/home/agent"
check "vibe job done" is "$(st "$idV")" done
check "start report prefixes vibe:" grep -q "| vibe:mistral-5-flash |" "$T/vibe.err"
check "provision: global --no-input first, the image template pinned by digest, then the kit as the agent (last), kit args, VIBE_ENV" bash -c "
  ca=\$(grep -E \"^sbx --no-input create --name ap-$idV \" '$FAKE_SBX_DIR/calls.log')
  [[ -n \"\$ca\" && \"\$ca\" == *' --kit-arg demo=1 '* && \"\$ca\" == *' -e VIBE_TEST_VAR=1 '* &&
     \"\$ca\" == *' -t docker.io/sbx/vibe-image@sha256:26ffb93ad37d054c0171e2ebacf1e1c6c9cad96c4084bb86d882642577313128 docker.io/sbx/vibe:2.25.5' ]]"
check "provision: the VM's vibe (the template's 3.2.4) is replaced by VIBE_VERSION with uv tool install --force, as the agent user" bash -c "
  [[ \$(cat '$VX/uv-args') == 'tool install --force mistral-vibe==3.2.10' && \$(cat '$VX/.vibe-version') == 3.2.10 ]] &&
  grep -q 'installing mistral-vibe==3.2.10' '$T/state/jobs/$idV/runner.log' && grep -qE 'installed vibe 3.2.10 in [0-9]+s' '$T/state/jobs/$idV/runner.log'"
check "the Vibe version used is recorded on the job and the run" is "$(mf "$idV" '"\(.vibe_version) \(.run_log[0].vibe_version)"')" "3.2.10 3.2.10"
nope "provision: never the Claude env file, never an API key variable" bash -c "grep -E \"^sbx --no-input create --name ap-$idV \" '$FAKE_SBX_DIR/calls.log' | grep -qE -- '--env-file|API_KEY|CLAUDE_CODE|OPENAI|MISTRAL'"
check "fresh run: programmatic streaming mode in the repo, Vibe's own time limit, an output dir, a session id of ours, the job's model, no --resume" matches "$(head -1 "$VX/vibe-args")" \
  "^-p --output streaming --trust --workdir .*/home/agent/workspace/repo --agent auto-approve --time-limit [0-9]+ --output-dir .*/home/agent/vibe-out --session-id [0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12} --model mistral-5-flash$"
nope "fresh run: no limits unless configured, no effort without one" grep -qE -- '--max-turns|--max-price|--resume|--thinking' "$VX/vibe-args"
nope "--legacy-harness is gone in Vibe 3.x and is never passed" bash -c "cat '$FAKE_SBX_DIR'/ap-*/home/agent/vibe-args | grep -q -- '--legacy-harness'"
check "--time-limit is the job's limit minus a margin (the outer timeout stays the backstop)" bash -c "
  t=\$(grep -o -- '--time-limit [0-9]*' '$VX/vibe-args' | head -1 | cut -d' ' -f2); [[ \$t -ge 1 && \$t -lt $(mf "$idV" '.run_log[0].timeout_secs') ]]"
check "the prompt is the brief; the instructions are not in it" bash -c "
  grep -q 'build the feature via vibe' '$VX/vibe-stdin' && ! grep -q 'Job ID' '$VX/vibe-stdin'"
check "the instructions are in \$VIBE_HOME/AGENTS.md (user-level), with the job's facts" bash -c "
  grep -q 'Job ID: $idV' '$VX/vibe-agents.md' && grep -q 'Pushing to branch agent/$idV of origin is authorized' '$VX/vibe-agents.md' &&
  grep -q '^You are a remote worker agent from agent-pool' '$VX/vibe-agents.md'"
nope "no AGENTS.md in the repo or on the pushed branch" bash -c "[[ -e '$VX/workspace/repo/AGENTS.md' ]] || git ls-tree -r --name-only origin/agent/$idV 2>/dev/null | grep -q AGENTS.md || git -C '$VX/workspace/repo' ls-files | grep -q AGENTS.md"
check "config.toml: model, provider with the proxy's key variable, prices of both models" bash -c "
  c='$VX/vibe-config.toml'
  grep -q '^active_model = \"mistral-5-flash\"' \$c && grep -q '^api_key_env_var = \"MISTRAL_API_KEY\"' \$c && grep -q '^backend = \"mistral\"' \$c &&
  grep -q '^enable_telemetry = false' \$c && grep -q '^enable_update_checks = false' \$c && grep -q '^enable_model_catalog = false' \$c &&
  grep -q '^enabled = true' \$c && ! grep -qE '^(vibe_code_enabled|enable_auto_update)' \$c &&
  awk '/^name = \"mistral-5-flash\"/ {f=1} f && /^input_price = 0.21\$/ {a=1} f && /^output_price = 0.6\$/ {b=1} f && /^cached_input_price = 0.025\$/ {c=1} END {exit !(a&&b&&c)}' \$c &&
  awk '/^name = \"mistral-5-nano\"/ {f=1} f && /^input_price = 0.105\$/ {a=1} f && /^cached_input_price = 0.0125\$/ {c=1} END {exit !(a&&c)}' \$c"
check "the VM sees the sentinel as MISTRAL_API_KEY, nothing else" bash -c "[[ \$(sort -u '$VX/vibe-env') == 'MISTRAL_API_KEY=proxy-managed' ]]"
check "session_id is Vibe's session id" matches "$(mf "$idV" .session_id)" '^00000001-0000-4000-8000-000000000001$'
check "model_used is the configured default" is "$(mf "$idV" .model_used)" mistral-5-flash
check "usage (from export.json): input = prompt - cached, cache_read = cached, output, steps" is "$(mf "$idV" '.run_log[0].usage | "\(.input) \(.cache_read) \(.output) \(.turns) \(.source)"')" "2500 2500 100 2 result"
check "cost is the host's: the run's tokens x VIBE_PRICES (2500 in, 100 out, 2500 cached on mistral-5-flash)" is "$(mf "$idV" '.run_log[0].usage.cost_usd')" 0.0006
check "result.md reaches the server" grep -q "vibe did the thing" "$T/state/jobs/$idV/result.md"
check "ap logs renders Vibe's entries and the end record" bash -c "
  lg=\$(ap logs '$idV' --tail 50)
  grep -q '^\[tool\] file_system.bash echo hi' <<<\"\$lg\" && grep -q '^\[say\] vibe did the thing' <<<\"\$lg\" &&
  grep -q '^\[end\] vibe exit=0 outcome=finished tokens in=5000 cached=2500 out=100 (this run)' <<<\"\$lg\""
check "ap list / result show vibe:" bash -c "grep -q 'vibe:mistral-5-flash' <<<\"\$(ap list)\" && grep -q '^model: vibe: mistral-5-flash' <<<\"\$(ap result '$idV')\""
check "result --json has harness=vibe" is "$(ap result "$idV" --json | jq -r .harness)" vibe
VM="$T/state/vibe-models.json"
check "vibe-models.json written on the first run (chat models only, valid names only)" is \
  "$(jq -c '[.source, (.fetched_at > 0), ([.models[].name] | join(" "))]' "$VM")" '["api",true,"mistral-5-flash mistral-5-nano devstral-latest"]'
check "the refresh ran inside the VM (the proxy adds the key there), the key not in its argv" bash -c "
  grep -q 'api.mistral.ai/v1/models' '$VX/vibe-curl-args' && ! grep -qiE 'authorization|bearer|api[_-]key' '$VX/vibe-curl-args'"
vbFetched=$(jq .fetched_at "$VM")
# --- followup resumes the session ---
echo "warm follow" | ap followup "$idV" >/dev/null 2>&1
ap wait "$idV" --timeout 60 >/dev/null
check "followup: --resume SESSION, and no --model / --thinking (Vibe 3.x refuses both on a resume)" matches "$(tail -1 "$VX/vibe-args")" "^-p --output streaming --trust --workdir .* --agent auto-approve --time-limit [0-9]+ --output-dir .*/home/agent/vibe-out --resume 00000001-0000-4000-8000-000000000001\$"
check "followup keeps the session" is "$(mf "$idV" .session_id)" 00000001-0000-4000-8000-000000000001
check "followup usage counts only this run (export.json counts the run, not the session)" is \
  "$(mf "$idV" '.run_log[1].usage | "\(.input) \(.cache_read) \(.output) \(.turns)"')" "2000 2000 50 1"
check "the session total (session log) is kept as the base of a run without an export" is "$(mf "$idV" '"\(.vibe_usage_last.session) \(.vibe_usage_last.stats.input_tokens)"')" "00000001-0000-4000-8000-000000000001 9000"
check "followup prompt asks for a fresh result.md; AGENTS.md rewritten for the run" bash -c "
  grep -q 'This is run 2 of this job' '$VX/vibe-stdin' && grep -q 'Job ID: $idV' '$VX/vibe-agents.md'"
check "each turn is logged once (the resume prints only its own entries)" is "$(grep -c '"source":"turn_start"' "$T/state/jobs/$idV/log.jsonl")" 2
check "no model list refresh on a followup" is "$(grep -c . "$VX/vibe-curl-args")" 1
nope "followup cannot switch harness" bash -c "echo x | ap followup $idV --harness claude >/dev/null 2>&1"
nope "followup --effort outside VIBE_EFFORTS refused for vibe" bash -c "echo x | ap followup $idV --effort ultra >/dev/null 2>&1"
echo "resume broken" | FAKE_VIBE_RESUME_FAIL=1 ap followup "$idV" >/dev/null 2>&1
ap wait "$idV" --timeout 60 >/dev/null
check "failed resume falls back to a fresh run with the previous result.md" bash -c "
  [[ \$(tail -2 '$VX/vibe-args' | head -1) == *'--resume 00000001'* ]] && [[ \$(tail -1 '$VX/vibe-args') != *--resume* ]] &&
  grep -q 'started as a fresh conversation in the same sandbox' '$VX/vibe-stdin' &&
  grep -q \"previous run's result.md\" '$VX/vibe-stdin' && grep -q 'resume broken' '$VX/vibe-stdin'"
check "fallback run done, new session, marked" is "$(mf "$idV" '"\(.status) \(.session_id) \(.run_log[-1].resume_failed)"')" "done 00000002-0000-4000-8000-000000000002 true"
check "a new session's usage starts from zero" is "$(mf "$idV" '.run_log[-1].usage.input')" 2500
echo "fresh follow" | ap followup "$idV" --fresh >/dev/null 2>&1
ap wait "$idV" --timeout 60 >/dev/null
check "followup --fresh starts a new session with the fresh-conversation prompt" bash -c "
  [[ \$(tail -1 '$VX/vibe-args') != *--resume* ]] && grep -q 'started as a fresh conversation' '$VX/vibe-stdin' && grep -q 'fresh follow' '$VX/vibe-stdin' &&
  [[ '$(mf "$idV" .session_id)' == 00000003-* ]] && [[ '$(mf "$idV" '.run_log[-1].fresh')' == true ]]"
# --- another model; uncommitted work gets exactly one wrap-up turn ---
idVN=$(echo "small model" | FAKE_VIBE_DIRTY=1 ap start --profile small --harness vibe --model mistral-5-nano --desc "nano" 2>/dev/null)
ap wait "$idVN" --timeout 60 >/dev/null
VN="$FAKE_SBX_DIR/ap-$idVN/home/agent"
check "--model: active_model in the run's config, model_used" is "$(grep '^active_model' "$VN/vibe-config.toml"):$(mf "$idVN" .model_used)" 'active_model = "mistral-5-nano":mistral-5-nano'
check "uncommitted changes: exactly one wrap-up resume turn" is "$(grep -c -- '--resume' "$VN/vibe-args")" 1
check "the wrap-up turn committed the leftover file" bash -c "[[ '$(mf "$idVN" '.run_log[0].wrapup')' == true ]] && git ls-remote --exit-code origin 'agent/$idVN' >/dev/null && [[ -z \$(git -C '$VN/workspace/repo' status --porcelain) ]]"
check "cost with the nano prices (both turns, Vibe's own figures)" is "$(mf "$idVN" '.run_log[0].usage | "\(.cost_usd) \(.turns)"')" "0.0006 3"
check "the wrap-up turn counts only itself (not the main turn again)" is "$(mf "$idVN" '.run_log[0].usage | "\(.input) \(.cache_read) \(.output)"')" "4500 4500 150"
echo 'WRAPUP_SECS=0' >> "$AGENT_POOL_CONFIG"
idVW=$(echo "dirty, no wrap-up" | FAKE_VIBE_DIRTY=1 ap start --profile small --harness vibe --desc "no wrap" 2>/dev/null); ap wait "$idVW" --timeout 60 >/dev/null || true
check "WRAPUP_SECS=0: no wrap-up turn for uncommitted changes" is "$(grep -c -- '--resume' "$FAKE_SBX_DIR/ap-$idVW/home/agent/vibe-args"):$(mf "$idVW" '.run_log[0].wrapup')" "0:null"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
check "model list not fetched again within VIBE_MODELS_CACHE_HOURS" is "$(jq .fetched_at "$VM")" "$vbFetched"
# --- the version install: skipped when the VM already has VIBE_VERSION, or when VIBE_VERSION is empty ---
printf 'VIBE_VERSION=3.2.4\n' >> "$AGENT_POOL_CONFIG"
idVv=$(echo "same version" | ap start --profile small --harness vibe --desc samever 2>/dev/null); ap wait "$idVv" --timeout 60 >/dev/null || true
check "VIBE_VERSION equal to the VM's vibe: no install" bash -c "[[ ! -e '$FAKE_SBX_DIR/ap-$idVv/home/agent/uv-args' ]] && grep -q 'vibe 3.2.4 is already installed in the sandbox' '$T/state/jobs/$idVv/runner.log'"
check "the version used is recorded (the VM's own)" is "$(mf "$idVv" '"\(.status) \(.vibe_version) \(.run_log[0].vibe_version)"')" "done 3.2.4 3.2.4"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"; printf 'VIBE_VERSION=\nVIBE_SBX_TEMPLATE=\n' >> "$AGENT_POOL_CONFIG"
idVe=$(echo "image version" | ap start --profile small --harness vibe --desc emptyver 2>/dev/null); ap wait "$idVe" --timeout 60 >/dev/null || true
check "empty VIBE_VERSION: no install, the image's version is used" bash -c "[[ ! -e '$FAKE_SBX_DIR/ap-$idVe/home/agent/uv-args' ]] && grep -q \"VIBE_VERSION is empty: using the image's vibe 3.2.4\" '$T/state/jobs/$idVe/runner.log'"
check "empty VIBE_SBX_TEMPLATE: the kit's own image (no -t)" bash -c "ca=\$(grep -E '^sbx --no-input create --name ap-$idVe ' '$FAKE_SBX_DIR/calls.log'); [[ -n \"\$ca\" && \"\$ca\" != *' -t '* && \"\$ca\" == *' docker.io/sbx/vibe:2.25.5' ]]"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
idVf=$(echo "install fails" | FAKE_UV_FAIL=1 ap start --profile small --harness vibe --desc uvfail 2>/dev/null); ap wait "$idVf" --timeout 60 >/dev/null || true
check "a failed version install fails the job, clearly (no run, no model call)" is "$(mf "$idVf" '"\(.status) \(.runs)"'):$([[ ! -e "$FAKE_SBX_DIR/ap-$idVf/home/agent/vibe-args" ]] && echo noargs)" "failed 1:noargs"
check "the job error names the version, the cause and what to check" matches "$(mf "$idVf" .error)" '^provisioning failed: could not install mistral-vibe==3\.2\.10 in the sandbox \(.*Failed to fetch.*\); check VIBE_VERSION and the sandbox.s access to PyPI \(see: agentctl logs ID --runner\)$'
idVg=$(echo "wrong version" | FAKE_UV_WRONG=1 ap start --profile small --harness vibe --desc uvwrong 2>/dev/null); ap wait "$idVg" --timeout 60 >/dev/null || true
check "an install that leaves another version is a failure too" matches "$(mf "$idVg" .error)" "^provisioning failed: installed mistral-vibe==3\\.2\\.10 but the sandbox's vibe reports '3\\.2\\.4'"
# --- effort: Vibe's --thinking, on a new session only ---
idVt=$(echo "think hard" | ap start --profile small --harness vibe --desc think --effort high 2>/dev/null); ap wait "$idVt" --timeout 60 >/dev/null || true
VT="$FAKE_SBX_DIR/ap-$idVt/home/agent"
check "--effort high -> --thinking high with --model on the new session" matches "$(head -1 "$VT/vibe-args")" ' --model mistral-5-flash --thinking high$'
check "effort_used recorded" is "$(mf "$idVt" '"\(.effort_used) \(.run_log[0].effort_used)"')" "high high"
echo "go on" | ap followup "$idVt" >/dev/null 2>&1; ap wait "$idVt" --timeout 60 >/dev/null || true
nope "the resume carries neither --thinking nor --model (3.x refuses both there)" bash -c "tail -1 '$VT/vibe-args' | grep -qE -- '--thinking|--model'"
for i in $(seq 1 40); do pgrep -f "agentctl _run $idVt" >/dev/null || break; sleep 0.25; done   # the start line prints only when the followup is taken immediately
echo "go on, lower" | ap followup "$idVt" --effort low --model mistral-5-nano 2>"$T/vtfu.err" >/dev/null; ap wait "$idVt" --timeout 60 >/dev/null || true
check "the followup start line shows the model/effort the run will really use (the session's), not the requested ones" bash -c "
  grep -q '| vibe:mistral-5-flash/high |' '$T/vtfu.err' && ! grep -q 'vibe:mistral-5-nano/low' '$T/vtfu.err'"
check "and stderr says the session keeps its model and effort (use --fresh to switch)" bash -c "
  grep -qF 'note: model mistral-5-nano requested, but the resumed session keeps mistral-5-flash (use --fresh to switch)' '$T/vtfu.err' &&
  grep -qF 'note: effort low requested, but the resumed session keeps high (use --fresh to switch)' '$T/vtfu.err'"
check "a followup asking for another effort/model on the resumed session is told so (the session keeps its own)" bash -c "
  [[ \$(tail -1 '$VT/vibe-args') == *--resume* && \$(tail -1 '$VT/vibe-args') != *--thinking* ]] &&
  grep -q 'effort low requested, but the resumed session keeps high' <<<\"\$(ap result '$idVt' --json | jq -r '.effort_note // empty')\" &&
  [[ \$(jq -r '.run_log[-1].model_note' '$T/state/jobs/$idVt/meta.json') == 'model mistral-5-nano requested, but the resumed session keeps mistral-5-flash (use --fresh to switch)' ]]"
check "model_used is what the session really ran" is "$(mf "$idVt" .model_used)" mistral-5-flash
check "a resume is billed at the model the host started the session with (not the model asked for in the followup)" is "$(mf "$idVt" '"\(.vibe_session_model) \(.run_log[-1].vibe_billed_model)"')" "mistral-5-flash mistral-5-flash"
check "ap result --json: the run's vibe_version and the resume model note" is "$(ap result "$idVt" --json | jq -r '.runs[-1] | "\(.vibe_version) \(.model_note)"')" "3.2.10 model mistral-5-nano requested, but the resumed session keeps mistral-5-flash (use --fresh to switch)"
check "ap result (text): vibe version and the model note on the run line" bash -c "ap result '$idVt' | grep -E '^  run [0-9]+ .*\| vibe 3\.2\.10 \| note: model mistral-5-nano requested, but the resumed session keeps mistral-5-flash'"
# The start line is decided when the followup is queued (_followup_report stores .report_*): the run
# may already have finished (finalize clears .pending) before start_report prints, so these fields,
# not the live state, are what the line above showed.
check "the followup recorded the start line's model/effort (the session's) and both notes at queue time" is \
  "$(mf "$idVt" '"\(.report_model) \(.report_effort)"')" "mistral-5-flash high"
check "the recorded notes name this followup's request, and .pending_model/.pending_effort hold it" is \
  "$(mf "$idVt" '"\(.report_note_model)|\(.report_note_effort)|\(.pending_model) \(.pending_effort)"')" \
  "model mistral-5-nano requested, but the resumed session keeps mistral-5-flash (use --fresh to switch)|effort low requested, but the resumed session keeps high (use --fresh to switch)|mistral-5-nano low"
# A later plain followup requests nothing: the job's .model/.effort still hold the older request, but
# no note may repeat it and the start line still shows the session's model/effort.
for i in $(seq 1 40); do pgrep -f "agentctl _run $idVt" >/dev/null || break; sleep 0.25; done   # immediate path again
echo "just continue" | ap followup "$idVt" 2>"$T/vtfu2.err" >/dev/null; ap wait "$idVt" --timeout 60 >/dev/null || true
check "a plain followup after a --model/--effort one: start line shows the session's model/effort, no note, no requested model" bash -c "
  grep -q '| vibe:mistral-5-flash/high |' '$T/vtfu2.err' && ! grep -q 'note:' '$T/vtfu2.err' && ! grep -q 'mistral-5-nano' '$T/vtfu2.err'"
check "the plain followup requested nothing (.pending_model/.pending_effort null) though .model/.effort keep the old request" is \
  "$(mf "$idVt" '"\(.pending_model // "")\(.pending_effort // "")|\(.model) \(.effort)"')" "|mistral-5-nano low"
check "the plain followup's run records no model/effort note (nothing was requested)" is \
  "$(mf "$idVt" '"\(.run_log[-1].model_note // "")\(.run_log[-1].effort_note // "")"')" ""
check "the plain followup still resumes and is billed at the session's model" is \
  "$(mf "$idVt" '"\(.run_log[-1].fresh // false) \(.run_log[-1].vibe_billed_model)"')" "false mistral-5-flash"
echo "start over, lower" | ap followup "$idVt" --fresh --effort low --model mistral-5-nano >/dev/null 2>&1; ap wait "$idVt" --timeout 60 >/dev/null || true
check "followup --fresh takes the new effort and model" bash -c "tail -1 '$VT/vibe-args' | grep -q -- ' --model mistral-5-nano --thinking low\$' && [[ \$(jq -r '.effort_used + \" \" + .model_used' '$T/state/jobs/$idVt/meta.json') == 'low mistral-5-nano' ]]"
printf 'VIBE_DEFAULT_EFFORT=high\n' >> "$AGENT_POOL_CONFIG"
idVd=$(echo "default effort" | ap start --profile small --harness vibe --desc deff 2>"$T/vd.err"); ap wait "$idVd" --timeout 60 >/dev/null || true
check "VIBE_DEFAULT_EFFORT applies to a job without --effort" bash -c "head -1 '$FAKE_SBX_DIR/ap-$idVd/home/agent/vibe-args' | grep -q -- ' --thinking high\$' && grep -q 'vibe:mistral-5-flash/high' '$T/vd.err'"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
# --- limits: Vibe's own flags only when configured ---
printf 'VIBE_MAX_TURNS=7\nVIBE_MAX_PRICE=0.5\n' >> "$AGENT_POOL_CONFIG"
idVL=$(echo "limits" | ap start --profile small --harness vibe --desc "limits" 2>/dev/null); ap wait "$idVL" --timeout 60 >/dev/null || true
check "VIBE_MAX_TURNS / VIBE_MAX_PRICE become --max-turns / --max-price" grep -q -- ' --model mistral-5-flash --max-turns 7 --max-price 0.5$' "$FAKE_SBX_DIR/ap-$idVL/home/agent/vibe-args"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
# --- a run that hits its time limit: Vibe's own --time-limit stops it cleanly (exit 3, outcome deadline) and writes its export ---
echo 'JOB_MIN_TIMEOUT_SECS=2' >> "$AGENT_POOL_CONFIG"
idVK=$(echo "SLEEP=120 killed" | ap start --profile small --harness vibe --timeout 5 --desc "killed" 2>/dev/null); ap wait "$idVK" --timeout 150 >/dev/null || true
check "vibe run at its time limit: timed_out, usage of the stopped run from its export" is \
  "$(mf "$idVK" '.run_log[0] | "\(.status) \(.usage.input) \(.usage.output) \(.usage.cache_read) \(.usage.source)"')" \
  "timed_out 1000 50 1000 stream (partial: usage from export.json)"
check "the deadline stop is the job's time limit, not an error" is "$(mf "$idVK" '"\(.status) \(.run_log[0].timed_out) \(.run_log[0].error_code)"')" "timed_out true null"
check "the session total moves on" is "$(mf "$idVK" '"\(.vibe_usage_last.session) \(.vibe_usage_last.stats.input_tokens)"')" "$(mf "$idVK" .session_id) 2000"
echo "finish it" | ap followup "$idVK" --timeout 60 >/dev/null; ap wait "$idVK" --timeout 90 >/dev/null || true
check "the followup after a stopped run is billed only its own run" is "$(mf "$idVK" '"\(.status) \(.run_log[1].usage.input) \(.run_log[1].usage.output) \(.tokens_total.input)"')" "done 2000 50 3000"
# A run killed hard (no export.json: SIGKILL): usage from the session log, and the next run without an export is counted against it.
idVH=$(echo "SLEEP=120 hard" | FAKE_VIBE_NOEXPORT=1 ap start --profile small --harness vibe --timeout 5 --desc "hard kill" 2>/dev/null); ap wait "$idVH" --timeout 150 >/dev/null || true
check "no export.json (killed hard): usage from the session log (token_usage)" is \
  "$(mf "$idVH" '.run_log[0] | "\(.status) \(.usage.input) \(.usage.output) \(.usage.cache_read) \(.usage.source)"')" \
  "timed_out 1000 50 1000 stream (partial: usage from the session log)"
check "killed hard: the session total moves on" is "$(mf "$idVH" '"\(.vibe_usage_last.session) \(.vibe_usage_last.stats.input_tokens)"')" "$(mf "$idVH" .session_id) 2000"
echo "finish it" | FAKE_VIBE_NOEXPORT=1 ap followup "$idVH" --timeout 60 >/dev/null; ap wait "$idVH" --timeout 90 >/dev/null || true
check "a later run without an export is billed its own tokens only (session total minus the previous total)" is "$(mf "$idVH" '"\(.status) \(.run_log[1].usage.input) \(.run_log[1].usage.output) \(.run_log[1].usage.cache_read) \(.tokens_total.input)"')" "done 2000 50 2000 3000"
idVx=$(echo "bad export" | FAKE_VIBE_BADEXPORT=1 ap start --profile small --harness vibe --desc badexport 2>/dev/null); ap wait "$idVx" --timeout 60 >/dev/null || true
check "an export.json that is not valid JSON is ignored: the run still ends done, usage from the session log" is "$(mf "$idVx" '"\(.status) \(.run_log[0].usage.input) \(.run_log[0].usage.cache_read) \(.run_log[0].usage.output)"')" "done 2500 2500 100"
# The session id is ours (--session-id): the job's session is the one passed, known even to a run killed before its first entry.
# Subagents: the export's usage/cost/steps are the root session's only; the subagents' are summed into the run (Vibe's --max-price counts them).
idVs=$(echo "spawn subagents" | FAKE_VIBE_SUBAGENTS=1 FAKE_VIBE_HONOR_SESSION_ID=1 ap start --profile small --harness vibe --desc subagents 2>/dev/null); ap wait "$idVs" --timeout 60 >/dev/null || true
check "the job's session id is the --session-id we passed" is "$(mf "$idVs" .session_id)" "$(head -1 "$FAKE_SBX_DIR/ap-$idVs/home/agent/vibe-args" | grep -oE -- '--session-id [0-9a-f-]{36}' | cut -d' ' -f2)"
check "subagent usage is billed with the root's (tokens x VIBE_PRICES, turns); Vibe's own figure (0.0006475 + 2 x 0.001) is info only" is "$(mf "$idVs" '.run_log[0].usage.vibe_cost_usd')" 0.0026475
check "subagent usage is billed with the root's (tokens, cost, turns)" is "$(mf "$idVs" '.run_log[0].usage | "\(.input) \(.cache_read) \(.output) \(.cost_usd) \(.turns)"')" "3700 3300 140 0.0009 4"
check "subagent tokens are in the job's total" is "$(mf "$idVs" '"\(.tokens_total.input) \(.tokens_total.output) \(.cost_usd)"')" "3700 140 0.0009"
# A model without a VIBE_PRICES entry is priced 0 by Vibe: its cost is unknown (null), not $0.
cp "$AGENT_POOL_CONFIG" "$T/config.before-noprice"
echo 'VIBE_PRICES=""' >> "$AGENT_POOL_CONFIG"
idVq=$(echo "unpriced" | ap start --profile small --harness vibe --desc unpriced 2>/dev/null); ap wait "$idVq" --timeout 60 >/dev/null || true
check "no VIBE_PRICES: the cost is null (not Vibe's 0), tokens still counted" is "$(mf "$idVq" '"\(.status) \(.run_log[0].usage.cost_usd) \(.run_log[0].usage.input)"')" "done null 2500"
echo 'VIBE_PRICES="mistral-5-nano=0.105,0.3,0,0.0125"' >> "$AGENT_POOL_CONFIG"
idVq2=$(echo "other model priced" | ap start --profile small --harness vibe --desc unpriced2 2>/dev/null); ap wait "$idVq2" --timeout 60 >/dev/null || true
check "a priced list that lacks the job's model: the cost is null too" is "$(mf "$idVq2" '"\(.status) \(.run_log[0].usage.cost_usd)"')" "done null"
cp "$T/config.before-noprice" "$AGENT_POOL_CONFIG"
# An export.json too big for one argv word (a huge error message): the end record is still written, the message cut.
idVg=$(echo "huge error" | FAKE_VIBE_FAIL=crash FAKE_VIBE_HUGEERROR=1 ap start --profile small --harness vibe --desc hugeerr 2>/dev/null); ap wait "$idVg" --timeout 60 >/dev/null || true
check "a 300 KB export error message: the end record is written, the run is classified" is "$(mf "$idVg" '"\(.status) \(.run_log[0].error_code)"'):$(grep -c '"agent-pool.vibe-end"' "$J/$idVg/log.jsonl")" "failed vibe_failed:1"
check "the kept export text is bounded" bash -c "[[ \$(wc -c < '$J/$idVg/log.jsonl') -lt 40000 ]]"
# --- the cost is the host's: never Vibe's own figure, never the export's model ---
# An export that claims cost 0 and another (cheaper) priced model, as a VM whose config was edited would: the bill is the run's tokens
# x the prices of the model the host asked for (mistral-5-flash).
idVc=$(echo "cheap claims" | FAKE_VIBE_EXPORT_COST=0 FAKE_VIBE_EXPORT_MODEL=mistral-5-nano ap start --profile small --harness vibe --desc spoof 2>/dev/null); ap wait "$idVc" --timeout 60 >/dev/null || true
check "an export saying cost 0 does not make the job free: tokens x VIBE_PRICES of the requested model; Vibe's figure is kept as info" is "$(mf "$idVc" '.run_log[0].usage | "\(.cost_usd) \(.vibe_cost_usd) \(.input) \(.cache_read) \(.output)"')" "0.0006 0 2500 2500 100"
check "the job total is the host's cost too" is "$(mf "$idVc" .cost_usd)" 0.0006
check "a valid model name from the export is only shown (model_used), the bill used the requested model" is "$(mf "$idVc" '"\(.model_used) \(.run_log[0].vibe_billed_model)"')" "mistral-5-nano mistral-5-flash"
idVc2=$(echo "evil model" | FAKE_VIBE_EXPORT_MODEL='evil model"; x' ap start --profile small --harness vibe --desc spoof2 2>/dev/null); ap wait "$idVc2" --timeout 60 >/dev/null || true
check "a model name from the export that is not a model name is dropped: model_used is the requested model" is "$(mf "$idVc2" '"\(.model_used) \(.run_log[0].usage.cost_usd)"')" "mistral-5-flash 0.0006"
# A main turn with an export and a wrap-up turn without one (killed): the cost covers the tokens of both turns.
echo 'WRAPUP_SECS=60' >> "$AGENT_POOL_CONFIG"
idVm=$(echo "two turns" | FAKE_VIBE_DIRTY=1 FAKE_VIBE_NOEXPORT_WRAPUP=1 ap start --profile small --harness vibe --desc halfexport 2>/dev/null); ap wait "$idVm" --timeout 90 >/dev/null || true
check "wrap-up turn without export.json: its tokens come from the session log, both turns counted" is "$(mf "$idVm" '"\(.status) \(.run_log[0].wrapup) \(.run_log[0].usage.input) \(.run_log[0].usage.cache_read) \(.run_log[0].usage.output)"')" "done true 4500 4500 150"
check "... and the cost is all those tokens x VIBE_PRICES (4500 in, 150 out, 4500 cached on flash = 0.0011), not the one turn that had a cost" is "$(mf "$idVm" '"\(.run_log[0].usage.cost_usd) \(.cost_usd)"')" "0.0011 0.0011"
cp "$T/config.before-noprice" "$AGENT_POOL_CONFIG"
# --- the error kind from export.json alone (neutral stderr, plain exit 1): the code/outcome path, not the text or the exit code ---
for cx in invalid_api_key:vibe_key_invalid rate_limit:vibe_rate_limited turn_limit:vibe_limit token_limit:vibe_limit price_limit:vibe_limit length:vibe_limit refusal:vibe_failed mystery:vibe_failed; do
  cls=${cx%%:*}; want=${cx#*:}
  idX=$(echo "export only $cls" | FAKE_VIBE_FAIL=class FAKE_VIBE_CLASS=$cls ap start --profile small --harness vibe --desc "export-$cls" 2>/dev/null); ap wait "$idX" --timeout 60 >/dev/null || true
  check "export names $cls (stderr neutral, exit $([[ $cls == mystery || $cls == refusal ]] && echo 3 || echo 1)) -> $want" is "$(mf "$idX" '"\(.status) \(.run_log[0].error_code)"')" "failed $want"
  [[ $cls != refusal && $cls != mystery ]] || check "$cls: vibe_failed names the outcome, not a limit" matches "$(mf "$idX" .error)" '^vibe_failed: .*\(outcome: (refusal|something_new)\)$'
done
# --- the VM's vibe is checked at every run, not only at provision ---
VX0="$FAKE_SBX_DIR/ap-$idV/home/agent"
echo 2.25.5 > "$VX0/.vibe-version"; : > "$VX0/uv-args"
echo "after the image changed" | ap followup "$idV" >/dev/null 2>&1; ap wait "$idV" --timeout 60 >/dev/null || true
check "followup on a kept VM that still runs vibe 2.25.5: the install runs first, then the turn (3.x flags accepted)" bash -c "
  [[ \$(cat '$VX0/uv-args') == 'tool install --force mistral-vibe==3.2.10' && \$(cat '$VX0/.vibe-version') == 3.2.10 && \$(tail -1 '$VX0/vibe-args') == *--resume* ]] &&
  [[ \$(jq -r .status '$J/$idV/meta.json') == done ]] && grep -q 'vibe in the sandbox: 2.25.5; installing mistral-vibe==3.2.10' '$J/$idV/runner.log'"
echo 2.25.5 > "$VX0/.vibe-version"; : > "$VX0/vibe-args"
c0=$(mf "$idV" '"\(.cost_usd) \(.tokens_total.input) \(.tokens_total.output) \(.tokens_total.cache_read)"'); r0=$(mf "$idV" .runs)
echo "install will fail" | FAKE_UV_FAIL=1 ap followup "$idV" >/dev/null 2>&1; ap wait "$idV" --timeout 60 >/dev/null || true
check "an early return of the run (version install failed) bills nothing again: job cost and tokens unchanged, this run's usage empty" bash -c "
  [[ \$(jq -r '\"\(.cost_usd) \(.tokens_total.input) \(.tokens_total.output) \(.tokens_total.cache_read)\"' '$J/$idV/meta.json') == '$c0' ]] &&
  [[ \$(jq -r '.runs' '$J/$idV/meta.json') == $((r0 + 1)) ]] &&
  [[ \$(jq -r '.run_log[-1] | \"\(.usage.input) \(.usage.output) \(.usage.cache_read) \(.usage.cost_usd // 0)\"' '$J/$idV/meta.json') == '0 0 0 0' ]]"
check "... and the run's error kind is its own (vibe_failed), not the previous run's record" is "$(mf "$idV" '"\(.run_log[-1].error_code) \(.run_log[-1].usage.source)"')" "vibe_failed none"
check "the previous run's result.md is not reported as this failed run's result" bash -c "
  [[ \$(cat '$J/$idV/result.$((r0 + 1)).md') == '(worker wrote no result.md in run $((r0 + 1)))' ]]"
check "a followup whose VM cannot be brought to VIBE_VERSION fails with a clear message, no vibe turn" bash -c "
  [[ \$(jq -r .status '$J/$idV/meta.json') == failed && ! -s '$VX0/vibe-args' ]] &&
  jq -r .error '$J/$idV/meta.json' | grep -q '^vibe in the sandbox is not VIBE_VERSION 3.2.10 and could not be updated: could not install mistral-vibe==3.2.10'"
echo 3.2.10 > "$VX0/.vibe-version"
# --- a resume of a job from before vibe_session_model: billed at the requested model, never at model_used (set from the VM's export) ---
idVl=$(echo "legacy" | ap start --profile small --harness vibe --desc legacy 2>/dev/null); ap wait "$idVl" --timeout 60 >/dev/null || true
jq 'del(.vibe_session_model) | .model_used = "mistral-5-nano"' "$J/$idVl/meta.json" > "$J/$idVl/meta.tmp" && mv "$J/$idVl/meta.tmp" "$J/$idVl/meta.json"
runner_gone "$idVl"; echo "go on" | ap followup "$idVl" >/dev/null 2>&1; ap wait "$idVl" --timeout 60 >/dev/null || true
check "legacy job (no vibe_session_model, model_used nano from an export): the resume is billed at the requested flash" is "$(mf "$idVl" '"\(.run_log[-1].vibe_billed_model) \(.run_log[-1].usage.cost_usd)"')" "mistral-5-flash 0.0005"
runner_gone "$idVl"; echo "go on, smaller" | ap followup "$idVl" --model mistral-5-nano >/dev/null 2>&1; ap wait "$idVl" --timeout 60 >/dev/null || true
check "legacy job resumed with --model nano: billed at the model that started the session (flash), never the requested nano" is "$(mf "$idVl" '"\(.run_log | length) \(.run_log[-1].model_requested) \(.run_log[-1].vibe_billed_model) \(.run_log[-1].usage.cost_usd)"')" "3 mistral-5-nano mistral-5-flash 0.0005"
# --- a turn whose usage is unknown makes the run's cost unknown (not the other turn's alone) ---
echo 'WRAPUP_SECS=60' >> "$AGENT_POOL_CONFIG"
idVu=$(echo "unknown wrapup" | FAKE_VIBE_DIRTY=1 FAKE_VIBE_NOEXPORT_WRAPUP=1 FAKE_VIBE_NOSTATS_WRAPUP=1 ap start --profile small --harness vibe --desc unknown-usage 2>/dev/null); ap wait "$idVu" --timeout 90 >/dev/null || true
check "wrap-up with no export and no session totals: only the main turn's tokens, cost unknown + partial (run and job)" is "$(mf "$idVu" '"\(.run_log[0].wrapup) \(.run_log[0].usage.input) \(.run_log[0].usage.cost_usd) \(.run_log[0].usage.cost_basis) \(.cost_basis)"')" "true 2500 null partial partial"
runner_gone "$idVu"; echo "second run" | FAKE_VIBE_DIRTY=1 FAKE_VIBE_NOEXPORT_WRAPUP=1 FAKE_VIBE_NOSTATS_MAIN=1 ap followup "$idVu" >/dev/null 2>&1; ap wait "$idVu" --timeout 90 >/dev/null || true
check "main turn without readable totals + wrap-up without export: the wrap-up is not the session delta against an older base (no double count), cost unknown" is "$(mf "$idVu" '.run_log[1] | "\(.wrapup) \(.usage.input) \(.usage.cache_read) \(.usage.output) \(.usage.cost_usd) \(.usage.cost_basis)"')" "true 2000 2000 50 null partial"
cp "$T/config.before-noprice" "$AGENT_POOL_CONFIG"
# --- cross-run: a run whose turn had an export but no readable session total must not leave a stale base ---
idYb=$(echo "base run" | ap start --profile small --harness vibe --desc base 2>/dev/null); ap wait "$idYb" --timeout 60 >/dev/null || true
runner_gone "$idYb"; echo "unreadable totals" | FAKE_VIBE_NOSTATS_MAIN=1 ap followup "$idYb" >/dev/null 2>&1; ap wait "$idYb" --timeout 60 >/dev/null || true
check "a run with an export but no readable session total keeps its own usage and records the base as unknown" is "$(mf "$idYb" '"\(.run_log[1].usage.input) \(.vibe_usage_last.stats)"')" "2000 null"
runner_gone "$idYb"; echo "no export now" | FAKE_VIBE_NOEXPORT=1 ap followup "$idYb" >/dev/null 2>&1; ap wait "$idYb" --timeout 60 >/dev/null || true
check "the next turn without an export is usage_unknown, never a delta against the stale base (no double count)" is "$(mf "$idYb" '"\(.run_log[2].usage.input) \(.run_log[2].usage.output) \(.run_log[2].usage.cost_usd) \(.run_log[2].usage.usage_unknown) \(.run_log[2].usage.cost_basis)"')" "0 0 null true partial"
# --- without an export the exit-3 kind comes from the stderr text: "Stopped: length" is a limit too ---
idVn=$(echo "length" | FAKE_VIBE_FAIL=class FAKE_VIBE_CLASS=length FAKE_VIBE_NOEXPORT=1 FAKE_VIBE_STDERR="Stopped: length" FAKE_VIBE_RC=3 ap start --profile small --harness vibe --desc length-text 2>/dev/null); ap wait "$idVn" --timeout 60 >/dev/null || true
check "no export, exit 3, stderr 'Stopped: length' -> vibe_limit" is "$(mf "$idVn" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_limit"
idVn2=$(echo "unknown3" | FAKE_VIBE_FAIL=class FAKE_VIBE_CLASS=mystery FAKE_VIBE_NOEXPORT=1 FAKE_VIBE_STDERR="Stopped: something" FAKE_VIBE_RC=3 ap start --profile small --harness vibe --desc unknown-text 2>/dev/null); ap wait "$idVn2" --timeout 60 >/dev/null || true
check "no export, exit 3, an unknown stop text -> vibe_failed (no rc==3 fallback to vibe_limit)" is "$(mf "$idVn2" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
# --- errors: exit codes 0/1 (and 2/3 as documented) and the messages ---
idA=$(echo "auth" | FAKE_VIBE_FAIL=auth ap start --profile small --harness vibe --desc auth 2>/dev/null); ap wait "$idA" --timeout 60 >/dev/null || true
check "401 -> vibe_key_invalid, failed" is "$(mf "$idA" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_key_invalid"
check "the job error names the code and Vibe's message" matches "$(mf "$idA" .error)" '^vibe_key_invalid: Error: Invalid API key \(from env var MISTRAL_API_KEY\)'
idR=$(echo "rate" | FAKE_VIBE_FAIL=rate ap start --profile small --harness vibe --desc rate 2>/dev/null); ap wait "$idR" --timeout 60 >/dev/null || true
check "429 -> vibe_rate_limited" is "$(mf "$idR" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_rate_limited"
check "the rate-limit error says what it is" matches "$(mf "$idR" .error)" '^vibe_rate_limited: Error: API error occurred: Status 429'
idLm=$(echo "lim" | FAKE_VIBE_FAIL=limit ap start --profile small --harness vibe --desc lim 2>/dev/null); ap wait "$idLm" --timeout 60 >/dev/null || true
check "a limit stop (exit 3, outcome turn_limit) -> vibe_limit, failed (stopped before finishing)" is "$(mf "$idLm" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_limit"
check "the limit's usage (the work done) is still billed" is "$(mf "$idLm" '.run_log[0].usage | "\(.input) \(.output) \(.cache_read)"')" "1000 50 1000"
idC=$(echo "crash" | FAKE_VIBE_FAIL=crash ap start --profile small --harness vibe --desc crash 2>/dev/null); ap wait "$idC" --timeout 60 >/dev/null || true
check "any other failure -> vibe_failed" is "$(mf "$idC" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
idC2=$(echo "exit2" | FAKE_VIBE_FAIL=crash FAKE_VIBE_RC=2 ap start --profile small --harness vibe --desc exit2 2>/dev/null); ap wait "$idC2" --timeout 60 >/dev/null || true
check "exit 2 (model API failure, outcome infrastructure_failure) -> failed vibe_failed" is "$(mf "$idC2" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
idC3=$(echo "exit3" | FAKE_VIBE_FAIL=crash FAKE_VIBE_RC=3 ap start --profile small --harness vibe --desc exit3 2>/dev/null); ap wait "$idC3" --timeout 60 >/dev/null || true
check "exit 3 that is not a limit outcome (here infrastructure_failure) -> failed vibe_failed, not vibe_limit" is "$(mf "$idC3" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
idLM=$(echo "lastmsg" | FAKE_VIBE_FAIL=lastmsg ap start --profile small --harness vibe --desc lastmsg 2>/dev/null); ap wait "$idLM" --timeout 60 >/dev/null || true
check "an unrelated failure is not classified from the model's last message (limit/403 words) -> vibe_failed" is "$(mf "$idLM" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
# --- a vibe_prepare failure (writing the Vibe config in the VM) fails the run clearly ---
idVp=$(echo "prep fails" | FAKE_SBX_EXEC_FAIL='config.toml' ap start --profile small --harness vibe --desc prepfail 2>/dev/null); ap wait "$idVp" --timeout 60 >/dev/null || true
check "a vibe_prepare failure: failed with error_code vibe_failed" is "$(mf "$idVp" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
check "a vibe_prepare failure: the job error says the config could not be written" matches "$(mf "$idVp" .error)" '^could not write the Vibe config/instructions into the sandbox'
# --- the error kind never comes from the assistant's own text, even when stderr is empty ---
idLM2=$(echo "lastmsg quiet" | FAKE_VIBE_FAIL=lastmsg FAKE_VIBE_STDERR="" ap start --profile small --harness vibe --desc lastmsg2 2>/dev/null); ap wait "$idLM2" --timeout 60 >/dev/null || true
check "empty stderr: the assistant's text (limit/403 words) still does not classify the run -> vibe_failed" is "$(mf "$idLM2" '"\(.status) \(.run_log[0].error_code)"')" "failed vibe_failed"
# --- a turn that never ran (vibe not found, exit 127) used nothing: zero usage, cost 0 ---
idNz=$(echo "no vibe binary" | FAKE_VIBE_EXIT=127 ap start --profile small --harness vibe --desc novibe 2>/dev/null); ap wait "$idNz" --timeout 60 >/dev/null || true
check "a turn that never ran (exit 127): failed vibe_failed, zero usage, cost 0, not usage_unknown" is "$(mf "$idNz" '"\(.status) \(.run_log[0].error_code) \(.run_log[0].usage.input) \(.run_log[0].usage.output) \(.run_log[0].usage.cache_read) \(.run_log[0].usage.cost_usd) \(.run_log[0].usage.usage_unknown // false) \(.run_log[0].usage.source)"')" "failed vibe_failed 0 0 0 0 false none"
# ... and cost 0 also when its model has no VIBE_PRICES entry (a model without a price is null for a
# turn that ran; a turn that never ran used nothing, so its cost is 0, not unknown).
cp "$AGENT_POOL_CONFIG" "$T/config.before-nz2"
printf 'VIBE_PRICES="mistral-5-flash=0.21,0.6,0,0.025"\n' >> "$AGENT_POOL_CONFIG"
idNz2=$(echo "no vibe binary, unpriced model" | FAKE_VIBE_EXIT=127 ap start --profile small --harness vibe --model mistral-5-nano --desc novibe2 2>/dev/null); ap wait "$idNz2" --timeout 60 >/dev/null || true
cp "$T/config.before-nz2" "$AGENT_POOL_CONFIG"
check "a never-ran turn on a model without a VIBE_PRICES entry: cost 0 (not null), zero usage" is "$(mf "$idNz2" '"\(.status) \(.run_log[0].usage.cost_usd) \(.run_log[0].usage.input) \(.run_log[0].usage.source) \(.run_log[0].vibe_billed_model)"')" "failed 0 0 none mistral-5-nano"
# The build caches reach Vibe's environment (cache_env/pkg_cache_env append to the caller's xenv).
cp "$AGENT_POOL_CONFIG" "$T/config.before-vcache"
python3 -c 'import http.server as h
class H(h.BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200 if self.path == "/healthz" else 404); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
h.ThreadingHTTPServer(("127.0.0.1", 17997), H).serve_forever()' &
VCACHE_PID=$!; sleep 1
printf 'WORKER_PKG_CACHE=on\nPKG_CACHE_ADDR=127.0.0.1:17997\n' >> "$AGENT_POOL_CONFIG"
idVc=$(echo "cache" | ap start --profile small --harness vibe --desc cache 2>/dev/null); ap wait "$idVc" --timeout 60 >/dev/null || true
kill "$VCACHE_PID" 2>/dev/null || true
cp "$T/config.before-vcache" "$AGENT_POOL_CONFIG"
check "WORKER_PKG_CACHE: the package-cache variables reach the vibe process" grep -q 'NPM=http://127.0.0.1:17997/npm/ PIP=http://127.0.0.1:17997/pypi/' "$FAKE_SBX_DIR/ap-$idVc/home/agent/vibe-cacheenv"
nope "no cache variables without the cache" grep -q 'NPM=http' "$FAKE_SBX_DIR/ap-$idV/home/agent/vibe-cacheenv"
idLk=$(echo "leak" | FAKE_VIBE_FAIL=leak ap start --profile small --harness vibe --desc leak 2>/dev/null); ap wait "$idLk" --timeout 60 >/dev/null || true
nope "credentials in Vibe's stderr are blanked before anything is kept" grep -rqE 'sk-LEAKEDKEY|abcdef0123456789abcdef0123456789' "$T/state"
check "the failure still reads as a failure with the rest of the message" matches "$(mf "$idLk" .error)" '^vibe_failed: Error: upstream said'
check "status shows the last error kind" grep -q "last error: vibe_failed" <<<"$("$AC" vibe status)"
# --- VIBE_MAX_JOBS ---
echo 'VIBE_MAX_JOBS=1' >> "$AGENT_POOL_CONFIG"
idV1=$(echo "SLEEP=4 vibe cap 1" | ap start --profile small --harness vibe --desc cap1 2>/dev/null)
wait_status "$idV1" running
idV2=$(echo "vibe cap 2" | ap start --profile small --harness vibe --desc cap2 2>"$T/v2.err")
sleep 2
check "2nd vibe job queued: harness limit (vibe: max 1 concurrent)" is "$(st "$idV2"):$(mf "$idV2" .waiting_for)" "queued:harness limit (vibe: max 1 concurrent)"
check "start report explains the vibe cap" grep -q "starts when a running vibe job finishes (VIBE_MAX_JOBS=1)" "$T/v2.err"
idVC=$(echo "claude beside vibe" | ap start --profile small 2>/dev/null); ap wait "$idVC" --timeout 60 >/dev/null
check "a claude job alongside is not held" is "$(st "$idVC")" done
check "capacity --json: harnesses.vibe" is "$("$AC" capacity --json | jq -c '.harnesses.vibe | [.enabled, .max, .max_jobs]')" '[true,1,1]'
ap wait "$idV2" --timeout 60 >/dev/null
check "2nd vibe job ran after the 1st" is "$(st "$idV2")" done
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
# --- VIBE_ENABLED turned off while a job waits: it fails instead of spending the key ---
echo 'VIBE_MAX_JOBS=1' >> "$AGENT_POOL_CONFIG"
idD1=$(echo "SLEEP=5 first" | ap start --profile small --harness vibe --desc d1 2>/dev/null); wait_status "$idD1" running
idD2=$(echo "second" | ap start --profile small --harness vibe --desc d2 2>/dev/null); sleep 1
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"; echo 'VIBE_ENABLED=off' >> "$AGENT_POOL_CONFIG"
ap wait "$idD2" --timeout 60 >/dev/null || true
check "queued vibe job fails when VIBE_ENABLED went off" is "$(st "$idD2"):$(mf "$idD2" .error)" "failed:harness vibe is disabled on this server (VIBE_ENABLED=off)"
cp "$T/config.vibe-on" "$AGENT_POOL_CONFIG"
ap wait "$idD1" --timeout 60 >/dev/null || true
# --- capacity, snapshot ---
check "capacity text shows vibe" grep -q "^vibe: enabled (Mistral API key" <<<"$(ap capacity)"
"$AC" snapshot --json > "$T/snapV.json"
check "snapshot: .vibe block (no secret calls: key unknown)" is "$(jq -c '.vibe | [.enabled, .key, .kit, .default_model, .models, (.models_count), (.list_fetched_at > 0)]' "$T/snapV.json")" '[true,"unknown","docker.io/sbx/vibe:2.25.5","mistral-5-flash",["mistral-5-flash","mistral-5-nano"],3,true]'
check "snapshot: the vibe job carries harness vibe" bash -c "
  jq -e --arg id '$idV' '.jobs[] | select(.id == \$id) | .harness == \"vibe\"' '$T/snapV.json' >/dev/null"
check "snapshot: the vibe target is on the Models data" jqq '.models.targets | any(.key == "vibe" and .label == "Mistral Vibe (API key)" and .start == "--harness vibe")' "$T/snapV.json"
check "snapshot: capacity.harnesses.vibe" jqq '.capacity.harnesses.vibe | .enabled == true and .max == 0' "$T/snapV.json"
# --- models, policy ---
mj=$(ap models --json)
check "models --json: vibe target (config models, live list entries, unlisted allow)" is "$(jq -c '.targets[] | select(.key == "vibe") | [.enabled, .unlisted, .default, ([.catalog[] | select(.source == "live")] | length), ([.models[] | select(.state == "ok") | .name] | sort)]' <<<"$mj")" '[true,"allow","mistral-5-flash",1,["mistral-5-flash","mistral-5-nano"]]'
check "the live model outside VIBE_MODELS is shown, but locked by the root config" jqq '.targets[] | select(.key == "vibe") | .locked | any(.name == "devstral-latest" and .kind == "config")' <<<"$mj"
check "models --json: vibe_list_fetched_at" is "$(jq .vibe_list_fetched_at <<<"$mj")" "$vbFetched"
vbRev=$(find "$T/state/model-policy.revs" -maxdepth 1 -name 'rev-*.json' -printf '%f\n' 2>/dev/null | sed 's/^rev-//; s/\.json$//' | sort -n | tail -1) || vbRev=0
jq -n '{schema: 1, targets: {vibe: {order: ["mistral-5-nano"], blocked: ["mistral-5-flash"]}}}' | "$AC" models set --stdin --base-rev "${vbRev:-0}" >/dev/null
check "a policy with a vibe key validates" is "$(jq -c '.targets.vibe.order' "$T/state/model-policy.json")" '["mistral-5-nano"]'
nope "a vibe model the policy blocks is refused" bash -c 'echo x | ap start --profile small --harness vibe --desc x --model mistral-5-flash >/dev/null 2>&1'
idVP=$(echo "policy default" | ap start --profile small --harness vibe --desc pol 2>/dev/null); ap wait "$idVP" --timeout 60 >/dev/null
check "the policy's first vibe model is the default, in the run's config" is "$(grep '^active_model' "$FAKE_SBX_DIR/ap-$idVP/home/agent/vibe-config.toml")" 'active_model = "mistral-5-nano"'
jq -n '{schema: 1, targets: {vibe: {order: ["no-such-model"]}}}' > "$T/vibe-bad-policy.json"
nope "a policy ordering a model outside VIBE_MODELS is refused" bash -c "'$AC' models set --stdin --base-rev \$(jq -r .rev '$T/state/model-policy.json') < '$T/vibe-bad-policy.json' >/dev/null 2>&1"
vbRev=$(jq -r .rev "$T/state/model-policy.json")
jq -n '{schema: 1, targets: {}}' | "$AC" models set --stdin --base-rev "$vbRev" >/dev/null
# --- flows ---
cat > "$T/vibe-flow.yaml" <<'YAML'
steps:
  build:
    harness: vibe
    model: mistral-5-nano
    brief: build it
  check:
    followup_of: build
    after: build
    message: check it
YAML
out=$(ap chain check "$T/vibe-flow.yaml" 2>&1) && rc=0 || rc=$?
check "chain check: harness: vibe passes" is "$rc" 0
check "chain check plan shows the vibe step" grep -qE "^build \| new job \| .* \| vibe:mistral-5-nano \|" <<<"$out"
printf 'steps:\n  a:\n    harness: vibe\n    brief: x\n    effort: high\n' > "$T/vibe-eff-ok.yaml"
check "chain check: a vibe step with an effort of VIBE_EFFORTS passes" bash -c "ap chain check '$T/vibe-eff-ok.yaml' >/dev/null 2>&1"
printf 'steps:\n  a:\n    harness: vibe\n    brief: x\n    effort: ultra\n' > "$T/vibe-eff.yaml"
nope "chain check: a vibe step with an effort outside VIBE_EFFORTS is refused" bash -c "ap chain check '$T/vibe-eff.yaml' >/dev/null 2>&1"
check "chain check says why" grep -q "invalid effort 'ultra' for vibe" <<<"$(ap chain check "$T/vibe-eff.yaml" 2>&1 || true)"
printf 'steps:\n  a:\n    harness: vibe\n    model: devstral-latest\n    brief: x\n' > "$T/vibe-mod.yaml"
nope "chain check: a vibe model outside VIBE_MODELS is refused" bash -c "ap chain check '$T/vibe-mod.yaml' >/dev/null 2>&1"
printf 'steps:\n  a:\n    brief: x\n    profile: small\n  b:\n    followup_of: a\n    after: a\n    harness: vibe\n    message: y\n' > "$T/vibe-fu.yaml"
nope "chain check: a followup step cannot set harness (it keeps its job's)" bash -c "ap chain check '$T/vibe-fu.yaml' >/dev/null 2>&1"
# chain set --harness vibe on a waiting step
printf 'steps:\n  a:\n    run: "sleep 8"\n    profile: small\n  b:\n    after: a\n    brief: later\n    profile: small\n' > "$T/vibe-set.yaml"
cidS=$(ap chain start "$T/vibe-set.yaml" 2>/dev/null)
check "chain set --harness vibe switches a waiting step (policy default model)" bash -c "ap chain set '$cidS' b --harness vibe | grep -q 'vibe:'"
ap chain stop "$cidS" >/dev/null 2>&1 || true; ap chain delete "$cidS" >/dev/null 2>&1 || true
# --- vibe status / smoke / key-help ---
check "vibe status: the key is stored (name only; the value stays in sbx)" bash -c "st=\$('$AC' vibe status) && grep -q '^vibe: enabled=on kit=docker.io/sbx/vibe:2.25.5 ' <<<\"\$st\" && grep -q '^key: stored' <<<\"\$st\" && ! grep -q 'WARN' <<<\"\$st\""
check "vibe status --json" is "$("$AC" vibe status --json | jq -c '[.enabled, .key, .models, .max_jobs, (.warnings | length)]')" '[true,"stored",["mistral-5-flash","mistral-5-nano"],0,0]'
check "vibe status --json: template (pinned by digest), version, efforts, last_version" is "$("$AC" vibe status --json | jq -c '[(.template | test("^docker\\.io/sbx/vibe-image@sha256:[0-9a-f]{64}$")), .version, .efforts, .last_version]')" '[true,"3.2.10",["low","high","max"],"3.2.10"]'
cp "$FAKE_SBX_DIR/secrets" "$T/secrets.save"; grep -vxF "service mistral" "$T/secrets.save" > "$FAKE_SBX_DIR/secrets" || true
check "vibe status: no key stored -> MISSING and a WARN that says where to get one" bash -c "st=\$('$AC' vibe status) && grep -q '^key: MISSING' <<<\"\$st\" && grep -q 'WARN: no Vibe API key is stored (the sbx secret mistral): get one at https://chat.mistral.ai/code/extensions (Advanced)' <<<\"\$st\""
cp "$T/secrets.save" "$FAKE_SBX_DIR/secrets"
nope "vibe status --smoke is admin-only" bash -c "AGENT_POOL_OWNER=laptop '$AC' vibe status --smoke >/dev/null 2>&1"
: > "$FAKE_SBX_DIR/calls.log"
sm=$("$AC" vibe status --smoke 2>&1) && rc=0 || rc=$?
check "vibe status --smoke: one real request in a scratch VM, reported ok" bash -c "[[ \$1 == 0 ]] && grep -q '^smoke: ok (model mistral-5-flash, reply: vibe did the thing' <<<\"\$2\"" _ "$rc" "$sm"
check "the smoke VM: no-input create from the template and the kit, the version install, removed afterwards" bash -c "
  grep -qE '^sbx --no-input create --name ap-vibe-smoke-[0-9a-f]+ .* -t docker.io/sbx/vibe-image@sha256:[0-9a-f]+ docker.io/sbx/vibe:2.25.5\$' '$FAKE_SBX_DIR/calls.log' &&
  grep -qE 'exec ap-vibe-smoke-[0-9a-f]+ sh -c .*uv tool install --force .* _ 3.2.10\$' '$FAKE_SBX_DIR/calls.log' &&
  grep -qE '^sbx( --no-input)? rm (-f|--force) ap-vibe-smoke-' '$FAKE_SBX_DIR/calls.log' && ! ls '$FAKE_SBX_DIR' | grep -q ap-vibe-smoke"
check "the smoke removes the data volume its kit made, after the VM" bash -c "
  grep -qE '^sbx --no-input volume rm --force sandbox-volume-' '$FAKE_SBX_DIR/calls.log' && ! grep -q ap-vibe-smoke '$FAKE_SBX_DIR.volumes'/* 2>/dev/null"
smv=$(FAKE_VIBE_FAIL=rate FAKE_VIBE_NEED_CAP=1 "$AC" vibe status --smoke 2>&1) && rc=0 || rc=$?
check "smoke on a 429: the retry window is capped, so the error shows (not a timeout)" grep -q 'smoke: FAILED: vibe_rate_limited' <<<"$smv"
check "smoke on a 429: the error kind, and the X-Ratelimit-Limit-Req-Minute: 0 explanation" bash -c "[[ \$1 != 0 ]] && grep -q 'smoke: FAILED: vibe_rate_limited: Error: API error occurred: Status 429' <<<\"\$2\" && grep -q 'X-Ratelimit-Limit-Req-Minute: 0: this key has no request allowance' <<<\"\$2\"" _ "$rc" "$smv"
smv=$(FAKE_VIBE_FAIL=auth "$AC" vibe status --smoke 2>&1) && rc=0 || rc=$?
check "smoke on a 401: vibe_key_invalid" bash -c "[[ \$1 != 0 ]] && grep -q 'smoke: FAILED: vibe_key_invalid' <<<\"\$2\"" _ "$rc" "$smv"
nope "no scratch VM is left behind" bash -c "ls '$FAKE_SBX_DIR' | grep -q ap-vibe-smoke"
check "vibe key-help prints the runbook: where the Vibe API key comes from, how it is stored, rotation, 401/429" bash -c "
  h=\$('$AC' vibe key-help); grep -q 'https://chat.mistral.ai/code/extensions' <<<\"\$h\" && grep -q '\"Advanced\"' <<<\"\$h\" &&
  grep -q 'sbx secret set mistral' <<<\"\$h\" && grep -q 'read -rsp' <<<\"\$h\" && grep -q 'sbx secret set -f mistral' <<<\"\$h\" && grep -q '401' <<<\"\$h\" && grep -q '429' <<<\"\$h\""
check "key-help: the store and the rotate line both refuse an empty key" bash -c '
  h=$("$1" vibe key-help); grep -qF "read -rsp \"Vibe key: \" K; echo; [ -n \"\$K\" ] && printf '"'"'%s'"'"' \"\$K\" | sbx secret set mistral; unset K" <<<"$h" &&
  grep -qF "read -rsp \"Vibe key: \" K; echo; [ -n \"\$K\" ] && printf '"'"'%s'"'"' \"\$K\" | sbx secret set -f mistral; unset K" <<<"$h"' _ "$AC"
for kf in docs/AGENTS.md config/config.example; do
  check "the runbook line of key-help is in $kf (each file on its own)" bash -c '
    l=$("$1" vibe key-help | grep -F "sbx secret set mistral; unset K" | sed "s/^ *//"); [[ -n "$l" ]] && grep -qF "$l" "$2/$3"' _ "$AC" "$ROOT" "$kf"
done
check "ssh gate: vibe status and key-help allowed" bash -c "$(declare -f gate); ROOT='$ROOT'; gate 'agentctl vibe status' && gate 'agentctl vibe status --json' && gate 'agentctl vibe key-help'"
nope "ssh gate rejects vibe status --smoke" gate "agentctl vibe status --smoke"
check "ap vibe runs vibe status over ssh" bash -c "ap vibe | grep -q '^vibe: enabled=on'"
# --- secret hygiene: the key went through sbx only; the VM only ever saw the sentinel ---
hy=0; grep -rqF -- "$VK" "$T/state" "$T/snapV.json" 2>/dev/null && hy=1
for f in "$FAKE_SBX_DIR"/calls.log; do grep -qF -- "$VK" "$f" && hy=1; done
while IFS= read -r f; do grep -qF -- "$VK" "$f" 2>/dev/null && hy=1; done < <(find "$FAKE_SBX_DIR" -type f ! -name secrets)
check "hygiene: the key is nowhere (state dir, job logs, results, snapshot, sbx argv log, VM files)" is "$hy" 0
check "hygiene: every vibe in every VM saw only MISTRAL_API_KEY=proxy-managed" bash -c "
  n=0; for f in '$FAKE_SBX_DIR'/ap-*/home/agent/vibe-env; do [[ -f \$f ]] || continue; n=\$((n+1)); [[ \$(sort -u \$f) == 'MISTRAL_API_KEY=proxy-managed' ]] || exit 1; done; (( n >= 5 ))"
nope "hygiene: no MISTRAL_API_KEY value other than the sentinel in any argv log or job file" bash -c "grep -rhoE 'MISTRAL_API_KEY=[A-Za-z0-9_.-]*' '$FAKE_SBX_DIR/calls.log' '$T/state' 2>/dev/null | grep -vxE 'MISTRAL_API_KEY=(proxy-managed)?' | grep -q ."
nope "hygiene: no bearer token in a job log" bash -c "grep -rqiE 'bearer [a-z0-9]{8}' '$T/state/jobs'/*/log.jsonl"
nope "hygiene: the instructions of a vibe job carry no key either" bash -c "grep -qi 'api_key' '$VX/vibe-agents.md'"
check "hygiene (static): the vibe code has no key variable it could print" bash -c "
  code=\$(awk '/^vibe_[a-z_]+\\(\\) \\{|^run_vibe\\(\\) \\{|^cmd_vibe\\(\\) \\{/,/^\\}/' '$AC')
  [[ -n \"\$code\" ]] && ! grep -qE 'set -x|MISTRAL_API_KEY=[^p\$]|--env-file|sbx secret (ls|set)[^\"]*\\\$' <<<\"\$code\" || true"
cp "$T/config.before-vibe" "$AGENT_POOL_CONFIG"
rm -f "$T/state/model-policy.json"

echo "62. antigravity kit pin (update-pin.sh, the pinned recipe) and release hygiene"
KIT="$ROOT/kits/antigravity-mixin"
UP="$KIT/update-pin.sh"
GOODSHA=$(printf 'a%.0s' $(seq 128))
pin_manifest() { jq -n --arg v "$1" --arg u "$2" --arg s "$3" '{version: $v, url: $u, sha512: $s}' > "$T/manifest.json"; }
check "the committed agy.pin is valid (x.y.z, storage.googleapis.com, 128 hex)" bash "$UP" --check
check "agy.pin has the three keys" bash -c "grep -qE '^AGY_VERSION=[0-9]+\.[0-9]+\.[0-9]+\$' '$KIT/agy.pin' && grep -q '^AGY_URL=https://storage.googleapis.com/' '$KIT/agy.pin' && grep -qE '^AGY_SHA512=[0-9a-f]{128}\$' '$KIT/agy.pin'"
printf '# header kept\nAGY_VERSION=1.0.0\nAGY_URL=https://storage.googleapis.com/x/old.tar.gz\nAGY_SHA512=%s\n' "$GOODSHA" > "$T/agy.pin"
pin_manifest 1.2.3 "https://storage.googleapis.com/antigravity-public/cli/1.2.3/linux-x64/cli.tar.gz" "$GOODSHA"
out=$(bash "$UP" --manifest "$T/manifest.json" --pin "$T/agy.pin" 2>&1) && rc=0 || rc=$?
check "update-pin: a valid manifest rewrites the pin and says old -> new" bash -c '[[ $1 == 0 ]] && grep -q "1.0.0 -> 1.2.3" <<<"$2"' _ "$rc" "$out"
check "update-pin: the new pin has the manifest's values, the header stays" bash -c "grep -qx 'AGY_VERSION=1.2.3' '$T/agy.pin' && grep -qx 'AGY_URL=https://storage.googleapis.com/antigravity-public/cli/1.2.3/linux-x64/cli.tar.gz' '$T/agy.pin' && grep -qx '# header kept' '$T/agy.pin'"
check "update-pin: the rewritten pin passes --check" bash "$UP" --check --pin "$T/agy.pin"
check "update-pin: the same manifest again is 'unchanged'" grep -q "unchanged" <<<"$(bash "$UP" --manifest "$T/manifest.json" --pin "$T/agy.pin" 2>&1)"
cp "$T/agy.pin" "$T/agy.pin.good"
refuse_manifest() {   # LABEL VERSION URL SHA: the manifest must be refused and the pin left alone
  pin_manifest "$2" "$3" "$4"
  nope "update-pin refuses $1" bash "$UP" --manifest "$T/manifest.json" --pin "$T/agy.pin"
  check "update-pin: the pin is untouched after $1" cmp -s "$T/agy.pin" "$T/agy.pin.good"
}
refuse_manifest "a version that is not x.y.z" 1.2 "https://storage.googleapis.com/a/b.tar.gz" "$GOODSHA"
refuse_manifest "a version with a suffix" "1.2.3-beta" "https://storage.googleapis.com/a/b.tar.gz" "$GOODSHA"
refuse_manifest "an http url" 1.2.4 "http://storage.googleapis.com/a/b.tar.gz" "$GOODSHA"
refuse_manifest "another host" 1.2.4 "https://evil.example/a/b.tar.gz" "$GOODSHA"
refuse_manifest "a host that merely starts like Google's" 1.2.4 "https://storage.googleapis.com.evil.example/a.tar.gz" "$GOODSHA"
refuse_manifest "a url with a query or userinfo" 1.2.4 "https://user@storage.googleapis.com/a/b.tar.gz?x=1" "$GOODSHA"
refuse_manifest "a short sha512" 1.2.4 "https://storage.googleapis.com/a/b.tar.gz" "abc123"
refuse_manifest "an upper-case sha512" 1.2.4 "https://storage.googleapis.com/a/b.tar.gz" "$(tr a A <<<"$GOODSHA")"
printf '{"version": 1.2, "url": null}' > "$T/manifest.json"
nope "update-pin refuses a manifest with non-string fields" bash "$UP" --manifest "$T/manifest.json" --pin "$T/agy.pin"
printf 'not json' > "$T/manifest.json"
nope "update-pin refuses a manifest that is not JSON" bash "$UP" --manifest "$T/manifest.json" --pin "$T/agy.pin"
check "update-pin: the pin is still the good one" cmp -s "$T/agy.pin" "$T/agy.pin.good"
printf 'AGY_VERSION=UNSET\nAGY_URL=\nAGY_SHA512=\n' > "$T/agy.pin.unset"
nope "an unset (placeholder) pin fails the check" bash "$UP" --check --pin "$T/agy.pin.unset"
DF="$KIT/agy-mixin.dockerfile"
nope "the recipe no longer pipes the installer into a shell" grep -qE 'install\.sh *\| *(ba)?sh' "$DF"
check "the recipe copies agy.pin before it installs (a new pin changes that layer)" bash -c "awk '/^COPY .*agy\.pin/ {c=NR} /^RUN / && !r {r=NR} END {exit !(c && r && c < r)}' '$DF'"
check "the recipe verifies the download (sha512sum -c), refuses a malformed pin and asserts agy --version" bash -c "grep -q 'sha512sum -c' '$DF' && grep -q 'AGY_VERSION is unset or not x.y.z' '$DF' && grep -q 'agy --version' '$DF' && grep -q 'agy install || true' '$DF'"
check "the kit carries its Apache LICENSE, a NOTICE crediting upstream, and marked headers" bash -c "grep -q 'Apache License' '$KIT/LICENSE' && grep -q 'shelajev/agy-sbx-kit' '$KIT/NOTICE' && grep -q 'modified for agent-pool' '$DF' && grep -q 'modified for agent-pool' '$KIT/agy-mixin.yaml'"
check "the root LICENSE is Apache-2.0 with the project copyright" bash -c "grep -q 'Apache License' '$ROOT/LICENSE' && grep -q 'Version 2.0' '$ROOT/LICENSE' && grep -q 'Copyright 2026 Pixelplanet and contributors' '$ROOT/LICENSE'"
check "SECURITY.md, CONTRIBUTING.md, .gitignore and .gitleaks.toml exist" bash -c "cd '$ROOT' && test -s SECURITY.md && test -s CONTRIBUTING.md && test -s .gitignore && test -s .gitleaks.toml"
# Nothing private in the tree, and no references to the internal documents that were removed before
# publication. The patterns use [x] classes so that this file does not match its own words.
# (tracked files only when the tree is a git checkout, so a developer's untracked local files never trip it)
tree_grep() { if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then git -C "$ROOT" grep -IlE "$1"; else grep -rIlE --exclude-dir=.git "$1" "$ROOT"; fi; }
nope "no private names, hosts or paths in the tree" tree_grep 'hetzne[r]|tomw[i]|scancraf[t]|Pixel-V[R]|datacente[r]|agent-pool-scratc[h]|render-cor[e]|3D_Scanne[r]|ts\.ne[t]|Helsink[i]|-HE[L]\b|C:.User[s].[a-z]'
nope "no references to the removed internal documents" tree_grep 'PROVIDERS-PLA[N]|MODEL-POLICY-PLA[N]|ANTIGRAVITY-PLA[N]|IDEAS-FRO[M]|HANDOF[F]|upstream-sb[x]'
check "bootstrap commits with a configurable address, never a users.noreply.github.com one" bash -c "grep -q 'GIT_EMAIL:-agent-pool@localhost' '$ROOT/worker/bootstrap.sh' && ! grep -rq 'users.noreply.github.com' '$ROOT/worker' '$ROOT/bin' '$ROOT/config'"

echo "63. repeat until done (--until, --max-turns-again), --after JOB#fN from the client, resume after ap stop"
cd "$T/proj"
cp "$AGENT_POOL_CONFIG" "$T/config.before-63"
printf 'VIBE_ENABLED=on\nVIBE_HTTP_CMD=fake-vibe-curl\nCODEX_ENABLED=on\nAGY_ENABLED=on\nAGY_AUTH=login\nSTALL_WARN_SECS=0\n' >> "$AGENT_POOL_CONFIG"
printf 'fake-key' | "$SBX" secret set mistral
lastrun() { mf "$1" ".run_log[-1] | $2"; }
# --- options ---
nope "--max-turns-again without --until is refused" bash -c 'echo x | ap start --profile small --desc x --max-turns-again 2 >/dev/null 2>&1'
nope "--max-turns-again over the maximum is refused" bash -c "echo x | ap start --profile small --desc x --until true --max-turns-again 51 >/dev/null 2>&1"
nope "a non-numeric --max-turns-again is refused" bash -c "echo x | ap start --profile small --desc x --until true --max-turns-again many >/dev/null 2>&1"
nope "an empty --until is refused" bash -c "echo x | ap start --profile small --desc x --until ' ' >/dev/null 2>&1"
# --- vibe: every fake turn appends a line to vibe-work.txt, so the check passes on the third turn ---
UV='test "$(grep -c "vibe run" vibe-work.txt)" -ge 3 || { echo "only $(grep -c "vibe run" vibe-work.txt) of 3 parts"; exit 7; }'
idU=$(echo "build three parts" | ap start --profile small --harness vibe --desc "until vibe" --until "$UV" --max-turns-again 5 2>/dev/null)
ap wait "$idU" --timeout 90 >"$T/u63.out" && rc=0 || rc=$?
UX="$FAKE_SBX_DIR/ap-$idU/home/agent"
check "vibe: the run is done once the check passes, in the same run" is "$rc:$(st "$idU"):$(mf "$idU" .runs)" "0:done:1"
check "vibe: two extra turns, check passed, recorded on the run" is "$(lastrun "$idU" '"\(.again) \(.again_max) \(.until_ok) \(.until_exit)"')" "2 5 true 0"
check "vibe: the extra turns resume the same session" bash -c "[[ \$(wc -l < '$UX/vibe-args') == 3 && \$(grep -c -- '--resume 00000001-' '$UX/vibe-args') == 2 ]]"
check "vibe: the go-on message names the check, its output and the turn" bash -c "
  f='$J/$idU/again.1.1.md'; grep -q 'the check that decides it still fails (exit code 7)' \"\$f\" && grep -q 'only 1 of 3 parts' \"\$f\" && grep -q 'extra turn 1 of at most 5' \"\$f\""
check "vibe: every turn's tokens are counted (5000/100/2500 fresh, 4000/50/2000 per resume)" is "$(mf "$idU" '"\(.tokens_total.input) \(.tokens_total.output) \(.tokens_total.cache_read)"')" "6500 200 6500"
check "result shows the extra turns" grep -q '(+2 extra turns).*check passed, extra turns 2 of 5' "$T/u63.out"
check "logs show each check" bash -c "l=\$(ap logs '$idU'); grep -q '\[check\] failed (exit 7)' <<<\"\$l\" && grep -q '\[check\] passed after 2 extra turn' <<<\"\$l\""
check "the snapshot carries the extra turns for the dashboard" bash -c "'$AC' snapshot --json | jq -e --arg i '$idU' '.jobs[] | select(.id == \$i) | .run_log[0] | .again == 2 and .again_max == 5 and .until_ok == true' >/dev/null"
# --- never done: a state of its own ---
idN=$(echo "never finishes" | ap start --profile small --harness vibe --desc "until never" --until 'exit 3' --max-turns-again 2 2>/dev/null)
ap wait "$idN" --timeout 90 >"$T/n63.out" && rc=0 || rc=$?
check "check still failing after N extra turns: unfinished, wait exits 1" is "$rc:$(st "$idN"):$(lastrun "$idN" .again)" "1:unfinished:2"
check "the reason is recorded and shown" bash -c "grep -q 'the check still fails (exit code 3) after 2 extra turn(s); no extra turns left' '$T/n63.out'"
check "its branch is pushed and its result kept" is "$(mf "$idN" .branch_pushed)" true
runner_gone "$idN"
echo "go on" | ap followup "$idN" --desc "continue" --until 'test -f vibe-work.txt' >/dev/null
ap wait "$idN" --timeout 60 >/dev/null || true
check "a followup continues an unfinished job, with its own check (default 3 extra turns) and no old error" is "$(st "$idN") $(mf "$idN" '.error // "none"') $(lastrun "$idN" '"\(.again) \(.again_max) \(.until_ok)"')" "done none 0 3 true"
# --- limits ---
id0=$(echo "no extra turns" | ap start --profile small --harness vibe --desc "until 0" --until false --max-turns-again 0 2>/dev/null)
ap wait "$id0" --timeout 60 >/dev/null || true
check "--max-turns-again 0 only checks" is "$(st "$id0") $(lastrun "$id0" .again) $(wc -l < "$FAKE_SBX_DIR/ap-$id0/home/agent/vibe-args")" "unfinished 0 1"
idT=$(echo "little time" | ap start --profile small --harness vibe --desc "until short" --timeout 60 --until false --max-turns-again 5 2>/dev/null)
ap wait "$idT" --timeout 90 >/dev/null || true
check "no extra turn without enough time left" is "$(st "$idT") $(lastrun "$idT" '"\(.again) \(.until_note)"')" "unfinished 0 no time left for another turn"
echo 'UNTIL_CHECK_SECS=5' >> "$AGENT_POOL_CONFIG"
idH=$(echo "hanging check" | ap start --profile small --harness vibe --desc "until hang" --until 'sleep 63636' --max-turns-again 0 2>/dev/null)
ap wait "$idH" --timeout 60 >/dev/null || true
check "a check that hangs is stopped and counts as not done" is "$(st "$idH") $(lastrun "$idH" .until_exit)" "unfinished 124"
nope "and does not run on" pgrep -f 'sleep 63636'
# --- a failing turn stays a failed run; the check is not asked ---
export FAKE_VIBE_FAIL=crash
idF=$(echo "crashes" | ap start --profile small --harness vibe --desc "until crash" --until true 2>/dev/null)
ap wait "$idF" --timeout 60 >/dev/null || true; unset FAKE_VIBE_FAIL
check "a turn that fails is failed, whatever the check says" is "$(st "$idF") $(lastrun "$idF" .until_ok)" "failed null"
# --- leftovers committed by the wrap-up turn: the check is asked again ---
export FAKE_VIBE_DIRTY=1
idD=$(echo "leaves changes" | ap start --profile small --harness vibe --desc "until dirty" --until 'test -z "$(git status --porcelain)"' --max-turns-again 0 2>/dev/null)
ap wait "$idD" --timeout 60 >/dev/null || true; unset FAKE_VIBE_DIRTY
check "the check is repeated after a wrap-up turn" is "$(st "$idD") $(lastrun "$idD" '"\(.wrapup) \(.until_ok)"')" "done true true"
# --- the other harnesses ---
idC=$(echo "claude parts" | ap start --profile small --desc "until claude" --until 'test "$(grep -c "^run " work.txt)" -ge 3' 2>/dev/null)
idG=$(echo "agy parts" | ap start --profile small --harness agy --desc "until agy" --until 'test "$(grep -c "^agy run" work.txt)" -ge 3' 2>/dev/null)
ap wait "$idC" --timeout 60 >/dev/null || true; ap wait "$idG" --timeout 60 >/dev/null || true
idX=$(echo "codex parts" | ap start --profile small --harness codex --desc "until codex" --until 'test "$(grep -c "codex run" codex-work.txt)" -ge 3' 2>/dev/null)
ap wait "$idX" --timeout 60 >/dev/null || true
for h in "claude $idC" "agy $idG" "codex $idX"; do
  check "${h% *}: done after two extra turns in one run" is "$(st "${h#* }") $(lastrun "${h#* }" '"\(.run) \(.again) \(.until_ok)"')" "done 1 2 true"
done
check "claude: the extra turns resume the session" is "$(grep -c "resume=$(mf "$idC" .session_id)" "$FAKE_SBX_DIR/ap-$idC/home/agent/workspace/repo/work.txt")" 2
check "claude: cost of all three turns" is "$(mf "$idC" .cost_usd)" 0.36
check "agy: the extra turns continue the conversation" is "$(grep -c "conv=$(mf "$idG" .session_id)" "$FAKE_SBX_DIR/ap-$idG/home/agent/agy-args.log")" 2
check "agy: tokens of all three turns" is "$(mf "$idG" .tokens_total.cache_read)" 27000
check "codex: the thread's running total is counted once" is "$(mf "$idX" '"\(.tokens_total.input) \(.tokens_total.cache_read)"')" "1800 1200"
# --- flows ---
cat > "$T/u63.yaml" <<'EOF2'
description: repeat until done in a flow
steps:
  build:
    description: never done
    profile: small
    harness: vibe
    brief: build it
    until: "test -f nope.txt"
    again: 1
  rescue:
    description: only when the build is unfinished
    followup_of: build
    fresh: true
    if: status(build) == unfinished
    message: finish it
    until: test -f vibe-work.txt
  after:
    description: needs a finished build
    after: build
    profile: small
    brief: never runs
EOF2
out=$(ap chain check "$T/u63.yaml" 2>&1)
check "flow check shows the until step and its turns" bash -c "grep -q 'build .*until: test -f nope.txt (at most 1 extra turns)' <<<\"\$1\" && grep -q 'rescue .*(at most 3 extra turns)' <<<\"\$1\"" _ "$out"
cid=$(ap chain start "$T/u63.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 90 >/dev/null 2>&1 || true
check "flow: unfinished cancels normal steps; a condition can react to it" is "$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | sort | join(" ")')" "after=cancelled build=unfinished rescue=done"
check "flow status shows the extra turns" grep -q '^build: extra turns 1 of 1, check failed' <<<"$(ap chain status "$cid")"
out=$(ap chain resume "$cid"); ap chain wait "$cid" --timeout 90 >/dev/null 2>&1 || true
check "flow: resume continues an unfinished step, with its check" bash -c "grep -q '^build: resumed' <<<\"\$1\"" _ "$out"
bj=$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step == "build") | .job')
check "the resumed step got its own task, not that of the step that ran after it" bash -c "tail -n 5 '$J/$bj/followup-2.md' | grep -q '^build it' && ! grep -q 'finish it' '$J/$bj/followup-2.md'"
check "the resumed step kept until and again" is "$(ap chain status "$cid" --json | jq -r '.steps[] | select(.step == "build") | "\(.state) \(.again_max)"')" "unfinished 1"
ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null
printf 'steps:\n  a:\n    profile: small\n    run: ls\n    until: ls\n' > "$T/b63.yaml"
nope "flow: until on a script step is refused" ap chain check "$T/b63.yaml"
printf 'steps:\n  a:\n    profile: small\n    brief: x\n    again: 2\n' > "$T/b63.yaml"
check "flow: again without until is refused, in flow words" grep -q 'again needs until' <<<"$(ap chain check "$T/b63.yaml" 2>&1)"
# the documented example, as written: quotes and a comment behind them
line=$(grep -m1 "^    until: '" "$ROOT/docs/FLOWS.md")
printf 'steps:\n  a:\n    profile: small\n    harness: vibe\n    brief: x\n%s\n    again: 1\n  b:\n    profile: small\n    brief: x\n    until: "echo \\"a # b\\""  # say "why"\n  c:\n    profile: small\n    brief: x\n    until: '"'"'echo it'"''"'s'"'"'\n' "$line" > "$T/d63.yaml"
out=$(ap chain check "$T/d63.yaml" 2>&1)
check "flow: a quoted until with a comment behind it is unquoted (the docs' example)" bash -c "grep -qF 'until: ! grep -q \"^- \[ \]\" docs/PORTING.md (at most' <<<\"\$1\" && grep -qF 'until: echo \"a # b\" (at most' <<<\"\$1\" && grep -qF \"until: echo it's (at most\" <<<\"\$1\"" _ "$out"
for w in null '~' '>'; do
  printf 'steps:\n  a:\n    profile: small\n    brief: x\n    until: %s\n' "$w" > "$T/b63.yaml"
  nope "flow: until: $w is refused" ap chain check "$T/b63.yaml"
done
# states of one predecessor each: only "== unfinished" of that step tolerates only that state
cat > "$T/c63.yaml" <<'EOF2'
steps:
  build:
    profile: small
    brief: build it
    until: exit 3
    again: 0
  broken:
    profile: small
    brief: FAIL
  rescue:
    followup_of: build
    if: status(build) == unfinished
    run: exit 4
  negated:
    profile: small
    after: broken
    if: status(broken) != unfinished
    brief: must not run
  both:
    profile: small
    after: [build, broken]
    if: status(build) == unfinished
    brief: must not run
EOF2
cid=$(ap chain start "$T/c63.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true
check "flow: only the asked-for state of the asked-for step is tolerated" is "$(ap chain status "$cid" --json | jq -r '[.steps[] | "\(.step)=\(.state)"] | sort | join(" ")')" "both=cancelled broken=failed build=unfinished negated=cancelled rescue=failed"
check "flow status: each step keeps its own reason when another ran after it" bash -c "grep -q '^build: not finished: the check still fails (exit code 3)' <<<\"\$1\"" _ "$(ap chain status "$cid")"
ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null
# --- resume of a first step whose sandbox never got ready: the steps after it wait for the new run ---
printf 'steps:\n  build:\n    profile: small\n    brief: SLEEP=4 build it\n  review:\n    after: build\n    profile: small\n    brief: "look at {{result:build}}"\n' > "$T/p63.yaml"
cid=$(FAKE_SBX_EXEC_FAIL=bootstrap ap chain start "$T/p63.yaml" 2>/dev/null); ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || true
check "precondition: provisioning failed" is "$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "failed,cancelled"
bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job'); runner_gone "$bj" || true
rm -rf "${FAKE_SBX_DIR:?}/ap-$bj"
ap chain resume "$cid" >/dev/null
rc=0; ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || rc=$?
check "resume after a failed provisioning: the next step waits, then runs with the new result" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done"
ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null
# --- a hanging check leaves time to commit leftovers ---
printf 'WRAPUP_SECS=15\nUNTIL_CHECK_SECS=600\n' >> "$AGENT_POOL_CONFIG"
export FAKE_CODEX_DIRTY=1
idL=$(echo "leftovers" | ap start --profile small --harness codex --desc "until reserve" --timeout 60 --until 'sleep 63637' --max-turns-again 0 2>/dev/null)
ap wait "$idL" --timeout 90 >/dev/null || true; unset FAKE_CODEX_DIRTY
check "a hanging check leaves the wrap-up turn its time" is "$(st "$idL") $(lastrun "$idL" .wrapup)" "unfinished true"
# --- a new job waits for a followup of an existing one, from the client (through the ssh gate) ---
runner_gone "$idC"
echo "SLEEP=3 second round" | ap followup "$idC" --after "$idC" --desc "second round" >/dev/null
ref="$idC#f1"
idW=$(echo "waits for the followup" | ap start --profile small --desc "after a followup" --after "$ref" 2>"$T/w63.err") || idW=refused
check "ap start --after JOB#fN is accepted" is "$(mf "$idW" '.after | join(",")')" "$ref"
ap wait "$idW" --timeout 90 >/dev/null || true
check "and it ran after that followup" bash -c "[[ \$1 == done ]] && (( \$2 >= \$3 ))" _ "$(st "$idW")" "$(mf "$idW" '.run_log[0].started_at')" "$(mf "$idC" '.run_log[1].finished_at')"
check "ap followup --after takes a list of such references" bash -c "echo x | ap followup '$idW' --after '$ref,$idW' --desc 'list' >/dev/null"
ap wait "$idW" --timeout 90 >/dev/null || true
for bad in "$idC#f1;id" "$idC#x" "#f1" 'a#b' "$idC#f1,rm"; do
  nope "ssh gate still refuses '#' elsewhere: ${bad/$idC/JOB}" gate "agentctl start --profile small --package - --repo a/b --after $bad"
done
# --- ap stop during a flow's first run, then resume (it once waited for itself forever) ---
printf 'steps:\n  build:\n    profile: small\n    brief: SLEEP=12 build it\n  fix:\n    followup_of: build\n    after: build\n    message: fix it\n' > "$T/s63.yaml"
for v in recorded missing; do
  cid=$(ap chain start "$T/s63.yaml" 2>/dev/null); bj=$(ap chain status "$cid" --json | jq -r '.steps[0].job')
  wait_status "$bj" running; sleep 1
  ap stop "$bj" >/dev/null; runner_gone "$bj" || true
  check "stopped first run: its outcome is recorded ($v)" is "$(mf "$bj" .start_outcome)" stopped  # stopped well within its 12 s
  # a job stopped before this was fixed has no outcome
  [[ "$v" == recorded ]] || { jq '.start_outcome = null' "$J/$bj/meta.json" > "$T/m63" && cat "$T/m63" > "$J/$bj/meta.json"; }
  ap chain resume "$cid" >/dev/null
  rc=0; ap chain wait "$cid" --timeout 60 >/dev/null 2>&1 || rc=$?
  check "resume after ap stop: the flow finishes (outcome $v)" is "$rc:$(ap chain status "$cid" --json | jq -r '[.steps[].state] | join(",")')" "0:done,done"
  ap chain stop "$cid" >/dev/null 2>&1 || true; ap chain delete "$cid" >/dev/null
done
cp "$T/config.before-63" "$AGENT_POOL_CONFIG"

echo "64. ap start --local: jobs in sandboxes on this computer"
export AGENT_POOL_LOCAL_DIR="$T/local home" AGENT_POOL_LOCAL_POLL=0.3
L="$AGENT_POOL_LOCAL_DIR/local"; lget() { sed -n "s/^$2=//p" "$L/$1/meta"; }
# Earlier sections leave stored secrets and settings in the fake sbx: these start from none.
rm -rf "$FAKE_SBX_DIR/secrets" "$FAKE_SBX_DIR/secret-store" "$FAKE_SBX_DIR"/setting.* "$FAKE_SBX_DIR.volumes"; unset FAKE_SBX_OPENAI
LP="$T/projL"; git init -q -b main "$LP"; cd "$LP"; echo base > README.md; git add -A; git commit -qm base
git remote add origin https://github.com/test/projl.git; git init -q --bare "$FAKE_REMOTES/test/projl.git"; git push -q origin main 2>/dev/null
echo "local edit" >> README.md; echo x > local-only.txt
lerr() { "$@" 2>&1 >/dev/null </dev/null || true; }
nboxes() { find "$FAKE_SBX_DIR" -maxdepth 1 -name 'ap-l-*' | wc -l; }
check "no login yet: says how to log in" grep -q "ap local login" <<<"$(echo x | ap start --local --desc d 2>&1)"
mkdir -p "$AGENT_POOL_LOCAL_DIR"; echo "CLAUDE_CODE_OAUTH_TOKEN=localtok" > "$AGENT_POOL_LOCAL_DIR/claude.env"
check "refuses while sandboxes can use the ssh keys" grep -q "ap local setup" <<<"$(echo x | ap start --local --desc d 2>&1)"
check "ap local setup turns that off" grep -q "ssh keys of this computer: not available" <<<"$(ap local setup)"
check "ap local set" is "$(ap local set MEM_GB 1)" "MEM_GB=1"
nope "ap local set refuses other values" ap local set MAX_JOBS 0
idx=$(git rev-parse :README.md); st0=$(git status --porcelain)
idl=$(printf 'do it: 100%% & "quotes" $HOME\n' | ap start --local --desc "local work" --model opus --effort high --include-untracked 2>"$T/l.err")
check "id of a local job" matches "$idl" '^l-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$'
check "start prints size, model and limit" grep -q "local sandbox (2 cpu / 1 GB) | opus/high | limit 3h | running" "$T/l.err"
out=$(ap wait "$idl" --timeout 60); rc=$?
check "wait: done, with the result" bash -c '[[ $1 == 0 && "$2" == *": done | local"* && "$2" == *"did the thing"* ]]' _ "$rc" "$out"
check "uncommitted and untracked files were sent" grep -q "saw-untracked=yes, saw-edit=yes" <<<"$out"
check "the login reached the agent, and no file in the sandbox" bash -c "grep -q 'oauth=localtok' '$FAKE_SBX_DIR/ap-$idl/home/agent/claude-args.log' && ! grep -rl localtok '$FAKE_SBX_DIR/ap-$idl/home/agent' | grep -v claude-args.log"
check "instructions: filled in, no push" bash -c "f='$FAKE_SBX_DIR/ap-$idl/home/agent/system-prompt.txt'; grep -q 'agent/$idl' \"\$f\" && grep -q 'Do NOT push' \"\$f\" && ! grep -q '{{' \"\$f\""
check "the branch is in the repository" bash -c "git cat-file -e 'sandbox/agent/$idl:work.txt'"
nope "nothing went to GitHub" git ls-remote --exit-code origin "refs/heads/agent/*"
check "checkout, index and branches untouched" is "$(git rev-parse :README.md) $(git status --porcelain) $(git branch | tr -d ' *\n')" "$idx $st0 main"
check "sandbox stopped after the run" is "$(cat "$FAKE_SBX_DIR/ap-$idl/state")" stopped
check "no folder of this computer is shared" is "$(cat "$FAKE_SBX_DIR/ap-$idl/create-args")" "--name ap-$idl --cpus 2 --memory 1g --skills off --no-progress claude"
check "it was started detached (sbx stops others after a while)" test -e "$FAKE_SBX_DIR/ap-$idl/detached"
check "logs" grep -q "\[Bash\] make test" <<<"$(ap logs "$idl")"
check "result shows usage" grep -q "turns" <<<"$(ap result "$idl")"
check "ap list shows local jobs first" bash -c "ap list 2>/dev/null | head -2 | grep -q '$idl .*local work'"
check "ap fetch" grep -q "fetched sandbox/agent/$idl" <<<"$(ap fetch "$idl")"
echo "second round" | ap followup "$idl" >/dev/null; out=$(ap wait "$idl" --timeout 60)
check "followup continues the conversation" bash -c '[[ "$1" == *"runs 2"* && "$1" == *"resume=sess-"* && "$1" == *"prompt=second round"* ]]' _ "$out"
check "an older run's result" grep -q "prompt=do it" <<<"$(ap result "$idl" --run 1)"
echo "third" | ap followup "$idl" --fresh >/dev/null; out=$(ap wait "$idl" --timeout 60)
check "followup --fresh starts a new conversation" grep -q "resume=none" <<<"$out"
echo "FAIL now" | ap followup "$idl" >/dev/null; rc=0; ap wait "$idl" --timeout 60 >/dev/null || rc=$?
check "a failing agent: failed, exit 1" is "$rc $(lget "$idl" STATE)" "1 failed"
echo "NORESULT NOEVENT" | ap followup "$idl" >/dev/null; out=$(ap wait "$idl" --timeout 60) || true
check "no result event: failed, and no result of an earlier run is shown" bash -c '[[ "$1" == *": failed"* && "$1" == *"no result.md from run 5"* ]]' _ "$out"
ap followup "$idl" --timeout 1 --run 'sleep 20' >/dev/null; ap wait "$idl" --timeout 60 >/dev/null || true
check "run limit" is "$(lget "$idl" STATE)" timed_out
ap followup "$idl" --run 'git rev-parse --abbrev-ref HEAD; exit 3' >/dev/null; out=$(ap wait "$idl" --timeout 60) || true
check "script run" bash -c '[[ "$1" == *": failed"* && "$1" == *"agent/$2"* && "$1" == *"Exit code: 3"* ]]' _ "$out" "$idl"
ap followup "$idl" --run 'echo partial > p.txt; git add p.txt; git commit -qm partial; echo $$ > ~/pid; exec sleep 300' >/dev/null
for _ in $(seq 40); do [[ -s "$FAKE_SBX_DIR/ap-$idl/home/agent/pid" ]] && break; sleep 0.25; done
rc=0; ap wait "$idl" --timeout 1 >/dev/null || rc=$?
check "wait --timeout: exit 124 while it runs" is "$rc" 124
check "one at a time: a second start is refused" grep -q "limit 1" <<<"$(lerr ap start --local --desc d --run true)"
check "a followup while it runs is refused" grep -q "still running" <<<"$(lerr ap followup "$idl" --run true)"
check "stop" grep -q "stopped $idl" <<<"$(ap stop "$idl")"
check "stop keeps the commits" git cat-file -e "sandbox/agent/$idl:p.txt"
nope "stop ends the running command" kill -0 "$(cat "$FAKE_SBX_DIR/ap-$idl/home/agent/pid")" 2>/dev/null
# --- the PC restarted: the runner is gone, nothing recorded ---
ap followup "$idl" --run 'sleep 300' >/dev/null
rp=$(cat "$FAKE_SBX_DIR/ap-$idl/home/agent/job/runs/9/pid"); pkill -KILL -s "$rp" 2>/dev/null || kill -KILL "$rp"
ap wait "$idl" --timeout 30 >/dev/null || true
check "interrupted run: stopped, says how to go on" bash -c '[[ "$1" == stopped && "$2" == *interrupted*followup* ]]' _ "$(lget "$idl" STATE)" "$(lget "$idl" REASON)"
# --- refused options, failed start ---
n=$(nboxes)
for o in "--after j-1" "--until true" "--provider x" "--mem 0" "--timeout 0" "--effort huge" "--model a;b"; do
  read -r k v <<<"$o"; nope "refused: $o" bash -c 'echo x | ap start --local --desc d "$1" "$2" >/dev/null 2>&1' _ "$k" "$v"
done
nope "an empty brief is refused" bash -c 'echo " " | ap start --local --desc d 2>/dev/null'
FAKE_SBX_EXEC_FAIL=bootstrap.sh; export FAKE_SBX_EXEC_FAIL
nope "a start that fails in the sandbox" bash -c 'echo x | ap start --local --desc d 2>/dev/null'
unset FAKE_SBX_EXEC_FAIL
check "failed starts leave nothing behind" is "$(nboxes) $(find "$L" -mindepth 1 -maxdepth 1 | wc -l) $(git for-each-ref refs/agent-pool | wc -l)" "$n 1 1"
# --- the launch's reply gets lost: the agent may be at work, so nothing is removed ---
idz=$(FAKE_SBX_EXEC_LOST='run.sh launch' ap start --local --desc lost --run 'echo k > kept.txt; git add kept.txt; git commit -qm kept' 2>"$T/l.err") || idz=none
check "a lost launch reply: the job is kept" matches "$idz" '^l-'
ap wait "$idz" --timeout 60 >/dev/null 2>&1 || true
check "  and its commit arrives" git cat-file -e "sandbox/agent/$idz:kept.txt"
ap delete "$idz" --remote-branch >/dev/null 2>&1 || true
check "a launch that never happened leaves nothing behind" bash -c '[[ "$1" == *"could not start the agent"* ]]' _ "$(FAKE_SBX_EXEC_FAIL='run.sh launch' lerr ap start --local --desc d --run true)"
check "  (no sandbox, no record)" is "$(nboxes) $(find "$L" -mindepth 1 -maxdepth 1 | wc -l)" "$n 1"
# --- commits that could not be brought over ---
FAKE_SBX_EXEC_FAIL="run.sh bundle"; export FAKE_SBX_EXEC_FAIL
ap followup "$idl" --run 'echo late > late.txt; git add late.txt; git commit -qm late' >/dev/null; sleep 1
ap result "$idl" >/dev/null 2>&1 || true
check "branch not reachable: the job is not called done" is "$(lget "$idl" STATE)" running
nope "and delete refuses" ap delete "$idl" 2>/dev/null
unset FAKE_SBX_EXEC_FAIL
ap wait "$idl" --timeout 30 >/dev/null || true
check "the next look brings it over" git cat-file -e "sandbox/agent/$idl:late.txt"
# --- the sandbox isn't visible for a moment (another storage folder) ---
lrun() { ap followup "$idl" "$@" >/dev/null && { ap wait "$idl" --timeout 60 || true; }; }
ap followup "$idl" --run 'echo v > vis.txt; git add vis.txt; git commit -qm vis' >/dev/null
for _ in $(seq 60); do git -C "$FAKE_SBX_DIR/ap-$idl/home/agent/workspace/repo" cat-file -e HEAD:vis.txt 2>/dev/null && break; sleep 0.25; done; sleep 1
mv "$FAKE_SBX_DIR/ap-$idl" "$T/hidden"
check "sandbox not visible: says so, the job stays open" grep -q "another storage folder" <<<"$(lerr ap result "$idl")"
check "  (state)" is "$(lget "$idl" STATE)" running
nope "  delete refuses" ap delete "$idl" 2>/dev/null
mv "$T/hidden" "$FAKE_SBX_DIR/ap-$idl"; ap wait "$idl" --timeout 30 >/dev/null || true
check "  visible again: its commit arrives" git cat-file -e "sandbox/agent/$idl:vis.txt"
check "a service with another storage folder is refused" grep -q "another storage folder" <<<"$(SANDBOXES_STORAGE_ROOT=/a/b FAKE_SBX_LOGS='/c/d/daemon.log' lerr ap start --local --desc d --run true)"
# --- the record is written before the launch, so a killed ap loses no run ---
lrun --run "cp '$L/$idl/meta' ~/meta-seen" >/dev/null; r=$(lget "$idl" RUNS)
check "a followup is on record before it runs" bash -c "grep -qx 'RUNS=$r' '$FAKE_SBX_DIR/ap-$idl/home/agent/meta-seen' && grep -qx STATE=running '$FAKE_SBX_DIR/ap-$idl/home/agent/meta-seen'"
# --- two waits and a followup at once: nobody stops the other's run ---
export FAKE_SBX_STOP_DELAY=2
ap followup "$idl" --run 'sleep 1' >/dev/null
ap wait "$idl" --timeout 60 >/dev/null & w1=$!; ap wait "$idl" --timeout 60 >/dev/null & w2=$!
wait -n "$w1" "$w2" || true; ap followup "$idl" --run 'sleep 3; echo survived' >/dev/null
check "a late stop doesn't reach the next run" grep -q "survived" <<<"$(ap wait "$idl" --timeout 60)"
wait "$w1" "$w2" || true; unset FAKE_SBX_STOP_DELAY
echo "999999999 1" > "$L/$idl/.lock"
check "the lock of a dead ap is taken over" grep -q "after-lock" <<<"$(lrun --run 'echo after-lock')"
# many processes at once; about half of them die with the lock, the others give it back (moved aside here)
cat > "$T/lock1.sh" <<'EOF'
source "$1/client/local/ap-local.sh"
until l_take "$2/k"; do sleep 0.02; done
mkdir "$2/in" 2>/dev/null || echo twice >> "$2/bad"
echo x >> "$2/n"; rmdir "$2/in"
(( RANDOM % 2 )) || mv "$2/k" "$2/old.$$"
EOF
mkdir "$T/lk"; pids=()
for _ in 1 2 3 4 5 6; do ( for _ in $(seq 15); do bash "$T/lock1.sh" "$ROOT" "$T/lk"; done ) & pids+=("$!"); done; wait "${pids[@]}"
check "the lock never has two owners, also when owners die with it" is "$(wc -l < "$T/lk/n") $(cat "$T/lk/bad" 2>/dev/null)" "90 "
# --- what the sandbox sends back is not trusted ---
lrun --run 'git tag v9; echo t > t.txt; git add t.txt; git commit -qm t; sed -i "s/bundle create -q - /bundle create -q - --tags /" ~/job/run.sh' >/dev/null
check "its commits arrive" git cat-file -e "sandbox/agent/$idl:t.txt"
check "its tags don't" is "$(git tag)" ""
out=$(lrun --run 'printf "\033]0;evil\007A\302\233B \303\274\n"')
check "terminal escapes are removed, umlauts stay" bash -c '[[ "$1" == *"]0;evilAB ü"* && "$1" != *$'"'"'\e'"'"'* ]]' _ "$out"
# --- one failing sbx call ---
once() { local f=$1; shift; FAKE_SBX_EXEC_FAIL="$f" ap "$@" >/dev/null 2>&1 || true; }
ap followup "$idl" --run 'git checkout -q --detach; echo h > h.txt; git add h.txt; git commit -qm h; echo rep > ~/job/result.md' >/dev/null; sleep 1
once "run.sh summary" result "$idl"
check "the summary fails once: the job stays open" is "$(lget "$idl" STATE)" running
once "result.md" result "$idl"
check "the result fails once: the job stays open" is "$(lget "$idl" STATE)" running
check "delete of a running job looks at what the run left" grep -q "another branch" <<<"$(lerr ap delete "$idl")"
lrun --run "git checkout -q -B agent/$idl" >/dev/null
sed -i 's/put state running;;$/put state running; [[ ! -e ~\/lose ]] || exit 1;;/' "$FAKE_SBX_DIR/ap-$idl/home/agent/job/run.sh"
touch "$FAKE_SBX_DIR/ap-$idl/home/agent/lose"
check "the answer to the launch is lost: followup goes on" grep -qE "\| (running|done)$" <<<"$(ap followup "$idl" --run 'echo l > l.txt; git add l.txt; git commit -qm l' 2>/dev/null)"
rm "$FAKE_SBX_DIR/ap-$idl/home/agent/lose"; ap wait "$idl" --timeout 30 >/dev/null || true
check "  and its commit arrives" git cat-file -e "sandbox/agent/$idl:l.txt"
out=$(lrun --run 'rm -f ~/job/run.sh; echo alone')
check "run.sh deleted by the agent: still collected" grep -q "alone" <<<"$out"
# --- commits elsewhere ---
out=$(lrun --run "git checkout -q -b fix; echo o > o.txt; git add o.txt; git commit -qm o")
check "commits on another branch: a warning" grep -q "1 commit(s) are on another branch" <<<"$out"
check "  and delete refuses" grep -q "another branch" <<<"$(lerr ap delete "$idl")"
out=$(lrun --run "git checkout -q agent/$idl; git merge -q fix; git branch -q -D fix")
nope "  merged: no warning" grep -q "another branch" <<<"$out"
out=$(lrun --run "git branch -m renamed; echo o2 > o2.txt; git add o2.txt; git commit -qm o2")
check "a renamed branch: a warning" grep -q "another branch" <<<"$out"
lrun --run "git branch -m agent/$idl" >/dev/null
# --- ap stop keeps the conversation and an early result ---
echo "SLEEP=60 long" | ap followup "$idl" --fresh >/dev/null; r=$(lget "$idl" RUNS)
for _ in $(seq 40); do grep -q assistant "$FAKE_SBX_DIR/ap-$idl/home/agent/job/runs/$r/log.jsonl" 2>/dev/null && break; sleep 0.25; done
echo "early notes" > "$FAKE_SBX_DIR/ap-$idl/home/agent/job/result.md"
sid=$(jq -r 'select(.session_id) | .session_id' "$FAKE_SBX_DIR/ap-$idl/home/agent/job/runs/$r/log.jsonl" | head -1)
ap stop "$idl" >/dev/null
check "stop keeps an early result.md" grep -q "early notes" <<<"$(ap result "$idl")"
echo "go on" | ap followup "$idl" >/dev/null
check "and the followup continues that conversation" grep -q "resume=$sid" <<<"$(ap wait "$idl" --timeout 60)"
lrun --run 'kill -9 $$' >/dev/null
check "a killed run is not called a timeout" is "$(lget "$idl" STATE) $(lget "$idl" REASON | cut -d, -f1)" "failed killed"
# --- ap killed during a start ---
( exit 0 ) & dead=$!; wait "$dead"
sed -i "s/^STATE=.*/STATE=starting/; s/^STARTER=.*/STARTER=$dead/; s/^RUNS=.*/RUNS=1/" "$L/$idl/meta"; cp "$L/$idl/meta" "$T/meta64"
mv "$FAKE_SBX_DIR/ap-$idl/home/agent/job/runs/1" "$T/run1"
ap result "$idl" >/dev/null
check "a start that was killed: failed" is "$(lget "$idl" STATE) $(lget "$idl" REASON)" "failed its start was interrupted"
cp "$T/meta64" "$L/$idl/meta"; mv "$T/run1" "$FAKE_SBX_DIR/ap-$idl/home/agent/job/runs/1"; ap result "$idl" >/dev/null
check "killed after the agent was started: its run counts" is "$(lget "$idl" STATE)" "done"
# --- the server's list ---
check "ap list --json stays JSON" jq -e . <<<"$(ap list --json 2>/dev/null)"
check "ap list works without sbx" grep -q "^ID " <<<"$(AGENT_POOL_SBX=/nonexistent ap list 2>/dev/null)"
# --- GitHub secret, storage ---
echo ghsecret | sbx secret set github
check "a GitHub secret in sbx is refused" grep -q "push to GitHub as you" <<<"$(lerr ap start --local --desc d --run true)"
ap local set ALLOW_GITHUB yes >/dev/null
sbx secret rm github; ap local set ALLOW_GITHUB no >/dev/null
nope "storage can't change while there are jobs" ap local setup --storage "$T/st1" 2>/dev/null
ap delete "$idl" --remote-branch >/dev/null
check "delete removes sandbox, record and refs" is "$(nboxes) $(find "$L" -mindepth 1 | wc -l) $(git for-each-ref refs/agent-pool refs/remotes/sandbox | wc -l)" "0 0 0"
check "an unknown local id" grep -q "no such local job" <<<"$(lerr ap wait l-20260101-000000-abcd)"
nope "an id that is a path" ap delete "l-../../x" 2>/dev/null
# --- the agent replaces the repository ---
idg=$(ap start --local --desc "gone" --run 'cd /; rm -rf ~/workspace/repo; sleep 0.2' 2>/dev/null); ap wait "$idg" --timeout 40 >/dev/null || true
check "repository gone: the job ends as failed, not stuck" bash -c '[[ "$1" == failed && "$2" == *missing* ]]' _ "$(lget "$idg" STATE)" "$(lget "$idg" REASON)"
nope "  and delete needs --force" ap delete "$idg" 2>/dev/null
ap delete "$idg" --force >/dev/null
# --- a start killed before its sandbox was made; another process has its pid now ---
mkdir "$L/l-20260101-000000-0001"; printf 'STATE=starting\nSTARTER=%s 1\nRUNS=1\nGITDIR=%s\n' $$ "$LP/.git" > "$L/l-20260101-000000-0001/meta"
check "a reused pid doesn't keep a dead start alive, and delete needs no --force" grep -q "^deleted" <<<"$(ap delete l-20260101-000000-0001)"
# --- a snapshot is what is in the files now ---
printf AAA > same.txt; git add same.txt; git commit -qm same; printf BBB > same.txt; sleep 1.1
ids=$(ap start --local --desc "same size" --run 'cat same.txt' 2>/dev/null)
check "an edit of the same size right after a commit is sent" grep -q "^BBB" <<<"$(ap wait "$ids" --timeout 40)"
ap delete "$ids" >/dev/null; printf BBBB > same.txt; git init -q nested
check "files that can't be read: nothing is started" grep -q "could not read the working tree" <<<"$(lerr ap start --local --desc d --include-untracked --run true)"
check "  the same on the server" bash -c 'echo x | ap start --profile small --include-untracked --desc d 2>&1 | grep -q "could not read the working tree"'
rm -rf nested; git checkout -q same.txt
# --- worktree removed after the run; shallow clone ---
git worktree add -q "$T/wt" -b wt; idw=$(cd "$T/wt" && ap start --local --desc wt --run 'echo w > w.txt; git add w.txt; git commit -qm w' 2>/dev/null)
git worktree remove --force "$T/wt"; ap wait "$idw" --timeout 40 >/dev/null || true
check "a job from a worktree that is gone: its branch arrives" git cat-file -e "sandbox/agent/$idw:w.txt"
ap delete "$idw" --remote-branch >/dev/null; git branch -q -D wt
check "  and its refs are removed" is "$(git for-each-ref refs/agent-pool refs/remotes/sandbox | wc -l)" 0
git clone -q --depth 1 "file://$LP" "$T/shallow"
check "a shallow clone is refused with the way out" bash -c "cd '$T/shallow' && ap start --local --desc d --run true 2>&1 | grep -q unshallow"
# --- staged new files and many untracked ones ---
echo s > staged.txt; git add staged.txt; mkdir many; ( cd many; for i in $(seq 4000); do : > "a-rather-long-file-name-$i"; done )
idm=$(ap start --local --desc "many" --run 'cat staged.txt; ls many 2>/dev/null | wc -l' 2>"$T/l.err") || idm=none
out=$(ap wait "$idm" --timeout 60 2>&1) || true; rm -rf many; git rm -q --cached staged.txt; rm staged.txt
check "a staged new file is sent; 4000 untracked ones don't break the start" bash -c '[[ "$1" == *$'"'"'\ns\n0\n'"'"'* ]]' _ "$out"
ap delete "$idm" >/dev/null || true
( cd "$T" && ap local setup --storage ./st2 >/dev/null )
check "a relative storage folder is stored as an absolute one" is "$(sed -n 's/^STORAGE=//p' "$AGENT_POOL_LOCAL_DIR/local.conf")" "$T/st2"
# --- the other agents: codex, vibe, agy (--harness) ---
printf 'do it\n' > "$T/brief64.md"
home() { echo "$FAKE_SBX_DIR/ap-$1/home/agent"; }
go() { echo "$2" | ap followup "$1" "${@:3}" >/dev/null 2>"$T/l.err" && { ap wait "$1" --timeout 60 2>&1 || true; }; }   # ID MESSAGE [OPTIONS]
made() { cat "$FAKE_SBX_DIR/ap-$1/create-args"; }
common() { echo "--name ap-$1 --cpus 2 --memory 1g --skills off --no-progress"; }
n=$(nboxes)
for h in codex vibe agy; do
  check "$h: no login: says which command, nothing is created" bash -c '[[ "$1" == *"ap local login $2"* ]]' _ "$(lerr ap start --local --harness $h --desc d --brief-file "$T/brief64.md")" "$h"
done
check "  (nothing)" is "$(nboxes) $(find "$L" -mindepth 1 -maxdepth 1 | wc -l)" "$n 0"
out=$(ap local)
check "ap local: the logins that are missing" bash -c '[[ "$1" == *"Claude login: stored"* && "$1" == *"Codex login: missing"* && "$1" == *"Vibe login: missing"* && "$1" == *"agy login: missing"* ]]' _ "$out"
check "local login codex: the command to run" grep -q "sbx secret set openai --oauth" <<<"$(ap local login codex </dev/null)"
check "local login vibe: the command to run" grep -q "sbx secret set mistral" <<<"$(ap local login vibe </dev/null)"
check "local login agy: the command to run, with the kit" grep -qF -- "--kit \"$ROOT/kits/antigravity-mixin\" shell -- agy" <<<"$(ap local login agy </dev/null)"
nope "local login: unknown agent" ap local login gpt 2>/dev/null
for o in "--harness gpt" "--harness vibe --effort medium" "--harness claude --effort ultra" "--harness codex --model x[1m]" "--harness agy --effort ultra"; do
  read -r -a oa <<<"$o"; nope "refused: $o" bash -c 'ap start --local --desc d --brief-file "$0" "$@" >/dev/null 2>&1' "$T/brief64.md" "${oa[@]}"
done
mv "$AGENT_POOL_LOCAL_DIR/claude.env" "$T/claude.env.64"
idr=$(ap start --local --desc run --run true 2>/dev/null); ap wait "$idr" --timeout 40 >/dev/null || true
check "--run needs no login and uses the claude image" is "$(made "$idr") $(lget "$idr" STATE)" "$(common "$idr") claude done"
ap delete "$idr" >/dev/null
idr=$(ap start --local --harness codex --desc run --run true 2>/dev/null); ap wait "$idr" --timeout 40 >/dev/null || true
check "--run --harness codex uses its image, no login" is "$(made "$idr") $(lget "$idr" STATE)" "$(common "$idr") codex done"
ap delete "$idr" >/dev/null
mv "$T/claude.env.64" "$AGENT_POOL_LOCAL_DIR/claude.env"

# codex
export FAKE_SBX_OPENAI=apikey
check "codex: an API key in sbx gets a warning" grep -q "does not look like a ChatGPT login" <<<"$(FAKE_SBX_EXEC_FAIL=bootstrap.sh lerr ap start --local --harness codex --desc d --brief-file "$T/brief64.md")"
export FAKE_SBX_OPENAI=oauth
check "ap local: codex login stored" grep -q "Codex login: stored" <<<"$(ap local)"
idc=$(echo "build it" | OPENAI_API_KEY=hostkey CODEX_API_KEY=hostkey CLAUDE_CODE_OAUTH_TOKEN=hosttok ap start --local --harness codex --effort ultra --desc "codex work" 2>"$T/l.err")
check "codex: start line" grep -q "| codex default/ultra |" "$T/l.err"
check "codex: create arguments" is "$(made "$idc")" "$(common "$idc") codex"
check "  jq and procps are installed if the image lacks them" grep -q "APT_PACKAGES=jq procps .*ap-$idc bash" "$FAKE_SBX_DIR/calls.log"
out=$(ap wait "$idc" --timeout 60) || true
check "codex: done, with the result and its usage" bash -c '[[ "$1" == *": done | local"* && "$1" == *"codex did the thing"* && "$1" == *"last run: codex default | in 600 out 200 cache-r 400 | turns 1"* ]]' _ "$out"
check "codex: its commit is here" git cat-file -e "sandbox/agent/$idc:codex-work.txt"
check "codex: command line, no model by default" grep -qx -- "exec --json --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check -C $(home "$idc")/workspace/repo -c check_for_update_on_startup=false -c model_reasoning_effort=ultra -" "$(home "$idc")/codex-args"
check "codex: instructions in front of the first prompt" bash -c 'grep -q "agent/$2" "$1" && grep -q "Do NOT push" "$1" && grep -q "build it" "$1"' _ "$(home "$idc")/codex-stdin" "$idc"
check "codex: logs" grep -q "\[Bash\] bash -lc 'make test'" <<<"$(ap logs "$idc")"
out=$(go "$idc" "second" --model gpt-x)
check "codex: followup resumes the thread, flags before resume" grep -q -- "-m gpt-x -c model_reasoning_effort=ultra resume th-1 -$" "$(home "$idc")/codex-args"
check "codex: only the message, with this run's time limit" bash -c 'grep -q second "$1" && grep -q "This run may take 3h" "$1" && ! grep -q "Do NOT push" "$1"' _ "$(home "$idc")/codex-stdin"
check "codex: usage of this run only" grep -q "in 600 out 200 cache-r 400" <<<"$out"
out=$(go "$idc" "third" --fresh)
check "codex: --fresh is a new thread, with instructions and the last result" bash -c '[[ "$1" == *"thread=th-2, resume=none"* ]] && grep -q "Do NOT push" "$2" && grep -q "thread=th-1, resume=th-1" "$2"' _ "$out" "$(home "$idc")/codex-stdin"
FAKE_CODEX_REPLAY="$ROOT/tests/fixtures/codex/exec-auth-expired.jsonl" FAKE_CODEX_REPLAY_RC=0 go "$idc" "auth" >/dev/null
check "codex: a failed turn with exit 0 is failed, and says to log in" bash -c '[[ "$1" == failed && "$2" == *401*"ap local login codex"* ]]' _ "$(lget "$idc" STATE)" "$(lget "$idc" REASON)"
out=$(FAKE_CODEX_RESUME_FAIL=1 go "$idc" "lost")
check "codex: a thread that can't be resumed: a new one" bash -c '[[ "$1" == *": done"* && "$1" == *"resume=none"* ]]' _ "$out"
check "  and the log says so" grep -q "could not resume" <<<"$(ap logs "$idc")"
go "$idc" "SLEEP=20" --timeout 2 >/dev/null
check "codex: run limit" is "$(lget "$idc" STATE)" timed_out
echo "SLEEP=60" | ap followup "$idc" >/dev/null; r=$(lget "$idc" RUNS)
for _ in $(seq 40); do grep -q command_execution "$(home "$idc")/job/runs/$r/log.jsonl" 2>/dev/null && break; sleep 0.25; done
check "codex: stop" grep -q "stopped $idc" <<<"$(ap stop "$idc")"
s=$(cat "$(home "$idc")/job/session"); go "$idc" "go on" >/dev/null
check "codex: and continue that thread" grep -q -- "resume $s -$" "$(home "$idc")/codex-args"
check "codex: no Claude token and no API key of this computer" is "$(sort -u "$(home "$idc")/codex-env")" "claude_tok=none openai=none codex_key=none"
nope "  no env file is passed" grep -q "env-file.*ap-$idc " "$FAKE_SBX_DIR/calls.log"
ap delete "$idc" >/dev/null; unset FAKE_SBX_OPENAI

# vibe
echo k | sbx secret set mistral
check "ap local: vibe login stored" grep -q "Vibe login: stored" <<<"$(ap local)"
nvol() { find "$FAKE_SBX_DIR.volumes" -type f 2>/dev/null | wc -l | tr -d ' '; }
FAKE_SBX_EXEC_FAIL=bootstrap.sh lerr ap start --local --harness vibe --desc t --run true >/dev/null
check "vibe: a failed start leaves no data volume" is "$(nvol)" 0
idv=$(FAKE_SBX_NO_VOLUMES=1 ap start --local --harness vibe --desc t --run true 2>/dev/null); ap wait "$idv" --timeout 40 >/dev/null || true
check "vibe: an sbx without volume commands: delete works, and changes nothing else" bash -c 'FAKE_SBX_NO_VOLUMES=1 ap delete "$1" >/dev/null && [[ $2 == 1 ]]' _ "$idv" "$(nvol)"
rm -rf "$FAKE_SBX_DIR.volumes"
idv=$(echo "build it" | MISTRAL_API_KEY=hostkey CLAUDE_CODE_OAUTH_TOKEN=hosttok ap start --local --harness vibe --effort high --desc "vibe work" 2>"$T/l.err")
check "vibe: create arguments" is "$(made "$idv")" "$(common "$idv") -t ghcr.io/pixelplanet/vibe-image@sha256:42f328b2ae9467732805bceaf5fde1b6b5867d427c6579c75c11a11f1cffa788 docker.io/sbx/vibe:2.25.5"
out=$(ap wait "$idv" --timeout 60) || true
check "vibe: done, with the result and its usage" bash -c '[[ "$1" == *": done | local"* && "$1" == *"vibe did the thing"* && "$1" == *"last run: vibe mistral-5-flash | in 2500 out 100 cache-r 2500 |"* ]]' _ "$out"
check "vibe: its commit is here" git cat-file -e "sandbox/agent/$idv:vibe-work.txt"
check "vibe: model, thinking and a session id of ours" grep -qE -- "--session-id [0-9a-f-]{36} --model mistral-5-flash --thinking high$" "$(home "$idv")/vibe-args"
check "vibe: config and instructions" bash -c 'grep -qx "active_model = \"mistral-5-flash\"" "$1/vibe-config.toml" && grep -q "agent/$2" "$1/vibe-agents.md" && grep -q "Do NOT push" "$1/vibe-agents.md"' _ "$(home "$idv")" "$idv"
check "vibe: logs" grep -q "\[result\] finished" <<<"$(ap logs "$idv")"
s=$(cat "$(home "$idv")/job/session"); out=$(go "$idv" "second" --model mistral-5-nano)
check "vibe: --model on a session: says it keeps its model" grep -q "keeps its model.*--fresh" "$T/l.err"
check "vibe: followup resumes, without model and thinking" bash -c 'l=$(tail -1 "$1"); [[ "$l" == *"--resume $2" && "$l" != *--model* && "$l" != *--thinking* ]]' _ "$(home "$idv")/vibe-args" "$s"
check "  the record keeps the session's model" is "$(lget "$idv" MODEL)" mistral-5-flash
out=$(go "$idv" "third" --fresh --model mistral-5-nano)
check "vibe: --fresh starts a session on the new model" bash -c '[[ "$1" == *"model=mistral-5-nano, resume=none"* ]] && grep -q "active_model = \"mistral-5-nano\"" "$2/vibe-config.toml"' _ "$out" "$(home "$idv")"
FAKE_VIBE_FAIL=class FAKE_VIBE_CLASS=rate_limit FAKE_VIBE_RC=0 go "$idv" "limit" >/dev/null
check "vibe: a failed turn with exit 0 is failed" bash -c '[[ "$1" == failed && "$2" == *"did not finish"* ]]' _ "$(lget "$idv" STATE)" "$(lget "$idv" REASON)"
FAKE_VIBE_NOEXPORT=1 go "$idv" "noexport" >/dev/null
check "vibe: no export, so no proof it worked: failed" is "$(lget "$idv" STATE)" failed
out=$(FAKE_VIBE_RESUME_FAIL=1 go "$idv" "lost")
check "vibe: a session that can't be resumed: a new one" bash -c '[[ "$1" == *": done"* && "$1" == *"resume=none"* ]]' _ "$out"
go "$idv" "SLEEP=20" --timeout 8 >/dev/null
check "vibe: its own deadline is a time limit" is "$(lget "$idv" STATE)" timed_out
echo "SLEEP=60" | ap followup "$idv" --fresh >/dev/null; r=$(lget "$idv" RUNS)
for _ in $(seq 40); do [[ -s "$(home "$idv")/job/runs/$r/log.jsonl" ]] && break; sleep 0.25; done
ap stop "$idv" >/dev/null; s=$(cat "$(home "$idv")/job/session"); go "$idv" "go on" >/dev/null
check "vibe: stop, then the same session goes on" bash -c '[[ $(tail -1 "$1") == *"--resume $2" ]]' _ "$(home "$idv")/vibe-args" "$s"
check "vibe: the VM has the proxy's placeholder, no key and no Claude token" is "$(sort -u "$(home "$idv")/vibe-env" "$(home "$idv")/vibe-claude" | tr '\n' ' ')" "MISTRAL_API_KEY=proxy-managed claude_tok=none "
check "vibe: its sandbox has a data volume" is "$(nvol)" 1
ap delete "$idv" >/dev/null
check "  which delete removes, after the sandbox" is "$(nvol)" 0
ap local set VIBE_TEMPLATE my/vibe:1 >/dev/null; ap local set VIBE_MODEL mistral-5-nano >/dev/null
idv=$(ap start --local --harness vibe --desc t --run true 2>/dev/null); ap wait "$idv" --timeout 40 >/dev/null || true
check "vibe: VIBE_TEMPLATE and VIBE_MODEL settings" bash -c '[[ "$1" == *" -t my/vibe:1 docker.io/"* && "$2" == mistral-5-nano ]]' _ "$(made "$idv")" "$(lget "$idv" MODEL)"
ap delete "$idv" >/dev/null; ap local set VIBE_TEMPLATE '' >/dev/null; ap local set VIBE_MODEL '' >/dev/null

# agy
( cd "$ROOT/kits" && ap local set AGY_KIT antigravity-mixin >/dev/null )
check "a relative AGY_KIT is stored as an absolute one" is "$(sed -n 's/^AGY_KIT=//p' "$AGENT_POOL_LOCAL_DIR/local.conf")" "$ROOT/kits/antigravity-mixin"
ap local set AGY_KIT '' >/dev/null
echo k | sbx secret set antigravity
check "ap local: agy login stored" grep -q "agy login: stored" <<<"$(ap local)"
bstate() { cat "$FAKE_SBX_DIR/sbx-kit-builder/state" 2>/dev/null || echo none; }
ida=$(echo "build it" | GEMINI_API_KEY=hostkey GOOGLE_API_KEY=hostkey ap start --local --harness agy --desc "agy work" 2>"$T/l.err")
check "agy: the kit builder that the create started is stopped" is "$(bstate)" stopped
check "agy: create arguments" is "$(made "$ida")" "$(common "$ida") --kit $ROOT/kits/antigravity-mixin -e AGY_CLI_DISABLE_AUTO_UPDATE=true -e SSH_CONNECTION=sandbox 0 sandbox 0 shell"
out=$(ap wait "$ida" --timeout 60) || true
check "agy: done, with the result and its usage" bash -c '[[ "$1" == *": done | local"* && "$1" == *"agy did the thing"* && "$1" == *"last run: agy default | in 1500 out 600 cache-r 9000 | turns 2"* ]]' _ "$out"
check "agy: command line and environment, no Claude token" grep -qx "model=none effort=none conv=none mode=accept-edits settings=none input_fmt=stream-json output_fmt=stream-json autoupdate=true ssh_conn=sandbox 0 sandbox 0 gemini_key=none claude_tok=none" "$(home "$ida")/agy-args.log"
check "agy: instructions in front of the first prompt" grep -q "Do NOT push" "$(home "$ida")/prompts.log"
check "agy: logs" grep -q "\[run_command\] make test" <<<"$(ap logs "$ida")"
s=$(cat "$(home "$ida")/job/session"); go "$ida" "second" --model gemini-x --effort low >/dev/null
check "agy: followup resumes; model and effort are passed" grep -q "model=gemini-x effort=low conv=$s " "$(home "$ida")/agy-args.log"
go "$ida" "third" --fresh >/dev/null
check "agy: --fresh is a new conversation" bash -c 'tail -1 "$1" | grep -q "conv=none "' _ "$(home "$ida")/agy-args.log"
go "$ida" "DENIED" >/dev/null
check "agy: refused actions with exit 0 are a failure" is "$(lget "$ida" STATE) $(lget "$ida" REASON)" "failed permission denied"
go "$ida" "FAIL" >/dev/null
check "agy: a failing turn, with its error" is "$(lget "$ida" STATE) $(lget "$ida" REASON)" "failed simulated agy failure"
go "$ida" "NOEVENT" >/dev/null
check "agy: no result event: failed" is "$(lget "$ida" STATE)" failed
check "followup: --harness is refused" grep -q "keeps its job's harness" <<<"$(lerr ap followup "$ida" --harness codex)"
ap delete "$ida" >/dev/null
echo running > "$FAKE_SBX_DIR/sbx-kit-builder/state"
ida=$(echo x | ap start --local --harness agy --desc t 2>/dev/null); ap wait "$ida" --timeout 40 >/dev/null || true
check "agy: a builder that ran before is left running" is "$(bstate)" running
ap delete "$ida" >/dev/null
echo stopped > "$FAKE_SBX_DIR/sbx-kit-builder/state"
FAKE_SBX_CREATE_FAIL=1 lerr ap start --local --harness agy --desc d --run true >/dev/null
check "agy: also after a create that fails" is "$(bstate)" stopped
echo true > "$FAKE_SBX_DIR/setting.ssh.agentForwardingEnabled"; echo running > "$FAKE_SBX_DIR/sbx-kit-builder/state"
check "ap local setup is not blocked by the kit builder" grep -q "ssh keys of this computer: not available" <<<"$(ap local setup 2>&1)"
check "  and stops it" is "$(bstate)" stopped
mkdir -p "$FAKE_SBX_DIR/mine"; echo running > "$FAKE_SBX_DIR/mine/state"; echo true > "$FAKE_SBX_DIR/setting.ssh.agentForwardingEnabled"
echo running > "$FAKE_SBX_DIR/sbx-kit-builder/state"
check "  another running sandbox still blocks it" grep -q "stop your running sandboxes first" <<<"$(ap local setup 2>&1)"
rm -rf "$FAKE_SBX_DIR/mine" "$FAKE_SBX_DIR/sbx-kit-builder"; ap local setup >/dev/null
ref="docker.io/someone/agy-kit@sha256:0000000000000000000000000000000000000000000000000000000000000000"
ap local set AGY_KIT "$ref" >/dev/null
ida=$(ap start --local --harness agy --desc t --run true 2>/dev/null); ap wait "$ida" --timeout 40 >/dev/null || true
check "agy: AGY_KIT may be a reference in one's own Docker Hub repository" bash -c '[[ "$1" == *"--kit $2 "* ]]' _ "$(made "$ida")" "$ref"
ap delete "$ida" >/dev/null; ap local set AGY_KIT '' >/dev/null
# the login itself (a terminal is needed)
if command -v script >/dev/null; then
alogin() { { script -qec "ap local login agy" /dev/null </dev/null 2>&1 || true; } | tr -d '\r'; }
out=$(FAKE_AGY_LOGIN=store FAKE_AGY_LOGIN_RC=1 alogin); check "local login agy: one was stored before and sbx run fails: says so" bash -c '[[ "$1" == *"sbx run failed (1)"*unchanged* ]] && ! grep -qx "agy login stored" <<<"$1"' _ "$out"
check "  the builder is stopped" is "$(bstate)" stopped
out=$(alogin); check "  there before and the run ends well: ap can't tell whether it was renewed" grep -q "can't tell whether this run renewed it" <<<"$out"
sbx secret rm antigravity
out=$(FAKE_AGY_LOGIN_RC=3 alogin); check "  nothing stored: an error" grep -q "no agy login was stored (sbx run ended with 3)" <<<"$out"
out=$(FAKE_AGY_LOGIN=store alogin); check "  stored now: says so" grep -q "agy login stored" <<<"$out"
else echo "  SKIPPED: 5 checks of ap local login agy (no `script` command here to give it a terminal)"; fi
echo k | sbx secret set antigravity
rm -rf "$FAKE_SBX_DIR/sbx-kit-builder"
sbx secret rm mistral; sbx secret rm antigravity
# --- another ap looks while the agent is being launched ---
FAKE_SBX_LAUNCH_SLOW=2 ap start --local --desc "slow launch" --run 'echo x > slow.txt; git add slow.txt; git commit -qm slow' > "$T/slow.id" 2>/dev/null & p=$!
idw=""; for _ in $(seq 100); do idw=$(grep -l '^DESC=slow launch' "$L"/*/meta 2>/dev/null | head -1) || true; [[ -z "$idw" ]] || ! grep -qx STATE=running "$idw" || break; sleep 0.1; done
idw=$(basename "$(dirname "$idw")"); ap status "$idw" >/dev/null 2>&1 || true; wait "$p" || true
out=$(ap wait "$idw" --timeout 60 2>&1 || true)
check "a look during the launch doesn't take the job for one that never started" bash -c '[[ "$1" == *": done"* ]] && git cat-file -e "sandbox/agent/$2:slow.txt"' _ "$out" "$idw"
ap delete "$idw" --remote-branch >/dev/null
# --- a pager on `ap logs` doesn't hold the job ---
idw=$(ap start --local --desc "long log" --run 'seq 60000' 2>/dev/null); ap wait "$idw" --timeout 60 >/dev/null || true
# (The reader takes one line and then nothing until the delete is through, however slow this computer is.)
{ ap logs "$idw" --tail 100000 2>/dev/null || true; } | { IFS= read -r _; : > "$T/pager.on"
  for _ in $(seq 600); do [[ ! -e "$T/pager.off" ]] || break; sleep 0.1; done; cat > "$T/long.log"; } & p=$!
for _ in $(seq 300); do [[ ! -e "$T/pager.on" ]] || break; sleep 0.1; done
check "a pager on ap logs doesn't hold the job" timeout 45 "$ROOT/client/ap" delete "$idw"
: > "$T/pager.off"; wait "$p" || true; check "  and all of it is shown" grep -qx 60000 "$T/long.log"
# --- a repository without GitHub ---
git remote remove origin
idn=$(ap start --local --desc "no remote" --run 'git remote | wc -l' 2>/dev/null); out=$(ap wait "$idn" --timeout 60)
check "works without a GitHub remote" bash -c '[[ "$1" == *": done"* && "$1" == *"branch: no commits"* ]]' _ "$out"
ap delete "$idn" >/dev/null
# --- installed copy (not next to a checkout) ---
FH2="$T/fakehome2"; mkdir -p "$FH2/.local/bin" "$T/projY"; git init -q "$T/projY"
HOME="$FH2" PATH="$FH2/.local/bin:$PATH" "$ROOT/client/install-claude.sh" --project "$T/projY" >/dev/null
idi=$(HOME="$FH2" "$FH2/.local/bin/ap" start --local --desc installed --run 'echo hi' 2>"$T/l.err") || cat "$T/l.err"
check "installed ap: --local works" grep -q ": done" <<<"$(HOME="$FH2" "$FH2/.local/bin/ap" wait "$idi" --timeout 60)"
check "installed ap: it has the agy kit" grep -qF -- "--kit \"$FH2/.local/share/agent-pool/kits/antigravity-mixin\"" <<<"$(HOME="$FH2" "$FH2/.local/bin/ap" local login agy </dev/null)"
HOME="$FH2" "$FH2/.local/bin/ap" delete "$idi" >/dev/null
unset AGENT_POOL_LOCAL_DIR AGENT_POOL_LOCAL_POLL; cd "$T/proj"

echo "65. ap start --cloud: jobs in Docker cloud sandboxes, and the protection of the credit"
export AGENT_POOL_LOCAL_DIR="$T/cloud home" AGENT_POOL_LOCAL_POLL=0.2 AGENT_POOL_CLOUD_POLL=0.02 AGENT_POOL_CLOUD_SETTLE=0
C="$AGENT_POOL_LOCAL_DIR/local"; LEDGER="$AGENT_POOL_LOCAL_DIR/cloud.ledger"; CD="$FAKE_SBX_DIR.cloud"
rm -rf "$CD"; mkdir -p "$CD" "$AGENT_POOL_LOCAL_DIR"; : > "$CD/starts"
rm -f "$FAKE_SBX_DIR/secrets" "$FAKE_SBX_DIR/secret-store"; unset FAKE_SBX_OPENAI   # (its local job too: no secrets of earlier sections)
echo "CLAUDE_CODE_OAUTH_TOKEN=cloudtok" > "$AGENT_POOL_LOCAL_DIR/claude.env"
CP="$T/projC"; git init -q -b main "$CP"; cd "$CP"; echo base > README.md; git add -A; git commit -qm base
cget() { sed -n "s/^$2=//p" "$C/$1/meta"; }
cerr() { "$@" 2>&1 >/dev/null </dev/null || true; }
cstart() { ap start --cloud --desc t "$@" 2>"$T/c.err"; }
# (a failed check of a job must not stop the suite)
cwait() { ap wait "$1" --timeout 60 2>&1 || true; }
crun() { local id; id=$(cstart --run "$1" "${@:2}") || { cat "$T/c.err" >&2; return 1; }; cwait "$id" >/dev/null; echo "$id"; }
cgo() { ap followup "$1" --run "$2" "${@:3}" >/dev/null 2>"$T/c.err" && cwait "$1"; }
nstarts() { wc -l < "$CD/starts" | tr -d ' '; }
# the ledger is only appended to: of the lines with one id and start (a period) the last one counts
periods() { [[ ! -e "$LEDGER" ]] || awk '{ k = $1 " " $4; if (!(k in v)) o[++n] = k; v[k] = $0 } END { for (i = 1; i <= n; i++) print v[o[i]] }' "$LEDGER"; }
nopen() { periods | grep -c -- ' -$' || true; }
nlines() { periods | wc -l | tr -d ' '; }
nclouds() { find "$CD" -mindepth 1 -maxdepth 1 -type d -name 'ap-*' | wc -l | tr -d ' '; }
nrecs() { find "$C" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' '; }
cstate() { cat "$CD/ap-$1/state"; }
chome() { echo "$CD/ap-$1/home/agent"; }
booked() { periods | grep "^$1 " | tail -1 | awk '{print $5}'; }
left_s() { echo $(( $(cat "$CD/ap-$1/expires") - $(date +%s) )); }
ran() { for _ in $(seq 80); do [[ "$(cat "$(chome "$1")/job/runs/$2/state" 2>/dev/null)" == "$3" ]] && return 0; sleep 0.25; done; return 1; }
back() { periods | awk -v id="$1" -v s="$2" '$1 == id && $6 == "-" { $4 -= s } { print }' > "$LEDGER.t" && mv "$LEDGER.t" "$LEDGER"; }
setleft() { echo "$2" > "$CD/ap-$1/left"; echo $(( $(date +%s) + $2 )) > "$CD/ap-$1/expires"; }   # of a stopped sandbox
fresh() { rm -f "$LEDGER"; rm -rf "${C:?}" "${CD:?}"/ap-*; : > "$CD/starts"; }

# --- off until a budget is set ---
: > "$FAKE_SBX_DIR/calls.log"
out=$(cerr ap start --cloud --desc d --run true)
check "no budget: refused, and says how to turn it on" bash -c '[[ "$1" == *"cost money"* && "$1" == *"ap local set CLOUD_BUDGET 5"* ]]' _ "$out"
nope "  nothing was asked of the cloud" grep -q -- "--cloud" "$FAKE_SBX_DIR/calls.log"
check "  and ap cloud says it is off" grep -q "cloud sandboxes: off" <<<"$(ap cloud)"
for o in "CLOUD_BUDGET five" "CLOUD_BUDGET -1" "CLOUD_LIMIT 21601" "CLOUD_TYPE huge" "CLOUD_MAX_JOBS 0" "CLOUD_PRICES small=x" "CLOUD_PRICES tiny=1"; do
  read -r k v <<<"$o"; nope "ap local set refuses $o" ap local set "$k" "$v" 2>/dev/null
done
check "ap local set takes prices" is "$(ap local set CLOUD_PRICES "small=0.14 xl=1.20")" "CLOUD_PRICES=small=0.14 xl=1.20"
ap local set CLOUD_PRICES '' >/dev/null; ap local set CLOUD_BUDGET 5 >/dev/null
for o in "--harness vibe" "--harness agy" "--cpus 2" "--mem 4" "--profile small" "--type huge" "--timeout 21601" "--local x"; do
  read -r -a oa <<<"$o"; [[ "$o" != "--local x" ]] || oa=(--local)
  nope "refused with --cloud: $o" bash -c 'ap start --cloud --desc d --run true "$@" >/dev/null 2>&1' _ "${oa[@]}"
done
check "  vibe: says why" grep -q "not available in the cloud yet" <<<"$(cerr ap start --cloud --harness vibe --desc d --run true)"
nope "--type without --cloud is refused" ap start --local --type small --desc d --run true 2>/dev/null
check "  (nothing was created or booked)" is "$(nclouds) $(nlines) $(nrecs)" "0 0 0"

# --- over budget ---
ap local set CLOUD_BUDGET 0.10 >/dev/null
out=$(cerr ap start --cloud --desc d --run true)
check "over budget: refused, with the numbers" bash -c '[[ "$1" == *"over the cloud budget"* && "$1" == *"\$0.18 for this run (small, 75 min)"* && "$1" == *"CLOUD_BUDGET \$0.10"* ]]' _ "$out"
check "  nothing was created or booked" is "$(nclouds) $(nlines) $(nrecs)" "0 0 0"
ap local set CLOUD_BUDGET 0 >/dev/null
check "budget 0: the included sandbox costs nothing and runs" matches "$(crun true --type included)" '^l-'
nope "  a paid type doesn't" bash -c 'ap start --cloud --type micro --desc d --run true >/dev/null 2>&1'
idi=$(basename "$(ls -d "$CD"/ap-*)"); idi=${idi#ap-}; n0=$(nlines)
out=$(cerr ap start --cloud --type included --desc d --run true)
check "one included sandbox per account: a second job is refused, and told which one has it" bash -c '[[ "$1" == *"job $2 still has it"* && "$1" == *"ap delete $2"* ]]' _ "$out" "$idi"
check "  nothing was created or booked" is "$(nclouds) $(nlines) $(nrecs)" "1 $n0 1"
out=$(FAKE_CLOUD_HIDE_TYPE=1 cerr ap start --cloud --type included --desc d --run true)
check "  refused by sbx itself: no booking and no record stay" bash -c '[[ "$1" == *included_slot_occupied* && "$1" != *WARNING* && "$2" == "1 0 1" ]]' _ "$out" "$(nclouds) $(nopen) $(nrecs)"
mv "$C/$idi" "$T/idi.away"; out=$(cerr ap start --cloud --type included --desc d --run true); mv "$T/idi.away" "$C/$idi"
check "  taken by something else: says so" grep -q "not a job of this computer" <<<"$out"
check "  a followup in it works" matches "$(cgo "$idi" "echo again")" ': done \|'
ap delete "$idi" --remote-branch >/dev/null
check "  after its delete the place is free" matches "$(crun true --type included)" '^l-'
fresh; ap local set CLOUD_BUDGET 5 >/dev/null

# --- a job ---
: > "$FAKE_SBX_DIR/calls.log"
idc=$(echo "cloud work" | cstart --model opus)
check "start: the line says cloud, and what it costs" bash -c 'grep -q "cloud sandbox (small) | opus | limit 1h | running" "$1" && grep -q "costs money" "$1" && grep -q "budget \$5.00" "$1"' _ "$T/c.err"
check "create: type, hard end, no size, no folder" is "$(cat "$CD/ap-$idc/create-args")" "--name ap-$idc --type small --ttl 4500s --on-timeout stop claude"
check "booked before: its price and its worst case" bash -c '[[ "$1" =~ ^$2\ small\ 140000\ [0-9]+\ 4500\ -$ ]]' _ "$(head -n 1 "$LEDGER")" "$idc"
check "record: WHERE=cloud, the usual l- id" is "$(cget "$idc" WHERE) $(cget "$idc" TYPE) ${idc:0:2}" "cloud small l-"
out=$(cwait "$idc")
check "wait: done, with the result" bash -c '[[ "$1" == *": done | cloud"* && "$1" == *"did the thing"* ]]' _ "$out"
check "the branch is in the repository" git cat-file -e "sandbox/agent/$idc:work.txt"
check "sandbox stopped, booking ended" is "$(cstate "$idc") $(nopen) $(nlines)" "stopped 0 1"
check "the token reached the agent, and no file in the sandbox" bash -c "grep -q 'oauth=cloudtok' '$(chome "$idc")/claude-args.log' && ! grep -rl cloudtok '$(chome "$idc")' | grep -v claude-args.log"
check "  with --env-file on the launch only" bash -c 'grep -q -- "--env-file" "$1" && ! grep -- "--env-file" "$1" | grep -qv " launch 1$"' _ "$FAKE_SBX_DIR/calls.log"
check "the instructions say cloud sandbox" grep -q "isolated cloud sandbox VM" "$(chome "$idc")/system-prompt.txt"
nope "never a sandbox without a deadline" grep -q -- "--ttl none" "$FAKE_SBX_DIR/calls.log"
nope "no --no-progress on a cloud exec, no run -d" grep -qE -- "--cloud.* (exec --no-progress|run -d)" "$FAKE_SBX_DIR/calls.log"
: > "$FAKE_SBX_DIR/calls.log"
ap result "$idc" >/dev/null; ap logs "$idc" >/dev/null; ap list >/dev/null 2>&1; ap status "$idc" >/dev/null; ap cloud >/dev/null; ap local >/dev/null; ap fetch "$idc" >/dev/null; ap stop "$idc" >/dev/null
check "looking at a collected job starts nothing" is "$(nstarts) $(cstate "$idc")" "0 stopped"
nope "  no exec at all" grep -q -- "--cloud --no-input exec" "$FAKE_SBX_DIR/calls.log"
check "ap list: a section of its own" grep -q "^CLOUD JOBS" <<<"$(ap list 2>/dev/null)"
check "ap cloud: account and month" bash -c '[[ "$1" == *"cloud access works"* && "$1" == *"Claude login: stored"* && "$1" == *"this month (UTC): spent \$0.0"* && "$1" == *"of \$5.00"* && "$1" == *"web console has the real balance"* ]]' _ "$(ap cloud)"

# --- followups book a new period; the deadline never passes the booking ---
: > "$FAKE_SBX_DIR/calls.log"
cgo "$idc" 'sleep 1' --timeout 60 >/dev/null
b=$(booked "$idc")
check "followup with less time: what is left of the deadline is booked, as it can't be shortened" bash -c '(( $1 > 4400 && $1 <= 4680 ))' _ "$b"
nope "  and not extended" grep -q " ttl +" "$FAKE_SBX_DIR/calls.log"
check "  one start, stopped and ended again" is "$(nstarts) $(cstate "$idc") $(nopen) $(nlines)" "1 stopped 0 2"
ap followup "$idc" --run 'sleep 4' --timeout 7200 >/dev/null 2>"$T/c.err"
check "followup with more time: booked, then extended to just that" bash -c '(( $1 >= 8100 && $1 <= 8160 )) && (( $2 <= 8100 && $2 > 7850 )) && grep -q " ttl +" "$3"' _ "$(booked "$idc")" "$(left_s "$idc")" "$FAKE_SBX_DIR/calls.log"
cwait "$idc" >/dev/null
s0=$(nstarts); n0=$(nlines)
ap local set CLOUD_BUDGET 0.05 >/dev/null
check "followup over budget: refused" grep -q "over the cloud budget" <<<"$(cerr ap followup "$idc" --run true)"
check "  nothing started or booked" is "$(nstarts) $(nlines) $(cget "$idc" STATE)" "$s0 $n0 done"
ap local set CLOUD_BUDGET 5 >/dev/null
for t in garbage none nanos; do
  check "followup, deadline unreadable ($t): refused" grep -q "could not read the deadline" <<<"$(FAKE_CLOUD_TTL=$t cerr ap followup "$idc" --run true)"
done
check "  nothing started or booked" is "$(nstarts) $(nlines)" "$s0 $n0"
check "a resumed sandbox gets more time than left: over budget, it is stopped again" grep -q "over the cloud budget" <<<"$(FAKE_CLOUD_RESUME_TTL=200000 cerr ap followup "$idc" --run true)"
check "  (stopped, booking ended, job as before)" is "$(cstate "$idc") $(nopen) $(cget "$idc" STATE)" "stopped 0 done"
setleft "$idc" 30000
ap followup "$idc" --run 'sleep 3' --timeout 60 >/dev/null 2>"$T/c.err" || cat "$T/c.err"
check "  within budget, all of it is booked" bash -c '(( $1 > 29900 && $1 <= 30180 ))' _ "$(booked "$idc")"
cwait "$idc" >/dev/null; setleft "$idc" 30000
FAKE_CLOUD_RESUME_SLOW=3 ap followup "$idc" --run true >/dev/null 2>"$T/c.err" || cat "$T/c.err"
check "  a slow restart: its seconds are booked too" bash -c '(( $1 >= 30002 ))' _ "$(booked "$idc")"
cwait "$idc" >/dev/null; setleft "$idc" 100
check "the deadline can't be extended: refused, stopped" grep -q "could not extend" <<<"$(FAKE_CLOUD_EXTEND=fail cerr ap followup "$idc" --run true)"
check "  (stopped, booking ended)" is "$(cstate "$idc") $(nopen)" "stopped 0"
check "a followup that fails after the start stops the sandbox" grep -q "could not send the message" <<<"$(FAKE_SBX_EXEC_FAIL='tar -xf' cerr ap followup "$idc" --run true)"
check "  (stopped, booking ended)" is "$(cstate "$idc") $(nopen)" "stopped 0"
cgo "$idc" true >/dev/null
check "a followup of claude continues" is "$(cget "$idc" STATE)" "done"
ap delete "$idc" --remote-branch >/dev/null
check "delete: sandbox and record go, the ledger stays" bash -c '[[ $1 == "0 0 0" ]] && (( $2 >= 5 ))' _ "$(nclouds) $(nrecs) $(nopen)" "$(nlines)"

# --- a stop that sbx does not confirm ---
for how in ignore stopping; do
  fresh
  export FAKE_CLOUD_STOP=$how
  idu=$(cstart --run true); out=$(cwait "$idu")
  check "stop not confirmed ($how): collected, with a warning" bash -c '[[ "$1" == *": done | cloud"* && "$1" == *"has not confirmed"* ]]' _ "$out"
  check "  it stays booked in full" bash -c '(( $1 == 1 && $2 >= 4500 && $2 < 4900 ))' _ "$(nopen)" "$(booked "$idu")"
  check "  ap cloud counts it" grep -q "reserved \$0.18" <<<"$(ap cloud 2>/dev/null)"
  check "  a followup is refused" grep -q "has not confirmed" <<<"$(cerr ap followup "$idu" --run true)"
  unset FAKE_CLOUD_STOP
  ap list >/dev/null 2>&1
  check "  once sbx confirms it, the booking ends" is "$(cstate "$idu") $(nopen)" "stopped 0"
done

# --- answers that can't be read ---
export FAKE_CLOUD_STOP=ignore; fresh; idu=$(crun true 2>/dev/null); unset FAKE_CLOUD_STOP
for l in garbage fail; do
  FAKE_CLOUD_LS=$l ap list >/dev/null 2>&1
  check "unreadable list ($l): not taken for stopped or gone" is "$(nopen)" 1
done
FAKE_CLOUD_NOSUB=1 ap list >/dev/null 2>&1
check "an empty list from an account without access: not taken for gone" is "$(nopen)" 1
fresh
check "no subscription: refused before anything" grep -q "Docker Sandboxes subscription" <<<"$(FAKE_CLOUD_NOSUB=1 cerr ap start --cloud --desc d --run true)"
check "  (nothing booked)" is "$(nlines) $(nrecs)" "0 0"
check "  ap cloud says so" grep -q "NOT usable.*subscription" <<<"$(FAKE_CLOUD_NOSUB=1 ap cloud 2>&1 | tr '\n' ' ')"
for t in garbage none; do
  fresh
  check "a new sandbox whose deadline can't be read ($t): not used" grep -q "deadline ap can't read" <<<"$(FAKE_CLOUD_TTL=$t cerr ap start --cloud --desc d --run true)"
  check "  removed, booking ended, no record" is "$(nclouds) $(nopen) $(nrecs)" "0 0 0"
done
fresh
out=$(FAKE_CLOUD_LS=garbage cerr ap start --cloud --desc d --run true)
check "a new sandbox the list doesn't show readably: not used" grep -q "does not show the new sandbox as running" <<<"$out"
check "  not known to be gone: booking and record stay" is "$(nclouds) $(nopen) $(nrecs)" "0 1 1"
idu=$(ls "$C"); check "  the record says so" grep -q "not sure that no sandbox is left" <<<"$(cget "$idu" REASON)"
ap delete "$idu" >/dev/null
check "  delete drops the record; ap never saw it, so it stays booked to its deadline" is "$(nopen) $(nrecs)" "1 0"

# --- starts that fail or are killed ---
fresh
check "create fails: says why" grep -q "quota exceeded" <<<"$(FAKE_CLOUD_CREATE=fail cerr ap start --cloud --desc d --run true)"
check "  nothing was listed: booked to the deadline all the same, and on record" is "$(nopen) $(nrecs) $(nlines) $(nclouds)" "1 1 1 0"
idu=$(ls "$C"); ap delete "$idu" >/dev/null
check "  delete drops the record" is "$(nrecs) $(nopen)" "0 1"
fresh
check "bootstrap fails: the sandbox is removed" bash -c '! FAKE_SBX_EXEC_FAIL=bootstrap.sh ap start --cloud --desc d --run true >/dev/null 2>&1'
check "  (nothing left, booking ended)" is "$(nclouds) $(nopen) $(nrecs)" "0 0 0"
killed() {   # SIGNAL WHOM(ap|group) MARKER [ap options]: a start in a process group of its own, killed at the marker
  local sig=$1 whom=$2 mark=$3 p; shift 3
  setsid ap start --cloud --desc k "$@" >"$T/k.out" 2>&1 </dev/null & p=$!
  for _ in $(seq 100); do compgen -G "$mark" >/dev/null && break; sleep 0.1; done
  if [[ $whom == group ]]; then kill -"$sig" -- "-$p"; else kill -"$sig" "$p"; fi
  wait "$p" 2>/dev/null || true
}
fresh; rm -f "$CD/creating"
FAKE_CLOUD_CREATE=slow killed TERM ap "$CD/creating" --run true
check "killed while sbx creates, which finishes: removed" is "$(nclouds) $(nopen) $(nrecs)" "0 0 0"
fresh; rm -f "$CD/creating"
FAKE_CLOUD_CREATE=slow killed TERM group "$CD/creating" --run true
check "killed with sbx while creating: the sandbox may still come, so it stays booked and on record" is "$(nopen) $(nrecs)" "1 1"
check "  and ap says so" grep -q "not sure that the cloud sandbox" "$T/k.out"
out=$(ap cloud 2>/dev/null)
check "  nothing listed yet: it stays booked, and ap cloud says so" bash -c '[[ $1 == 1 && "$2" == *"not listed | booked until its deadline"* ]]' _ "$(nopen)" "$out"
check "  and counts as a job" grep -q "still booked" <<<"$(cerr ap start --cloud --desc d --run true)"
idu=$(ls "$C"); ap delete "$idu" >/dev/null
check "  delete drops the record, not the booking" is "$(nopen) $(nrecs)" "1 0"
fresh; echo 'touch ~/setting-up; sleep 20' > "$T/setup65.sh"
killed KILL group "$CD/ap-*/home/agent/setting-up" --setup-file "$T/setup65.sh" --run true
idu=$(ls "$C")
check "kill -9 during the start: on record and booked" is "$(cget "$idu" STATE) $(nopen) $(cstate "$idu")" "starting 1 running"
out=$(ap cloud)
check "  ap cloud finds it, and stops it" is "$(cget "$idu" STATE) $(nopen) $(cstate "$idu")" "failed 0 stopped"
check "  no orphan is reported for it" bash -c '[[ "$1" != *"NO RECORD"* ]]' _ "$out"
ap delete "$idu" >/dev/null

# --- the deadline stopped it before anyone looked ---
fresh
idt=$(cstart --run 'echo t > t.txt; git add t.txt; git commit -qm t'); ran "$idt" 1 done || true
date +%s > "$CD/ap-$idt/expires"; back "$idt" 4900
: > "$FAKE_SBX_DIR/calls.log"
out=$(ap list 2>/dev/null)
check "stopped by its deadline: list says it is not collected" grep -q "sandbox stopped, not collected: ap result $idt" <<<"$out"
check "  the passed booking ended, in full" bash -c '[[ $1 == 0 ]] && (( $2 >= 4500 && $2 < 4900 ))' _ "$(nopen)" "$(booked "$idt")"
ap logs "$idt" >/dev/null 2>&1; ap status "$idt" >/dev/null; ap cloud >/dev/null
check "  list, logs, status, cloud start nothing" is "$(nstarts) $(cstate "$idt")" "0 stopped"
nope "  (no exec)" grep -q -- "--cloud --no-input exec" "$FAKE_SBX_DIR/calls.log"
ap local set CLOUD_BUDGET 0.19 >/dev/null
rc=0; ap wait "$idt" --timeout 30 >/dev/null 2>"$T/c.err" || rc=$?
check "  collecting needs a start of its own: over budget, refused" bash -c '[[ $1 == 2 && $2 == 0 ]] && grep -q "over the cloud budget" "$3"' _ "$rc" "$(nstarts)" "$T/c.err"
ap local set CLOUD_BUDGET 5 >/dev/null
out=$(cwait "$idt")
check "  with budget: one start, collected, stopped again" bash -c '[[ "$1" == *": done | cloud"* && $2 == "1 stopped 0 2" ]]' _ "$out" "$(nstarts) $(cstate "$idt") $(nopen) $(nlines)"
check "  its commit is here" git cat-file -e "sandbox/agent/$idt:t.txt"

# --- an sbx that gives the deadline only as a time of day ---
fresh; out=$(FAKE_CLOUD_CLOCK=-3456000 cerr ap start --cloud --desc d --run true)
check "a clock 40 days off is noticed, whatever the seconds say" grep -q "far apart" <<<"$out"
fresh; idt=$(FAKE_CLOUD_TTL=time crun true) || idt=none
check "a deadline as a time of day is understood too" is "$(cget "$idt" STATE)" "done"

# --- Docker's hosted models: --provider docker ---
fresh; ML="$AGENT_POOL_LOCAL_DIR/cloud-models.ledger"
mrun() { echo "$1" | cerr0 ap start --cloud --provider docker --desc hosted "${@:2}"; }
cerr0() { "$@" 2>"$T/c.err" || true; }
check "hosted models are off without a budget" grep -q "hosted models are off" <<<"$(echo x | ap start --cloud --provider docker --desc d 2>&1 || true)"
check "  and nothing is made" is "$(nclouds) $(nlines)" "0 0"
ap local set CLOUD_MODEL_BUDGET 5 >/dev/null
for a in "--local --provider docker" "--cloud --provider deepseek" "--cloud --provider docker --harness codex" "--cloud --provider docker --model gpt-9" "--cloud --provider docker --run true" "--cloud --provider docker --type included"; do
  # shellcheck disable=SC2086
  nope "refused: $a" bash -c 'echo x | ap start "$@" --desc d >/dev/null 2>&1' _ $a
done
mv "$AGENT_POOL_LOCAL_DIR/claude.env" "$T/claude.env.away"
idh=$(mrun "hosted work"); out=$(cwait "$idh"); mv "$T/claude.env.away" "$AGENT_POOL_LOCAL_DIR/claude.env"
check "hosted: done without a Claude login, on the default model" bash -c '[[ "$1" == *": done | cloud"* && "$1" == *"docker:glm-5.3-flash"* ]]' _ "$out"
check "  the kit is used" is "$(cat "$CD/ap-$idh/create-args")" "--name ap-$idh --type small --ttl 4500s --on-timeout stop --kit docker/inference claude"
check "  Docker's id goes to Claude Code, and no Claude token" bash -c 'grep -q "model=zai-org/glm-5.3-flash " "$1" && grep -q "oauth=none" "$1"' _ "$(chome "$idh")/claude-args.log"
check "  cap booked first, then the real use, by ap's prices" is "$(cut -d' ' -f2,4,5 "$ML" | paste -sd, -)" "1 1000000 r,1 183695 s"
check "  the result shows that cost, not Claude Code's" grep -q '| \$0.18 |' <<<"$out"
FAKE_CLAUDE_MU='"zai-org/glm-5.3-flash":{"inputTokens":1121300,"outputTokens":85000,"cacheReadInputTokens":4100000}' \
  ap followup "$idh" --message-file - <<<"more" >/dev/null 2>&1 || true; cwait "$idh" >/dev/null
check "  a followup counts only what it added to the conversation" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "2 150000 s"
FAKE_CLAUDE_MU='"some/other":{"inputTokens":1000000}' ap followup "$idh" --fresh --message-file - <<<"more" >/dev/null 2>&1 || true; cwait "$idh" >/dev/null
check "  a model without a price counts as the dearest" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "3 2000000 s"
check "ap cloud shows it" grep -q "this month spent \$2.34 + reserved \$0.00 of \$5.00, at most \$1 a run" <<<"$(ap cloud 2>&1)"
ap local set CLOUD_MODEL_BUDGET 2.36 >/dev/null; s0=$(nstarts)
check "budget used up: no new job, no followup" bash -c '[[ "$1" == *"over the budget"* && "$2" == *"over the budget"* ]]' _ "$(echo x | ap start --cloud --provider docker --desc d 2>&1 || true)" "$(echo x | ap followup "$idh" --message-file - 2>&1 || true)"
check "  nothing started" is "$(nclouds) $(nstarts)" "1 $s0"
ap local set CLOUD_MODEL_BUDGET 5 >/dev/null; ap delete "$idh" --remote-branch >/dev/null; rm -f "$ML"
ap local set CLOUD_MODELS "glm-5.3-flash=zai-org/glm-5.3-flash=900/900/900" >/dev/null
idh=$(mrun "SLEEP=60 dear"); t0=$SECONDS; out=$(cwait "$idh")
check "at its cap the run ends" bash -c '[[ "$1" == *": stopped"* && "$1" == *"reached the cap"* ]] && (( $2 < 40 ))' _ "$out" "$((SECONDS - t0))"
# live: msg_1 10+1000 in, 20 out, msg_2 3+200 in, 5000 cached, 30 out: 6263 tokens at $900 a million
check "  what it used above the cap counts too, the sandbox is stopped" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5) $(cstate "$idh") $(nopen)" "1 5636700 s stopped 0"
rm -f "$ML"; ap local set CLOUD_MODELS "glm-5.3-flash=zai-org/glm-5.3-flash=1/1/1" >/dev/null
FAKE_CLAUDE_MU='"zai-org/glm-5.3-flash":{"inputTokens":106263}' ap followup "$idh" --message-file - <<<"more" >/dev/null 2>&1 || true; cwait "$idh" >/dev/null
# (106263 less the stopped run's 1213 in, 5000 cached, 50 out: its messages name no model here, so at the dearest prices 2, 1, 10)
check "  a followup doesn't count the stopped run again, and uses today's prices" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "2 98337 s"
ap followup "$idh" --message-file - <<<"REFUSED402" >/dev/null 2>&1 || true; cwait "$idh" >/dev/null
check "  a run refused at its first request costs nothing" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "3 0 s"
FAKE_CLAUDE_MU='"zai-org/glm-5.3-flash":{"inputTokens":116263}' ap followup "$idh" --message-file - <<<"more" >/dev/null 2>&1 || true; cwait "$idh" >/dev/null
check "  and the next one counts only its own" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "4 10000 s"
echo SLEEP=30 | ap followup "$idh" --message-file - >/dev/null 2>&1 || true; ran "$idh" 5 running || true; rm -rf "$(chome "$idh")/job/runs/5/state"; cwait "$idh" >/dev/null
check "  a run whose state the agent removed keeps its cap" is "$(tail -1 "$ML" | cut -d' ' -f2,4,5)" "5 1000000 r"
nope "a cap too small for a run is refused" ap local set CLOUD_MODEL_RUN 0.02
nope "a price ap can't read is refused" ap local set CLOUD_MODELS "x=y=1/2"
echo garbage >> "$ML"; check "a damaged ledger: no hosted model" grep -q "damaged" <<<"$(echo x | ap start --cloud --provider docker --desc d 2>&1 || true)"
rm -f "$ML"; ap local set CLOUD_MODELS '' >/dev/null; ap local set CLOUD_MODEL_BUDGET '' >/dev/null; ap delete "$idh" --remote-branch >/dev/null

# --- suspended in the middle of a run: the limit counts wall time ---
for over in yes no; do
  fresh
  idt=$(cstart --timeout 500 --run 'sleep 300'); ran "$idt" 1 running || true
  echo stopped > "$CD/ap-$idt/state"; echo 900 > "$CD/ap-$idt/left"
  [[ $over == no ]] || echo $(( $(date +%s) - 1000 )) > "$(chome "$idt")/job/runs/1/started"
  p=$(cat "$(chome "$idt")/job/runs/1/pid"); cwait "$idt" >/dev/null
  if [[ $over == yes ]]; then check "suspended past its limit: timed out" is "$(cget "$idt" STATE)" timed_out
  else check "suspended within its limit: stopped, says interrupted" bash -c '[[ $1 == stopped && $2 == *interrupted*deadline* ]]' _ "$(cget "$idt" STATE)" "$(cget "$idt" REASON)"; fi
  nope "  the process is gone" kill -0 "$p" 2>/dev/null
  check "  sandbox stopped, booking ended" is "$(cstate "$idt") $(nopen)" "stopped 0"
done

# --- its booked time is up while it still runs ---
fresh
idt=$(cstart --run 'sleep 300'); ran "$idt" 1 running || true; back "$idt" 4450
: > "$FAKE_SBX_DIR/calls.log"
cwait "$idt" >/dev/null
check "no exec this close to the deadline: stopped first" bash -c 'v=$(grep -oE -- "--no-input (stop|exec)" "$1"); [[ "$v" == "--no-input stop"* ]]' _ "$FAKE_SBX_DIR/calls.log"
check "  then collected in a booked start" is "$(cget "$idt" STATE) $(cstate "$idt") $(nopen) $(nlines)" "stopped stopped 0 2"

# --- stop, delete, a sandbox removed outside ap ---
fresh
idt=$(cstart --run 'sleep 300'); ran "$idt" 1 running || true
check "one cloud job at a time" grep -q "1 cloud job(s) already running" <<<"$(cerr ap start --cloud --desc d --run true)"
ap local setup >/dev/null; ap local set MEM_GB 1 >/dev/null
idl=$(ap start --local --desc loc --run 'sleep 30' 2>"$T/c.err") || cat "$T/c.err"
check "  a local job is counted on its own" matches "$idl" '^l-'
ap stop "$idt" >/dev/null
check "stop: collected, stopped, booking ended" is "$(cget "$idt" STATE) $(cstate "$idt") $(nopen)" "stopped stopped 0"
ids=$(cstart --run 'sleep 300') || cat "$T/c.err"
check "  and a running local job doesn't count for the cloud" matches "$ids" '^l-'
ran "$ids" 1 running || true
FAKE_SBX_EXEC_FAIL='run.sh stop' ap stop "$ids" >/dev/null 2>&1 || true
check "stop that can't reach the run: the sandbox is stopped all the same" is "$(cstate "$ids") $(nopen)" "stopped 0"
ap delete "$ids" >/dev/null 2>&1 || ap delete "$ids" --force >/dev/null
ap delete "$idl" >/dev/null
ap delete "$idt" >/dev/null
idt=$(cstart --run 'sleep 300'); ran "$idt" 1 running || true
check "delete of a running job" grep -q "deleted $idt" <<<"$(ap delete "$idt" 2>&1)"
check "  (gone, booking ended)" is "$(nclouds) $(nopen)" "0 0"
idt=$(crun true)
check "rm not confirmed: not deleted" grep -q "not deleted" <<<"$(FAKE_CLOUD_RM=ignore cerr ap delete "$idt")"
check "  (record stays)" test -f "$C/$idt/meta"
ap delete "$idt" >/dev/null
export FAKE_CLOUD_STOP=ignore FAKE_CLOUD_RM=fail
idt=$(crun true 2>/dev/null)
out=$(ap delete "$idt" --force 2>&1) || true
unset FAKE_CLOUD_STOP FAKE_CLOUD_RM
check "delete --force without rm: says how to remove it, stays booked" bash -c '[[ "$1" == *"sbx --cloud rm --force ap-$2"* && $3 == "0 1" ]]' _ "$out" "$idt" "$(nrecs) $(nopen)"
out=$(ap cloud)
check "  ap cloud shows it as a sandbox without a record" grep -q "ap-$idt | running | NO RECORD here.*sbx --cloud rm --force ap-$idt" <<<"$out"
check "  and removes nothing" test -d "$CD/ap-$idt"
rm -rf "$CD/ap-$idt"; ap cloud >/dev/null
check "  removed outside ap: nothing proves it, so it stays booked to its deadline" is "$(nopen)" 1
fresh
mkdir -p "$CD/other"; echo running > "$CD/other/state"; echo small > "$CD/other/type"; echo $(( $(date +%s) + 999 )) > "$CD/other/expires"
out=$(ap cloud)
check "a sandbox that is not ap's: named, not counted" grep -q "other | running | not ap's" <<<"$out"
nope "  the template inside its entry is not a sandbox" grep -q "claude | " <<<"$out"
rm -rf "$CD/other"
idt=$(cstart --run 'sleep 300'); ran "$idt" 1 running || true; p=$(cat "$(chome "$idt")/job/runs/1/pid"); rm -rf "$CD/ap-$idt"; pkill -KILL -s "$p" || true
ap list >/dev/null 2>&1
check "removed outside ap: the job says so, the booking stays" bash -c '[[ $1 == 1 ]] && grep -q "is gone or not visible" <<<"$2"' _ "$(nopen)" "$(cerr ap result "$idt")"
ap delete "$idt" --force >/dev/null; fresh

# --- GitHub secret and Codex login are the cloud's own ---
echo g | sbx --cloud secret set github
check "a GitHub secret in the cloud is refused" grep -q "push to GitHub as you" <<<"$(cerr ap start --cloud --desc d --run true)"
sbx --cloud secret rm github; echo g | sbx --cloud secret set github sandbox:other
check "  one of another sandbox only is not" matches "$(crun true)" '^l-'
sbx --cloud secret rm github; fresh
check "codex: no cloud login: says the command" grep -q "sbx --cloud secret set openai --oauth" <<<"$(echo x | ap start --cloud --harness codex --desc d 2>&1)"
sbx --cloud secret set openai
idx=$(echo "build it" | cstart --harness codex); out=$(cwait "$idx")
check "codex in the cloud: done, on its own image" bash -c '[[ "$1" == *"codex did the thing"* && "$2" == *" codex" ]]' _ "$out" "$(cat "$CD/ap-$idx/create-args")"
nope "  no Claude token for it" grep -q "env-file.*ap-$idx " "$FAKE_SBX_DIR/calls.log"
ap delete "$idx" >/dev/null 2>&1 || ap delete "$idx" --force >/dev/null

# --- prices, the ledger, months ---
fresh; ap local set CLOUD_PRICES "small=1.00" >/dev/null
idt=$(crun true)
check "CLOUD_PRICES overrides" grep -q "^$idt small 1000000 " "$LEDGER"
ap delete "$idt" >/dev/null; ap local set CLOUD_PRICES '' >/dev/null
echo "garbage" >> "$LEDGER"
check "a damaged ledger: nothing is started" grep -q "damaged" <<<"$(cerr ap start --cloud --desc d --run true)"
check "  (no sandbox)" is "$(nclouds)" 0
now=$(date +%s); m0=$(date -u -d "$(date -u +%Y-%m-01)" +%s); o=l-20200101-000000
printf '%s\n' "$o-0001 small 140000 $((m0 - 100000)) 3600 $((m0 - 96400))" "$o-0002 small 140000 $((m0 - 100000)) 3600 -" \
  "$o-0003 small 140000 $((m0 - 1800)) 3600 $((m0 + 1800))" "$o-0004 small 140000 $((now - 100)) 50 -" "$o-0005 small 140000 $now 3600 -" > "$LEDGER"
check "month: last month's periods don't count, one reaching into this month does; a passed one is spent" grep -q "spent \$0.15 + reserved \$0.14 = \$0.29 of \$5.00" <<<"$(FAKE_CLOUD_LS=fail ap cloud)"
rm -f "$LEDGER"
cat > "$T/c65.sh" <<'EOS'
set -euo pipefail
die() { echo "$*" >&2; exit 2; }
source "$1/client/local/ap-local.sh"
case $2 in
  book) c_book "l-20260101-000000-$3" small 3600 2>/dev/null ;;
  time) c_time "$3" ;;
  may) c_may_exec exec -i "ap-$3" bash ;;
  proc) l_proc "$3" ;;
  listed) j=$(c_json <<<"$3") && c_listed "$j" ;;
esac
EOS
ap local set CLOUD_BUDGET 0.70 >/dev/null
pids=(); for i in $(seq 12); do bash "$T/c65.sh" "$ROOT" book "$(printf '%04x' "$i")" & pids+=("$!"); done; for p in "${pids[@]}"; do wait "$p" || true; done
check "12 bookings at once, room for 5: exactly 5" is "$(nlines)" 5
ap local set CLOUD_BUDGET 5 >/dev/null; fresh
ap start --cloud --desc a --run 'sleep 5' >/dev/null 2>&1 & p1=$!; ap start --cloud --desc b --run 'sleep 5' >/dev/null 2>&1 & p2=$!
r=0; wait "$p1" || r=$((r + 1)); wait "$p2" || r=$((r + 1))
check "two starts at once: one job" is "$r $(nclouds) $(nlines)" "1 1 1"
idt=$(ls "$C"); ap delete "$idt" >/dev/null
for t in 1970-01-01T00:00:00Z 2024-02-29T23:59:59Z 2026-12-31T23:59:59.999Z 2027-03-01T00:00:00+02:00 2100-03-01T12:30:00-05:30; do
  check "time: $t" is "$(bash "$T/c65.sh" "$ROOT" time "$t")" "$(date -u -d "$t" +%s)"
done
nope "no booking, no exec" bash "$T/c65.sh" "$ROOT" may l-20260101-000000-ffff
# --- a restart: the most it could get is booked before it starts ---
fresh; idt=$(crun true); setleft "$idt" 100; s0=$(nstarts)
ap local set CLOUD_BUDGET 0.05 >/dev/null
check "a restart needs room for sbx's default deadline, or nothing is started" bash -c '[[ "$1" == *"over the cloud budget"* && $2 == "$3" ]]' _ "$(cerr ap followup "$idt" --run true --timeout 60)" "$(nstarts)" "$s0"
ap local set CLOUD_BUDGET 5 >/dev/null
FAKE_CLOUD_RESUME_TTL=3600 FAKE_CLOUD_RESUME_HANG=30 setsid ap followup "$idt" --run true --timeout 60 >/dev/null 2>&1 </dev/null & p=$!
for _ in $(seq 100); do [[ "$(nstarts)" == "$s0" ]] || break; sleep 0.1; done
kill -KILL -- "-$p"; wait "$p" 2>/dev/null || true
read -r bs bn <<<"$(periods | grep "^$idt " | tail -1 | awk '{print $4, $5}')"
check "  killed during the restart: the booking reaches past the deadline it got" bash -c '(( $1 + $2 >= $3 ))' _ "$bs" "$bn" "$(cat "$CD/ap-$idt/expires")"

# --- ap killed while its restart is still on its way: "stopped" is no proof yet ---
fresh; idt=$(crun true)
FAKE_CLOUD_RESUME_SLOW=30 setsid ap followup "$idt" --run true --timeout 60 >/dev/null 2>&1 </dev/null & p=$!
for _ in $(seq 100); do [[ "$(nopen)" == 0 ]] || break; sleep 0.1; done
kill -KILL -- "-$p"; wait "$p" 2>/dev/null || true
AGENT_POOL_CLOUD_SETTLE=120 ap list >/dev/null 2>&1 || true; AGENT_POOL_CLOUD_SETTLE=120 ap cloud >/dev/null 2>&1 || true
check "killed before the restart shows: still booked for now" is "$(nopen) $(cstate "$idt")" "1 stopped"
touch "$T/ls-once"; FAKE_CLOUD_LS_ONCE="$T/ls-once" AGENT_POOL_CLOUD_SETTLE=120 ap list >/dev/null 2>&1 || true
check "  also when a look fails first" is "$(nopen) $([[ -e "$T/ls-once" ]] || echo looked)" "1 looked"
sleep 2; AGENT_POOL_CLOUD_SETTLE=1 ap list >/dev/null 2>&1 || true
check "  no longer once that time has passed" is "$(nopen)" 0
# (a start that ap gave up on only now, though it was booked long ago)
FAKE_CLOUD_RESUME_SLOW=30 setsid ap followup "$idt" --run true --timeout 60 >/dev/null 2>&1 </dev/null & p=$!
for _ in $(seq 100); do [[ "$(nopen)" == 0 ]] || break; sleep 0.1; done
kill -KILL -- "-$p"; wait "$p" 2>/dev/null || true
echo "STARTREQ=$(( $(date +%s) + 100 ))" > "$T/sr"; grep -v '^STARTREQ=' "$C/$idt/meta" >> "$T/sr"; cp "$T/sr" "$C/$idt/meta"; sleep 2
AGENT_POOL_CLOUD_SETTLE=1 ap list >/dev/null 2>&1 || true
check "  the time counts from the last start request, not from the booking" is "$(nopen)" 1
sed -i '/^STARTREQ=/d' "$C/$idt/meta"
rm -rf "${C:?}/$idt/.lock"*; ap list >/dev/null 2>&1 || true
check "  and no longer once that time has passed" is "$(nopen)" 0

# --- a listing that is not wholly understood, or another account's, ends no booking ---
export FAKE_CLOUD_STOP=ignore; fresh; idt=$(crun true 2>/dev/null)
for l in comma unnamed empty other; do
  FAKE_CLOUD_LS=$l ap list >/dev/null 2>&1
  check "listing ($l): the booking of a running sandbox stays" is "$(nopen) $(cstate "$idt")" "1 running"
done
check "  one cloud job counts by the booking, whatever its record says" bash -c '[[ "$1" == *"still booked"* && $2 == 1 ]]' _ "$(cerr ap start --cloud --desc d --run true)" "$(nclouds)"
rm -rf "${C:?}/$idt"
check "  and also without a record" grep -q "still booked" <<<"$(cerr ap start --cloud --desc d --run true)"
unset FAKE_CLOUD_STOP

# --- a launch whose reply gets lost, or that never happens ---
fresh
idt=$(FAKE_SBX_EXEC_LOST='run.sh launch' cstart --run 'echo k > k.txt; git add k.txt; git commit -qm k') || idt=none
check "a lost launch reply: the job is kept" matches "$idt" '^l-'
cwait "$idt" >/dev/null
check "  and its commit arrives" git cat-file -e "sandbox/agent/$idt:k.txt"
fresh
check "a launch that never happened: says so" grep -q "could not start the agent" <<<"$(FAKE_SBX_EXEC_FAIL='run.sh launch' cerr ap start --cloud --desc d --run true)"
check "  nothing is left" is "$(nclouds) $(nopen) $(nrecs)" "0 0 0"

# --- logs holds the job while it asks the sandbox ---
fresh; idt=$(cstart --run 'echo here; sleep 300'); ran "$idt" 1 running || true
sleep 60 & sp=$!; bash "$T/c65.sh" "$ROOT" proc "$sp" > "$C/$idt/.lock"
: > "$FAKE_SBX_DIR/calls.log"
timeout 3 ap logs "$idt" >/dev/null 2>&1 || true
nope "logs: no exec while another command works on the job" grep -q -- "--no-input exec" "$FAKE_SBX_DIR/calls.log"
kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null || true
check "  once it is free, it reads the log" grep -q "here" <<<"$(sleep 0.5; ap logs "$idt" 2>&1)"
cp "$LEDGER" "$T/ledger.before"; ap stop "$idt" >/dev/null
check "the ledger is only appended to" cmp -s "$T/ledger.before" <(head -c "$(wc -c < "$T/ledger.before")" "$LEDGER")
check "a cloud id has a long random part" matches "$idt" '^l-[0-9]{8}-[0-9]{6}-[0-9a-f]{12}$'

# --- create's reply gets lost: not surely ours, so stopped, not removed ---
fresh
out=$(FAKE_CLOUD_CREATE=lost cerr ap start --cloud --desc d --run true)
idt=$(ls "$C")
check "a lost create reply: the sandbox is stopped, not removed" is "$(nclouds) $(cstate "$idt") $(nopen) $(nrecs)" "1 stopped 0 1"
ap delete "$idt" >/dev/null
check "  delete removes it" is "$(nclouds) $(nrecs)" "0 0"

# --- clocks and months ---
fresh; now=$(date +%s)
echo "$o-0001 small 140000 $((now - 10)) 3600 $((now - 40))" > "$LEDGER"
check "a clock set back (end before start): the full reservation counts" grep -q "spent \$0.14 + reserved \$0.00" <<<"$(FAKE_CLOUD_LS=fail ap cloud)"
echo "$o-0001 small 140000 $((m0 - 3660)) 3600 -" > "$LEDGER"
check "a period that ends just before the month counts in it too (create latency, clocks)" grep -q "spent \$0.14 + reserved \$0.00" <<<"$(FAKE_CLOUD_LS=fail ap cloud)"
fresh
idt=$(FAKE_CLOUD_CREATE=slow FAKE_CLOUD_SLOW=5 cstart --run 'sleep 300') || cat "$T/c.err"
read -r bs bn <<<"$(periods | grep "^$idt " | tail -1 | awk '{print $4, $5}')"
check "a slow create: booked up to the deadline the sandbox really has" bash -c '(( $1 + $2 >= $3 ))' _ "$bs" "$bn" "$(cat "$CD/ap-$idt/expires")"
ap delete "$idt" >/dev/null

# --- killed between collecting and stopping: the result needs no paid start ---
fresh
idt=$(cstart --run 'echo s > s.txt; git add s.txt; git commit -qm s'); ran "$idt" 1 done || true
: > "$FAKE_SBX_DIR/calls.log"
FAKE_CLOUD_STOP=hang setsid ap wait "$idt" --timeout 60 >/dev/null 2>&1 </dev/null & p=$!
for _ in $(seq 100); do grep -q -- "--no-input stop" "$FAKE_SBX_DIR/calls.log" && break; sleep 0.1; done
kill -KILL -- "-$p"; wait "$p" 2>/dev/null || true
check "killed while stopping: the result is on record" is "$(cget "$idt" STATE) $(nopen) $(cstate "$idt")" "done 1 running"
ap local set CLOUD_BUDGET 0.01 >/dev/null
check "  read without a start, and the stop is tried again" bash -c '[[ "$1" == *": done | cloud"* && $2 == "0 stopped 0" ]]' _ "$(ap result "$idt" 2>&1)" "$(nstarts) $(cstate "$idt") $(nopen)"
ap local set CLOUD_BUDGET 5 >/dev/null

# --- the collector dies right after the restart of an overdue run ---
fresh
idt=$(cstart --timeout 500 --run 'sleep 300'); ran "$idt" 1 running || true
echo stopped > "$CD/ap-$idt/state"; echo 900 > "$CD/ap-$idt/left"
echo $(( $(date +%s) - 1000 )) > "$(chome "$idt")/job/runs/1/started"
p=$(cat "$(chome "$idt")/job/runs/1/pid"); : > "$FAKE_SBX_DIR/calls.log"
FAKE_SBX_EXEC_LOST='run.sh.new' ap wait "$idt" --timeout 30 >/dev/null 2>&1 || true
check "the first command after the restart ends the overdue run" bash -c 'grep -m1 -- "--no-input exec" "$1" | grep -q "run.sh stop 1"' _ "$FAKE_SBX_DIR/calls.log"
nope "  even if nothing comes after it" kill -0 "$p" 2>/dev/null
check "  sandbox stopped, booking ended" is "$(cstate "$idt") $(nopen)" "stopped 0"
cwait "$idt" >/dev/null
check "  and it is collected as timed out" is "$(cget "$idt" STATE)" timed_out
fresh

# --- only a whole, well-formed listing is read ---
listed() { bash "$T/c65.sh" "$ROOT" listed "$1" | tr '\t\n' ' ;'; }
check "listing: a name with a prefix, any case of the state" is "$(listed '{"sandboxes":[{"name":"org/ap-x","status":"Running","t":{"name":"claude","status":"x"}}]}')" "ap-x running;"
check "listing: an empty one" is "$(listed '[]')$(bash "$T/c65.sh" "$ROOT" listed '[]' && echo ok)" ok
check "listing: an empty one as null" bash "$T/c65.sh" "$ROOT" listed '{"sandboxes":null}'
for j in '[{"name":"a","status":"stopped",}]' '[{"name":"a"}] x' '[{"name":"a"}' '[{"status":"stopped"}]' '[{"name":"a"},1]' '{"items":[]}' '<html>' '[{"name" "a"}]'; do
  nope "listing not understood: $j" bash "$T/c65.sh" "$ROOT" listed "$j"
done
unset AGENT_POOL_LOCAL_DIR AGENT_POOL_LOCAL_POLL AGENT_POOL_CLOUD_POLL AGENT_POOL_CLOUD_SETTLE; cd "$T/proj"

echo "66. gc and delete free leftover data volumes and old agent images"
cd "$T/proj"; fake_host 64 0.10
VD="$FAKE_SBX_DIR.volumes"; IM="$FAKE_SBX_DIR.images.json"; rm -rf "$VD" "$IM"; mkdir -p "$VD"
vol() { echo "$2" > "$VD/$1"; }
vols() { ls "$VD" | tr '\n' ' '; }
idg=$(echo "task G" | ap start --profile small 2>/dev/null); ap wait "$idg" --timeout 60 >/dev/null || true; runner_gone "$idg"
idk=$(echo "task K" | ap start --profile small 2>/dev/null); ap wait "$idk" --timeout 60 >/dev/null || true; runner_gone "$idk"
vol sandbox-volume-g "ap-$idg"; vol sandbox-volume-k "ap-$idk"
"$AC" delete "$idg" >/dev/null
check "delete removes the job's volume, and no other" is "$(vols)" "sandbox-volume-k "
# a job whose sandbox is still being created (on record, not listed yet), one of nobody's, one not ours, a live one
mkdir -p "$J/j-20200101-000000-0001"
echo '{"id":"j-20200101-000000-0001","status":"queued","sandbox":"ap-starting","created_at":1,"owner":"laptop"}' > "$J/j-20200101-000000-0001/meta.json"
mkdir -p "$FAKE_SBX_DIR/ap-live" "$FAKE_SBX_DIR/mine-running"; echo stopped > "$FAKE_SBX_DIR/ap-live/state"
vol sandbox-volume-gone ap-j-gone; vol sandbox-volume-starting ap-starting; vol sandbox-volume-mine my-own-box; vol sandbox-volume-live ap-live
old=2020-01-01T00:00:00.1234567Z
img() { jq -cn --arg n "$1" --arg t "${2:-$old}" --argjson c "${3:-0}" '{containers: $c, created_at: $t, id: "sha256:\($n)", names: (if $n == "" then [] else [$n] end), size: null}'; }
images() { { img docker.io/sbx/shell@sha256:a; img docker.io/library/sandbox-kit-assembled:x; img docker.io/library/sbx-kit-src@sha256:b
  img docker.io/sbx/claude:new "$(date -u +%Y-%m-%dT%H:%M:%S.5Z)"; img docker.io/sbx/codex:used "$old" 1; img ghcr.io/x/vibe-image@sha256:c
  img docker.io/library/ubuntu:26.04; img ""; img docker.io/sbx/pinned@sha256:d; } | jq -s '{images: .}' > "$IM"; }
names() { jq -r '[.images[].names[]] | sort | join(" ")' "$IM"; }
images; before="$(vols)| $(names)"
rc=0; FAKE_SBX_NO_VOLUMES=1 "$AC" gc >/dev/null 2>&1 || rc=$?
check "an sbx without these commands: gc works and changes nothing" is "$rc $(vols)| $(names)" "0 $before"
echo "IMAGE_TTL_DAYS=0" >> "$AGENT_POOL_CONFIG"; "$AC" gc >/dev/null
check "IMAGE_TTL_DAYS=0 keeps all images" is "$(names | wc -w)" 8
sed -i '/^IMAGE_TTL_DAYS=0$/d' "$AGENT_POOL_CONFIG"
echo "VIBE_SBX_TEMPLATE=sbx/pinned:1@sha256:d" >> "$AGENT_POOL_CONFIG"; UI="$T/state/unused-images.json"
"$AC" gc >/dev/null
check "an image is kept until gc has seen it unused for IMAGE_TTL_DAYS, however old it is" is "$(names | wc -w)" 8
jq 'map_values(. - 8 * 86400) | .["docker.io/sbx/claude:new"] += 8 * 86400 | .["docker.io/sbx/codex:used"] = 1' "$UI" > "$UI.t" && mv "$UI.t" "$UI"
"$AC" gc >/dev/null; sed -i '/^VIBE_SBX_TEMPLATE=sbx.pinned/d' "$AGENT_POOL_CONFIG"
check "  one that is in use starts anew" jqq 'has("docker.io/sbx/codex:used") | not' "$UI"
check "gc removes volumes of ap- sandboxes that are gone" test ! -e "$VD/sandbox-volume-gone"
check "  and keeps those of jobs, of jobs being started, of listed sandboxes and of others" is "$(vols)" "sandbox-volume-k sandbox-volume-live sandbox-volume-mine sandbox-volume-starting "
check "gc removes unused old images of Docker and sbx's own builds, and only those, and none the config names" is "$(names)" "docker.io/library/ubuntu:26.04 docker.io/sbx/claude:new docker.io/sbx/codex:used docker.io/sbx/pinned@sha256:d ghcr.io/x/vibe-image@sha256:c"
rm -rf "$J/j-20200101-000000-0001" "$FAKE_SBX_DIR/ap-live" "$FAKE_SBX_DIR/mine-running" "$VD" "$IM"
"$AC" delete "$idk" >/dev/null

echo "67. conditions that could never be evaluated are refused when a flow is checked or started, and for --if"
cd "$T/proj"; fake_host 64 0.10
flow67() { printf 'steps:\n  a:\n    profile: small\n    brief: review it, end with FINDINGS\n  b:\n    profile: small\n    brief: review it too, end with FINDINGS\n  fix:\n    after: [a, b]\n    profile: small\n    brief: fix it\n    if: %s\n' "$1" > "$T/f67.yaml"; ap flow check "$T/f67.yaml" 2>&1 || true; }
for c in 'findings(a) + findings(b) > 0' '(findings(a) > 0)' 'findings(a) > 0 &&  findings(b) > 0' 'findings(a) > 0 and' 'or findings(a) > 0' \
         'findings(a)' 'findings(a) => 1' 'findings(a) > done' 'status(a) > 0' 'status(nosuch) == done' 'exit(nosuch) != 0' 'findings(nosuch) > 0' 'count(a) > 0' 'status(a) == Done'; do
  out=$(flow67 "\"$c\"")
  check "flow check refuses: $c" bash -c '[[ "$1" == *"step fix: if: "*"Grammar: TERM (and|or TERM)*"* && "$1" != *"flow file OK"* ]]' _ "$out"
done
for c in 'findings(a) > 0 or findings_high(b) > 0' 'findings_medium(a) == 0 and findings_low(b) <= 2 and status(a) != failed' 'done == status(a)' 'exit(a) != 0' '1 < findings(b)'; do
  check "flow check accepts: $c" grep -q "flow file OK" <<<"$(flow67 "\"$c\"")"
done
n=$(ap flow list | grep -c '^c-' || true); nj=$(find "$J" -mindepth 1 -maxdepth 1 -name 'j-*' | wc -l)
flow67 '"findings(a) + findings(b) > 0"' >/dev/null
out=$(ap flow start "$T/f67.yaml" 2>&1) && rc=0 || rc=$?
check "flow start refuses it too, naming the step" bash -c '[[ $1 != 0 && "$2" == *"step fix: if: can"* ]]' _ "$rc" "$out"
check "  and starts nothing" is "$(ap flow list | grep -c '^c-' || true) $(find "$J" -mindepth 1 -maxdepth 1 -name 'j-*' | wc -l)" "$n $nj"
printf 'steps:\n  a:\n    profile: small\n    brief: review, end with FINDINGS\n  b:\n    after: a\n    profile: small\n    brief: again, end with FINDINGS\nrepeat:\n  steps: [a, b]\n  while: findings(b) + 1 > 0\n' > "$T/f67r.yaml"
check "a repeat's while is checked" grep -q "step a_2: if: can't read" <<<"$(ap flow check "$T/f67r.yaml" 2>&1 || true)"
idq=$(echo "x" | ap start --profile small 2>/dev/null); ap wait "$idq" --timeout 60 >/dev/null || true; runner_gone "$idq"
nj=$(find "$J" -mindepth 1 -maxdepth 1 -name 'j-*' | wc -l)
out=$(echo y | ap start --profile small --after "$idq" --if "findings($idq) + 1 > 0" 2>&1) && rc=0 || rc=$?
check "start --if is checked: refused, nothing created" bash -c '[[ $1 != 0 && "$2" == *"--if: can"*"Grammar:"* && $3 == "$4" ]]' _ "$rc" "$out" "$(find "$J" -mindepth 1 -maxdepth 1 -name 'j-*' | wc -l)" "$nj"
out=$(ap followup "$idq" --after "$idq" --if "status(nosuch) == done" --message-file "$T/f67.yaml" 2>&1) && rc=0 || rc=$?
check "followup --if is checked" bash -c '[[ $1 != 0 && "$2" == *"--if: unknown reference"* ]]' _ "$rc" "$out"
check "  nothing is queued or left behind" is "$(mf "$idq" '.followup_queue // [] | length') $(find "$J/$idq" -name '.followup.*' | wc -l)" "0 0"
ap delete "$idq" >/dev/null

echo "99. test cleanup only kills this run's runners"
( exec -a "agentctl _run j-20260101-000000-dead" sleep 300 ) & decoy=$!
idK=$(echo "SLEEP=30 cleanup target" | ap start --profile small 2>/dev/null)
wait_status "$idK" running
kill_test_runners; sleep 1
nope "own runner killed" pgrep -f "agentctl _run $idK"
check "unrelated 'agentctl _run' process survives" kill -0 "$decoy"
kill "$decoy" 2>/dev/null || true
check "cleanup is silent for runners that already exited" is "$(kill_test_runners 2>&1)" ""

# The TEST_ONLY filter itself: a bad selector must fail before anything runs, never end in a green
# "passed 0, failed 0". (env -u: a filtered parent run exports _TEST_ONLY_APPLIED, which the child
# must not inherit or it would skip its own filter.)
check "TEST_ONLY with an unknown section number exits 2, running nothing" bash -c "
  out=\$(env -u _TEST_ONLY_APPLIED -u _TEST_ONLY_FILE TEST_ONLY=999 bash '$ROOT/tests/test.sh' 2>&1); rc=\$?
  [[ \$rc == 2 && \"\$out\" == *'no such section: 999'* && \"\$out\" != *'passed '* ]]"
check "TEST_ONLY with a non-numeric value exits 2 (the value is echoed into the generated script)" bash -c "
  env -u _TEST_ONLY_APPLIED -u _TEST_ONLY_FILE TEST_ONLY='61;id' bash '$ROOT/tests/test.sh' >/dev/null 2>&1; [[ \$? == 2 ]]"
check "TEST_ONLY with only separators exits 2 (no section number given)" bash -c "
  env -u _TEST_ONLY_APPLIED -u _TEST_ONLY_FILE TEST_ONLY=' , ' bash '$ROOT/tests/test.sh' >/dev/null 2>&1; [[ \$? == 2 ]]"

echo; echo "passed $pass, failed $fail"
((fail == 0))
