# shellcheck shell=bash
# ap start --local: jobs in sandboxes on this computer (Docker's `sbx`), without the server.
# ap start --cloud: the same in Docker's cloud (ap-cloud.sh); the record, WHERE=cloud, stays on this computer.
# Sourced by ap (uses its die, label, snapshot_commit). No jq needed here: JSON is read inside the sandbox.
#
# Everything lives in ~/.agent-pool (AGENT_POOL_LOCAL_DIR): local.conf, claude.env, local/JOB_ID/.
# local.conf (KEY=VALUE; written by `ap local setup` and `ap local set`):
#   STORAGE    where sbx keeps images and VM disks (SANDBOXES_STORAGE_ROOT)
#   MAX_JOBS   local jobs running at the same time (1)     CPUS, MEM_GB   default size (2, 4)
#   ALLOW_GITHUB  yes: start although sbx has a GitHub secret for all sandboxes (no)
#   MODEL      default Claude model (sonnet)               LIMIT          default run limit in seconds (10800)
#   CODEX_MODEL, VIBE_MODEL, AGY_MODEL   default model of the other agents (codex, agy: the CLI's own)
#   VIBE_TEMPLATE  image of vibe sandboxes                 AGY_KIT        kit of agy sandboxes (folder or reference)
#   CLOUD_*    see ap-cloud.sh

L_HOME=${AGENT_POOL_LOCAL_DIR:-$HOME/.agent-pool}
L_JOBS=$L_HOME/local; L_CONF=$L_HOME/local.conf; L_CLAUDE_ENV=$L_HOME/claude.env
L_ID_RE='^l-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}([0-9a-f]{8})?$'   # cloud ids are longer
L_SB_JOB=/home/agent/job
L_VIBE_KIT=docker.io/sbx/vibe:2.25.5   # brings the credential wiring and network rules; the image has Vibe 3.2.10
L_VIBE_TEMPLATE=ghcr.io/pixelplanet/vibe-image@sha256:42f328b2ae9467732805bceaf5fde1b6b5867d427c6579c75c11a11f1cffa788
# Keys of this computer are never handed to sbx: it could pass them on, and an API key would pay instead
# of the login. (A Claude job gets its token from claude.env.)
L_NOKEYS=()
for L_V in $(compgen -e); do case $L_V in OPENAI_*|MISTRAL_*|ANTHROPIC_API_KEY|GEMINI_API_KEY|GOOGLE_API_KEY|CODEX_API_KEY|CLAUDE_CODE_OAUTH_TOKEN) L_NOKEYS+=(-u "$L_V");; esac; done
l_windows() { case "$(uname -s 2>/dev/null)" in MSYS*|MINGW*|CYGWIN*) return 0;; esac; return 1; }
l_native() { if l_windows; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }
l_conf() { local v=""; [[ ! -f "$L_CONF" ]] || v=$(sed -n "s/^$1=//p" "$L_CONF" | tail -1 | tr -d '\r'); printf '%s\n' "${v:-${2:-}}"; }
l_conf_set() { mkdir -p "$L_HOME"; { [[ ! -f "$L_CONF" ]] || grep -v "^$1=" "$L_CONF" || true; echo "$1=$2"; } > "$L_CONF.tmp"; mv "$L_CONF.tmp" "$L_CONF"; }

L_SBX=""
l_init() {
  [[ -z "$L_SBX" ]] || return 0
  local win="" c
  trap 'l_cleanup; cleanup' EXIT
  trap 'exit 129' HUP
  if [[ -n "${AGENT_POOL_SBX:-}" ]]; then L_SBX=$AGENT_POOL_SBX
  elif c=$(command -v sbx); then L_SBX=$c
  else
    # Installed after this shell was started: not on its PATH yet.
    if l_windows && [[ -n "${LOCALAPPDATA:-}" ]]; then win="$(cygpath -u "$LOCALAPPDATA")/DockerSandboxes/bin/sbx.exe"; fi
    [[ -n "$win" && -x "$win" ]] || die "sbx (Docker Sandboxes) is not installed; see docs/LOCAL.md"
    L_SBX=$win
  fi
  # Windows: never below AppData. Apps installed as packages (such as the Claude desktop app) see a
  # private copy of it, and the sbx service then can't open its sockets there.
  if [[ -z "${SANDBOXES_STORAGE_ROOT:-}" ]]; then
    c=$(l_conf STORAGE); if [[ -z "$c" ]] && l_windows; then c=$(l_native "$L_HOME/sbx"); fi
    [[ -z "$c" ]] || export SANDBOXES_STORAGE_ROOT=$c
  fi
}
# Never hands this shell's ssh agent to sbx. MSYS_*: Git Bash must not rewrite /home/agent/... arguments.
l_env() { env -u SSH_AUTH_SOCK -u GH_TOKEN -u GITHUB_TOKEN ${L_NOKEYS[@]+"${L_NOKEYS[@]}"} MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' "$L_SBX" ${L_CLOUD:+"$L_CLOUD"} "$@"; }
# Which sbx the calls go to. The cloud's exec has no --no-progress.
L_CLOUD=""; L_NP=--no-progress
l_mode() { if [[ "$1" == cloud ]]; then L_CLOUD=--cloud; L_NP=""; else L_CLOUD=""; L_NP=--no-progress; fi; }
# In the cloud, every exec needs a booking: on a stopped sandbox it would start it, and billing.
l_sbx() {
  [[ -z "$L_CLOUD" || "$1" != exec ]] || c_may_exec "$@" || return 125
  l_env --no-input "$@"
}
l_exec() { l_sbx exec ${L_NP:+"$L_NP"} "$@" </dev/null; }
l_run() { local id=$1; shift; l_exec "ap-$id" bash "$L_SB_JOB/run.sh" "$@"; }

l_get() { sed -n "s/^$2=//p" "$L_JOBS/$1/meta" 2>/dev/null | tail -1; }
l_set() {   # ID KEY VALUE [KEY VALUE]...
  local id=$1 f="$L_JOBS/$1/meta" k v t; shift; t=$(mktemp "$L_JOBS/$id/meta.XXXXXX"); cat "$f" > "$t" 2>/dev/null || true
  while (($#)); do k=$1; v=${2//$'\n'/ }; shift 2; { grep -v "^$k=" "$t" || true; printf '%s=%s\n' "$k" "$v"; } > "$t.n"; mv "$t.n" "$t"; done
  mv "$t" "$f"
}
l_need() { [[ "${1:-}" =~ $L_ID_RE ]] || die "invalid local job id '${1:-}'"; [[ -f "$L_JOBS/$1/meta" ]] || die "no such local job: $1"; }
l_ids() { local f; for f in "$L_JOBS"/l-*/meta; do [[ -f "$f" ]] && basename "$(dirname "$f")"; done; return 0; }
# Text from a sandbox, before it is shown or stored: without control characters (terminal escapes).
l_clean() { LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C sed $'s/\xc2[\x80-\x9f]//g'; }
l_hm() { local s=$1; if (( s % 3600 == 0 )); then echo "$((s / 3600))h"; elif (( s >= 60 )); then echo "$((s / 60))m"; else echo "${s}s"; fi; }

# running | stopped | ... | missing. Only looks: `sbx exec` would start a stopped sandbox.
l_vm_state() {
  [[ -z "$L_CLOUD" ]] || { c_state "$1"; return; }
  local out s; out=$(l_sbx ls --json </dev/null) || return 1
  [[ "$out" == *"["* ]] || return 1
  s=$(tr -d ' \r\n' <<<"$out" | grep -oE "\"name\":\"ap-$1\"[^}]*" | grep -oE '"status":"[a-z_]+"' | head -1 | cut -d'"' -f4) || true
  printf '%s\n' "${s:-missing}"
}

# `sbx rm` keeps the data volumes a kit made (Vibe's ~/.vibe): they go too. An sbx without volumes: nothing to do.
l_volumes() { l_sbx volume ls -q --sandbox "$1" </dev/null 2>/dev/null | tr -d '\r' | grep -xE '[A-Za-z0-9][A-Za-z0-9_.-]*' || true; }
l_rm_volumes() {   # NAMES
  local v
  for v in $1; do l_sbx volume rm --force "$v" >/dev/null 2>&1 </dev/null || echo "ap: note: could not remove a sandbox's volume: sbx volume rm $v" >&2; done
}
l_rm() {   # SANDBOX, local: remove it and its volumes. 1: it is still there
  local v; v=$(l_volumes "$1")
  l_sbx rm --force "$1" >/dev/null 2>&1 </dev/null || return 1
  l_rm_volumes "$v"
}
# Building a kit (agy) starts a helper sandbox of up to 8 GB that stays. If it did not run before, it is stopped.
L_BUILDER=sbx-kit-builder; L_BUILDING=""
l_running() { l_sbx ls --json </dev/null 2>/dev/null | tr -d ' \r\n' | grep -oE "\"name\":\"$1\"[^}]*" | grep -q '"status":"running"'; }
l_builder_watch() { l_running "$L_BUILDER" || L_BUILDING=1; }   # before a sandbox is made from a kit
l_builder_done() {
  [[ -n "$L_BUILDING" ]] || return 0
  L_BUILDING=""; l_mode local
  ! l_running "$L_BUILDER" || l_sbx stop "$L_BUILDER" >/dev/null 2>&1 </dev/null || true
}

# "PID START_TIME" of a process, and whether that very process still runs (pids are reused, soon after a reboot).
l_proc() {
  local t=""; if [[ -r /proc/$1/stat ]]; then t=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20); else t=$(ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' '_'); fi
  echo "$1 $t"
}
l_proc_alive() {   # when its start time can't be read just now, it counts as alive
  local p=${1%% *} now; [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null || return 1
  now=$(l_proc "$p") || true; [[ "$now" == "$1" || "$now" == "$p " ]]
}

# Take lock file $1, or 1 if it is taken. A hard link: the file appears with its owner in it, never empty.
# A dead owner's lock is removed under a second lock and only if it is still that owner's: otherwise it could be
# the one the next process has just taken.
l_take() {
  local k=$1 t="$1.$$" p rc=1
  l_proc $$ 2>/dev/null > "$t" || return 1
  if ln "$t" "$k" 2>/dev/null; then rc=0
  elif p=$(cat "$k" 2>/dev/null) && ! l_proc_alive "$p" && mkdir "$k.steal" 2>/dev/null; then
    [[ "$(cat "$k" 2>/dev/null)" != "$p" ]] || rm -f "$k"
    rmdir "$k.steal"
  fi
  rm -f "$t"; return "$rc"
}

# One process at a time works on a job: a late `sbx stop` or record of one must not hit the next run of another.
L_HELD=" "
l_jlock() {   # waits up to 3 minutes; 1: the job is gone, or stays busy
  local id=$1 k="$L_JOBS/$1/.lock" t0=$SECONDS
  while ! l_take "$k"; do
    [[ -f "$L_JOBS/$id/meta" ]] || { echo "ap: $id was deleted" >&2; return 1; }
    (( SECONDS - t0 < 180 )) || { echo "ap: another ap command is busy with $id (if not: remove $k and $k.steal)" >&2; return 1; }
    sleep 0.3
  done
  L_HELD="$L_HELD$id "
}
l_junlock() { L_HELD=${L_HELD/" $1 "/" "}; rm -f "${L_JOBS:?}/$1/.lock"; }

# Bring a job's record up to date. A run that has ended is collected (result, log, branch) and its
# sandbox stopped, which gives its memory back; its files stay until `ap delete`.
# 1: could not find out; the record stays as it is. `collect`: see c_refresh_held (cloud only).
l_refresh() {
  local id=$1 mode=${2:-look} rc=0 L_CLOUD L_NP
  l_mode "$(l_get "$id" WHERE)"
  case "$(l_get "$id" STATE)" in running|starting) ;; *) [[ -n "$L_CLOUD" ]] && c_open "$id" >/dev/null || return 0;; esac
  if [[ "$L_HELD" == *" $id "* ]]; then l_refresh_held "$id" "$mode"; return; fi
  if [[ "$(l_get "$id" STATE)" == starting ]] && l_starter_alive "$id"; then return 0; fi
  l_jlock "$id" || return 1
  l_refresh_held "$id" "$mode" || rc=$?
  l_junlock "$id"; return "$rc"
}
# The repository itself, not the folder: a linked worktree may be gone when its job is looked at again.
l_gitdir() { git rev-parse --path-format=absolute --git-common-dir; }
l_starter_alive() { l_proc_alive "$(l_get "$1" STARTER)"; }
l_run_state() {   # ID: what run.sh says about the job's last run
  local id=$1 n s; n=$(l_get "$id" RUNS)
  s=$(l_run "$id" state "$n" 2>/dev/null | tr -d '\r') || s=$(l_resend "$id" && l_run "$id" state "$n" | tr -d '\r') || { echo "ap: could not reach the sandbox of $id" >&2; return 1; }
  case $s in running|done|failed|timed_out|stopped|interrupted|missing) echo "$s";; *) echo failed;; esac
}
l_refresh_held() {
  [[ -z "$L_CLOUD" ]] || { c_refresh_held "$@"; return; }
  local id=$1 vm s st; st=$(l_get "$id" STATE)
  case $st in running) ;; starting) ! l_starter_alive "$id" || return 0;; *) return 0;; esac
  vm=$(l_vm_state "$id") || { echo "ap: could not ask sbx about $id" >&2; return 1; }
  if [[ "$vm" == missing ]]; then
    if [[ "$st" == starting ]]; then l_set "$id" STATE failed REASON "its start was interrupted" VM none; return 0; fi
    echo "ap: sbx does not show the sandbox of $id (is it running with another storage folder? see: ap local). If the sandbox was removed: ap delete $id --force" >&2
    return 1
  fi
  if [[ "$st" == starting ]]; then   # ap was killed during the start; had it got as far as the agent?
    s=$(l_exec "ap-$id" bash -c "cat $L_SB_JOB/runs/1/state 2>/dev/null || echo none" | tr -d '\r') || { echo "ap: could not reach the sandbox of $id" >&2; return 1; }
    if [[ "$s" == none ]]; then
      l_sbx stop "ap-$id" >/dev/null 2>&1 </dev/null || true
      l_set "$id" STATE failed REASON "its start was interrupted"; return 0
    fi
    l_set "$id" STATE running
  fi
  s=$(l_run_state "$id") || return 1
  [[ $s != running ]] || return 0
  l_collect "$id" "$s"
}
# run.sh lies where the agent can delete or break it.
l_resend() { l_sbx exec ${L_NP:+"$L_NP"} -i "ap-$1" bash -c "mkdir -p $L_SB_JOB && cat > $L_SB_JOB/run.sh" < "$(l_files)/run.sh"; }
L_NOT_STARTED="the agent was not started"
# Any failing step leaves the job as running: the next look tries again, and nothing is taken for "no commits".
l_collect() {   # with the job's lock held
  local id=$1 s=$2 d="$L_JOBS/$1" n sum reason="" k v kv=() h
  n=$(l_get "$id" RUNS)
  l_run "$id" log "$n" 100000 2>/dev/null | l_clean > "$d/log.$n.txt" || return 1
  l_exec "ap-$id" bash -c "cat $L_SB_JOB/runs/$n/result.md 2>/dev/null || true" | l_clean > "$d/result.$n.md" || return 1
  sum=$(l_run "$id" summary "$n" "agent/$id" | l_clean) || return 1
  grep -qE '^OTHER=([0-9]+|unknown)$' <<<"$sum" || return 1
  for k in EXIT DIRTY OTHER SECS USAGE; do v=$(sed -n "s/^$k=//p" <<<"$sum" | head -1); kv+=("$k" "$v"); done
  case $s in
    timed_out) reason="hit its time limit";;
    missing) s=failed; reason=$L_NOT_STARTED;;
    interrupted) s=stopped; reason="interrupted: the sandbox was stopped during the run ($([[ -n "$L_CLOUD" ]] && echo "its deadline?" || echo "PC restart?")); continue with ap followup";;
    failed) if [[ "$sum" == *"EXIT=137"* ]]; then reason="killed, probably out of memory; start a new job with a larger --mem"
            else
              reason=$(sed -n 's/^ERROR=//p' <<<"$sum" | head -1 | cut -c1-300)
              [[ -n "$reason" ]] || reason=$(grep -v '^[[:space:]]*$' "$d/log.$n.txt" | tail -1 | cut -c1-300) || reason=""
              h=$(l_harness "$id")
              if [[ "$h" != claude ]] && grep -qiE '(^|[^0-9])401([^0-9]|$)|unauthori[sz]ed|invalid api key|token_expired' <<<"$reason"; then
                reason="$reason (to log in again: ap local login $h)"
              fi
            fi;;
  esac
  if [[ "$s" != done ]] && grep -qx 'COSTCAP=1' <<<"$sum"; then s=stopped; reason="reached the cap for Docker's hosted models (\$$(l_conf CLOUD_MODEL_RUN 1) a run, or what was left of the month); continue with ap followup"; fi
  if grep -qx 'REPO=gone' <<<"$sum"; then s=failed; reason="the repository in the sandbox is missing or was replaced; its commits could not be brought over"
  else l_pull "$id" || { echo "ap: could not get the branch of $id out of its sandbox yet" >&2; return 1; }; fi
  [[ -n "$L_CLOUD" ]] || l_sbx stop "ap-$id" >/dev/null 2>&1 </dev/null || true
  l_set "$id" STATE "$s" REASON "$reason" "${kv[@]}"
  if [[ -n "$(l_get "$id" PROVIDER)" ]]; then   # (no report of the use: the whole cap stays counted)
    v=$(sed -n 's/^SPENT=//p' <<<"$sum" | head -1)
    [[ ! "$v" =~ ^[0-9]{1,12}$ ]] || m_spent "$id" "$n" "$v" || true
  fi
  # In the cloud the result is on record first: killed here, ap needs no paid start to read it. An
  # unconfirmed stop stays booked, and the next look tries it again.
  [[ -z "$L_CLOUD" ]] || c_stop "$id" || true
}
# The sandbox's commits as sandbox/agent/ID in the repository the job came from.
l_pull() {
  local id=$1 d="$L_JOBS/$1" repo; repo=$(l_get "$id" GITDIR)
  l_run "$id" bundle "agent/$id" > "$d/branch.new" || return 1
  if [[ ! -s "$d/branch.new" ]]; then rm -f "$d/branch.new"; return 0; fi
  [[ -z "$L_CLOUD" ]] || git bundle list-heads "$d/branch.new" >/dev/null 2>&1 || { rm -f "$d/branch.new"; return 1; }
  mv -f "$d/branch.new" "$d/branch.bundle" || return 1
  l_set "$id" COMMITS 1 FETCHED 0
  if l_fetch_into "$id" "$repo" 2>/dev/null; then l_set "$id" FETCHED 1
  else echo "ap: note: could not add the branch to $(l_get "$id" REPO); run 'ap fetch $id' inside that repository" >&2; fi
}
# Only this one ref: no tags, which the sandbox chooses, and nothing else of the user's repository changes.
l_fetch_into() { git --git-dir="$2" fetch -q --no-tags --no-recurse-submodules --no-write-fetch-head "$L_JOBS/$1/branch.bundle" "+refs/heads/agent/$1:refs/remotes/sandbox/agent/$1"; }

l_lock() {
  mkdir -p "$L_JOBS"
  for _ in 1 2 3; do if l_take "$L_JOBS/.lock"; then L_LOCKED=1; return 0; fi; sleep 0.3; done
  die "another local job is being started right now; try again in a minute (if not: remove $L_JOBS/.lock and .lock.steal)"
}
L_LOCKED=""; L_NEW=""; L_NEW_CLOUD=""; L_REFUSED=""; L_WOKE=""
l_cleanup() {
  local id
  trap '' INT TERM HUP   # a second Ctrl-C must not cut this short
  [[ -z "$C_LOCKED" ]] || c_unlock
  # A cloud sandbox that was started and got no run must not keep running.
  if [[ -n "$L_WOKE" ]]; then l_mode cloud; l_set "$L_WOKE" STARTREQ "$(c_now)" || true; c_stop "$L_WOKE" || true; fi
  for id in $L_HELD; do rm -f "${L_JOBS:?}/$id/.lock"; done
  if [[ -n "$L_NEW" ]]; then   # a start that did not get through leaves nothing behind
    if [[ -n "$L_NEW_CLOUD" ]]; then c_abandon "$L_NEW" || L_NEW=""
    else l_mode local; l_rm "ap-$L_NEW" || true; fi
  fi
  l_builder_done
  if [[ -n "$L_NEW" ]]; then
    git update-ref -d "refs/agent-pool/local/$L_NEW" 2>/dev/null || true
    rm -rf "${L_JOBS:?}/$L_NEW"
  fi
  [[ -z "$L_LOCKED" ]] || rm -f "$L_JOBS/.lock"
}

# Room for one more running job (not counting $1)?
l_room() {
  [[ -z "$L_CLOUD" ]] || { c_room "$1"; return; }   # this computer's memory and disk don't matter there
  local id n=0 max free mem=$2 disk dir
  max=$(l_conf MAX_JOBS 1)
  for id in $(l_ids); do
    [[ "$id" != "$1" && "$(l_get "$id" WHERE)" != cloud ]] || continue
    l_refresh "$id" || true
    case "$(l_get "$id" STATE)" in running|starting) n=$((n + 1));; esac
  done
  (( n < max )) || die "$n local job(s) already running (limit $max; ap local set MAX_JOBS N). Wait for it, or start this one on the server (without --local)"
  if [[ -r /proc/meminfo ]]; then
    free=$(awk '/^MemAvailable:/ {a=$2} /^MemFree:/ {f=$2} END {print int((a ? a : f) / 1048576)}' /proc/meminfo)
    (( free >= mem )) || die "only $free GB of memory free, the sandbox may use $mem GB. Close something, or pass a smaller --mem"
  fi
  dir=${SANDBOXES_STORAGE_ROOT:-$HOME}; if l_windows; then dir=$(cygpath -u "$dir"); fi
  while [[ ! -d "$dir" ]]; do dir=$(dirname "$dir"); done
  disk=$(df -Pk "$dir" | awk 'NR == 2 {print int($4 / 1048576)}')
  (( disk >= 5 )) || die "only $disk GB free where sandboxes are stored ($dir)"
}
# Is the sbx service the one with ap's storage? On Windows there is one service for all storage folders.
l_same_storage() {
  local out want; [[ -n "${SANDBOXES_STORAGE_ROOT:-}" ]] || return 0
  out=$(l_sbx daemon status </dev/null 2>/dev/null | grep -i 'logs:' | tr '\\A-Z' '/a-z') || return 0
  want=$(tr '\\A-Z' '/a-z' <<<"${SANDBOXES_STORAGE_ROOT%[/\\]}")
  [[ "$out" == *"$want/"* ]]
}
l_check_host() {
  [[ -z "$L_CLOUD" ]] || { c_check_host; return; }
  local v; l_sbx ls >/dev/null </dev/null || die "sbx does not answer; try: ap local status"
  l_same_storage || die "the sbx service is running with another storage folder than ap's ($SANDBOXES_STORAGE_ROOT). When your own sandboxes are done, run: ap local setup"
  # With a GitHub secret in sbx, the agent could push with the user's rights.
  v=$(l_sbx secret ls --json </dev/null | tr -d ' \r\n') || die "could not check sbx's stored secrets"
  if [[ "$(l_conf ALLOW_GITHUB no)" != yes ]] && grep -oE '\{[^{}]*\}' <<<"$v" | grep -i github | grep -q '"scope":"global"'; then
    die "sbx has a GitHub secret for all sandboxes: the agent could push to GitHub as you. Remove it (sbx secret rm github), or allow this: ap local set ALLOW_GITHUB yes"
  fi
  v=$(l_sbx settings get ssh.agentForwardingEnabled </dev/null | tr -d '\r') || die "sbx does not answer; try: ap local status"
  [[ "$v" == false ]] || die "sandboxes could use the ssh keys of this computer. Run: ap local setup
ap: (after your own use of sbx with another storage folder, stop its service first: sbx daemon stop)"
}
l_harness() { local h; h=$(l_get "$1" HARNESS); echo "${h:-claude}"; }
l_title() { case $1 in claude) echo Claude;; codex) echo Codex;; vibe) echo Vibe;; agy) echo agy;; esac; }
l_service() { case $1 in codex) echo openai;; vibe) echo mistral;; agy) echo antigravity;; esac; }
# sbx's stored secrets, one {...} per line. Only names and scopes are looked at (sbx masks the values).
l_secrets() { local v; v=$(l_sbx secret ls --json </dev/null | tr -d ' \r\n') || return 1; grep -oE '\{[^{}]*\}' <<<"$v" || true; }
l_global_secret() { grep -F '"scope":"global"' <<<"$1" | grep -iF ":\"$2\""; }   # LIST SERVICE; prints it
l_check_login() {   # HARNESS
  local h=$1 v s
  if [[ "$h" == claude ]]; then
    grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "$L_CLAUDE_ENV" 2>/dev/null || die "no Claude login for local sandboxes yet. In your own terminal, run: ap local login"
    return 0
  fi
  [[ -z "$L_CLOUD" ]] || { c_check_login "$h"; return; }
  v=$(l_secrets) || die "could not check sbx's stored secrets"
  s=$(l_global_secret "$v" "$(l_service "$h")") || die "no $(l_title "$h") login for local sandboxes yet. In your own terminal, run: ap local login $h"
  if [[ "$h" == codex ]] && ! grep -qi oauth <<<"$s"; then
    echo "ap: note: sbx's openai secret does not look like a ChatGPT login; with an API key, codex bills your API account (to change: sbx secret rm openai, then ap local login codex)" >&2
  fi
}

L_MODEL_RE='^[A-Za-z0-9][A-Za-z0-9._:/@+-]*(\[1m\])?$'
# Write run N's files into DIR/runs/N.
l_run_files() {   # DIR N ID KIND LIMIT MODEL EFFORT FRESH PROMPT_FILE HARNESS
  local r="$1/runs/$2" root; root=$(l_files)
  mkdir -p "$r"; cp -- "$9" "$r/prompt.md"
  printf 'KIND=%s\nLIMIT=%s\nMODEL=%s\nEFFORT=%s\nFRESH=%s\nHARNESS=%s\n' "$4" "$5" "$6" "$7" "$8" "${10}" > "$r/opts"
  sed -e "s|{{JOB_ID}}|$3|g; s|{{BRANCH}}|agent/$3|g; s|{{LIMIT}}|$(l_hm "$5")|g" "$root/instructions.md" > "$r/instructions.md"
  [[ -z "$L_CLOUD" ]] || { echo "WALL=1" >> "$r/opts"   # a suspended sandbox: the limit counts wall time
    sed 's/isolated local sandbox VM/isolated cloud sandbox VM/' "$r/instructions.md" > "$r/instructions.tmp" && mv "$r/instructions.tmp" "$r/instructions.md"; }
}
l_send() { tar -C "$2" -cf - . | l_sbx exec ${L_NP:+"$L_NP"} -i "ap-$1" bash -c "mkdir -p $L_SB_JOB && tar -xf - -C $L_SB_JOB"; }
l_launch() {   # ID N KIND
  local e=()
  # The Claude token reaches only a Claude agent's process, and no file in the sandbox.
  # (With --provider docker it gets none: it would go to Docker's gateway.)
  [[ "$3" == script || "$(l_harness "$1")" != claude || -n "$(l_get "$1" PROVIDER)" ]] || e=(--env-file "$(l_native "$L_CLAUDE_ENV")")
  l_exec ${e[@]+"${e[@]}"} "ap-$1" bash "$L_SB_JOB/run.sh" launch "$2"
}
# "MODEL" of a claude job, "HARNESS MODEL" of another (default: the CLI's own model).
l_what() { local h m; h=$(l_harness "$1"); m=$(l_get "$1" MODEL); if [[ -n "$(l_get "$1" PROVIDER)" ]]; then echo "docker:$m"; elif [[ "$h" == claude ]]; then echo "$m"; else echo "$h ${m:-default}"; fi; }
l_line() {
  local id=$1 what eff; what=$(l_what "$id"); eff=$(l_get "$id" EFFORT); eff=${eff:+/$eff}
  if [[ "$(l_get "$id" KIND)" == script ]]; then what=script; eff=""; fi
  local box st; st=$(l_get "$id" STATE)
  if [[ "$(l_get "$id" WHERE)" == cloud ]]; then
    box="cloud sandbox ($(l_get "$id" TYPE))"
    [[ "$st" != running || "$(l_get "$id" ASLEEP)" != 1 ]] || st="$st (sandbox stopped, not collected: ap result $id)"
  else box="local sandbox ($(l_get "$id" CPUS) cpu / $(l_get "$id" MEM) GB)"; fi
  echo "$id | $box | $what$eff | limit $(l_hm "$(l_get "$id" LIMIT)") | $st"
}
# The kit agy sandboxes are made with: next to the installed files, or in the checkout.
l_agy_kit() {
  local d r; d=$(l_conf AGY_KIT)
  if [[ -z "$d" ]]; then r=$(l_files); d=$r/../kits/antigravity-mixin; [[ -f "$d/agy-mixin.yaml" ]] || d=$r/../../kits/antigravity-mixin; fi
  case $d in docker.io/*|dhi.io/*) echo "$d"; return 0;; esac
  [[ -f "$d/agy-mixin.yaml" ]] || die "the agy kit is not there ($d). Rerun client/install-claude.sh from your agent-pool checkout, or: ap local set AGY_KIT DIR"
  d=$(cd "$d" && pwd) || die "can't use the folder $d"
  l_native "$d"
}

# Files that go into the sandbox: next to this one (a checkout: worker/ too), or as installed.
l_files() { dirname "$(readlink -f "${BASH_SOURCE[0]}")"; }
l_worker_file() { local r; r=$(l_files); if [[ -f "$r/$1" ]]; then echo "$r/$1"; else echo "$r/../../worker/$1"; fi; }

# Options shared by start and followup; sets O_*.
l_opts() {
  local allow=$1; shift
  O_DESC="" O_MODEL="" O_EFFORT="" O_LIMIT="" O_MSG=- O_KIND=agent O_RUN="" O_CPUS="" O_MEM="" O_SETUP="" O_UNTRACKED=false O_FRESH=0 O_HARNESS="" O_PROVIDER="" O_TYPE="" O_LOCAL=false O_CLOUD=false
  while (($#)); do
    case "$allow $1" in
      "start --local") O_LOCAL=true; shift; continue;;
      "start --cloud") O_CLOUD=true; shift; continue;;
      "start --include-untracked") O_UNTRACKED=true; shift; continue;;
      "followup --fresh") O_FRESH=1; shift; continue;;
    esac
    (($# >= 2)) || die "$allow --local: unknown option or missing value: $1"
    case "$allow $1" in
      *" --desc") O_DESC=$2;; *" --model") O_MODEL=$2;; *" --effort") O_EFFORT=$2;; *" --timeout") O_LIMIT=$2;;
      *" --run") O_KIND=script; O_RUN=$2;;
      "start --brief-file"|"followup --message-file") O_MSG=$2;;
      "start --type") c_type_ok "$2" || die "--type: micro, small, medium, large, xl or included (got '$2')"; O_TYPE=$2;;
      "start --setup-file") O_SETUP=$2;; "start --cpus") O_CPUS=$2;; "start --mem") O_MEM=${2%[gG]};;
      "start --harness") case $2 in claude|codex|vibe|agy) O_HARNESS=$2;; *) die "--harness: claude, codex, vibe or agy (got '$2')";; esac;;
      "start --provider") [[ "$2" == docker ]] || die "--provider: only docker (Docker's hosted models, with --cloud) here; the server's providers need a job on the server"; O_PROVIDER=$2;;
      "followup --provider") die "a followup keeps its job's provider";;
      "followup --harness") die "a followup keeps its job's harness";;
      "start --profile") case $2 in review|small) O_CPUS=${O_CPUS:-1}; O_MEM=${O_MEM:-2};; medium) O_CPUS=${O_CPUS:-2}; O_MEM=${O_MEM:-4};;
                           large) O_CPUS=${O_CPUS:-4}; O_MEM=${O_MEM:-8};; *) die "start --local: profiles: small, medium, large (or --cpus N --mem GB)";; esac;;
      *) die "$1 is not available for local sandboxes (docs/LOCAL.md lists what is)";;
    esac
    shift 2
  done
  [[ -z "$O_MODEL" || "$O_MODEL" =~ $L_MODEL_RE ]] || die "invalid model '$O_MODEL'"
  [[ -z "$O_LIMIT" || "$O_LIMIT" =~ ^[1-9][0-9]{0,5}$ ]] || die "--timeout: seconds, a whole number"
  [[ "$O_CPUS" =~ ^([1-9][0-9]?)?$ && "$O_MEM" =~ ^([1-9][0-9]?)?$ ]] || die "--cpus and --mem (GB): whole numbers from 1 to 99"
}
l_check_agent() {   # HARNESS MODEL EFFORT: what that agent accepts
  local ok
  case $1 in codex) ok="low medium high xhigh max ultra";; vibe) ok="low high max";; *) ok="low medium high xhigh max";; esac
  [[ -z "$3" || ( "$3" != *" "* && " $ok " == *" $3 "* ) ]] || die "invalid effort '$3' for $1 (one of: $ok)"
  [[ "$1" == claude || "$2" != *'['* ]] || die "invalid model '$2' for $1"
}
l_model_default() {   # HARNESS; empty: pass none
  case $1 in claude) l_conf MODEL sonnet;; codex) l_conf CODEX_MODEL;; vibe) l_conf VIBE_MODEL mistral-5-flash;; agy) l_conf AGY_MODEL;; esac
}
l_message() {   # FILE: the brief or message
  if [[ "$O_KIND" == script ]]; then printf '%s\n' "$O_RUN" > "$1"
  elif [[ "$O_MSG" == - ]]; then cat > "$1"; else cp -- "$O_MSG" "$1"; fi
  grep -q '[^[:space:]]' "$1" || die "the brief is empty"
}

l_start() {
  l_opts start "$@"
  git rev-parse --verify -q HEAD >/dev/null 2>&1 || die "run inside a git repository with at least one commit"
  local h model limit cpus mem tmp id repo ut root sb gh out snap kit="" agent=() need=() type="" secs=0 t0 where="" cap="" mid ckit=()
  h=${O_HARNESS:-claude}; model=${O_MODEL:-$(l_model_default "$h")}; mid=$model
  if [[ -n "$O_PROVIDER" ]]; then
    $O_CLOUD || die "--provider docker is for --cloud"
    [[ "$h" == claude ]] || die "--provider docker runs with --harness claude only"
    [[ "$O_KIND" != script ]] || die "--provider is for an agent, not for --run"
    m_budget >/dev/null || exit 2
    mid=$(m_model "${O_MODEL:-${M_MODELS%%=*}}") || exit 2
    model=${mid%%=*}; mid=$(cut -d= -f2 <<<"$mid"); ckit=(--kit docker/inference)
  fi
  l_check_agent "$h" "$model" "$O_EFFORT"
  if $O_CLOUD; then
    ! $O_LOCAL || die "--local or --cloud, not both"
    [[ "$h" == claude || "$h" == codex ]] || die "--harness $h is not available in the cloud yet (its kit is untested there): claude or codex, or --local"
    [[ -z "$O_CPUS$O_MEM" ]] || die "--cloud: the size is --type micro|small|medium|large|xl|included (not --profile, --cpus or --mem)"
    l_mode cloud; where=cloud; cpus=""; mem=""
    c_budget >/dev/null || exit 2
    type=${O_TYPE:-$(l_conf CLOUD_TYPE small)}; c_type_ok "$type" || die "CLOUD_TYPE in $L_CONF is not a type: $type"
    [[ -z "$O_PROVIDER" || "$type" != included ]] || die "--provider docker needs a paid --type (micro is the smallest): Docker can't add its hosted models to the included sandbox"
    limit=${O_LIMIT:-$(l_conf CLOUD_LIMIT 3600)}; c_check_limit "$limit"
    secs=$((limit + C_MARGIN))
  else
    [[ -z "$O_TYPE" ]] || die "--type is for --cloud; a local sandbox takes --cpus and --mem (or --profile)"
    limit=${O_LIMIT:-$(l_conf LIMIT 10800)}; cpus=${O_CPUS:-$(l_conf CPUS 2)}; mem=${O_MEM:-$(l_conf MEM_GB 4)}
  fi
  root=$(l_files); repo=$(git rev-parse --show-toplevel)
  tmp=$(mktemp -d); CLEAN_DIR=$tmp; mkdir "$tmp/in"; l_message "$tmp/brief.md"
  [[ -z "$O_SETUP" ]] || cp -- "$O_SETUP" "$tmp/in/setup.sh"
  [[ "$(git rev-parse --is-shallow-repository)" != true ]] || die "this is a shallow clone, whose history can't be sent. Run first: git fetch --unshallow"
  l_init
  if [[ "$h" == agy ]]; then kit=$(l_agy_kit) || exit 2; fi
  [[ "$O_KIND" == script || "$h" != claude || -n "$O_PROVIDER" ]] || l_check_login "$h"
  l_lock; l_check_host
  [[ -z "$O_PROVIDER" ]] || cap=$(m_cap) || exit 2
  [[ "$O_KIND" == script || "$h" == claude ]] || l_check_login "$h"   # asks sbx: after its checks
  l_room "" "$mem"
  [[ "$type" != included ]] || c_included_free
  ut=$(git ls-files --others --exclude-standard | sed -n 1,20p)
  if [[ -n "$ut" ]] && ! $O_UNTRACKED; then
    echo "ap: note: untracked files are NOT sent; add them with 'git add', or pass --include-untracked:" >&2; sed 's/^/ap:         /' <<<"$ut" >&2
  fi

  # The cloud's sandbox names are shared by every computer of an account: more random there.
  id="l-$(date +%Y%m%d-%H%M%S)-$(od -An -N"$([[ -n "$where" ]] && echo 6 || echo 2)" -tx1 /dev/urandom | tr -d ' \n')"; sb="ap-$id"
  mkdir -p "$L_JOBS/$id"; L_NEW=$id; L_NEW_CLOUD=$L_CLOUD
  # Kept until the job is deleted: the sandbox's commits build on this one.
  snap=$(snapshot_commit "$O_UNTRACKED"); git update-ref "refs/agent-pool/local/$id" "$snap"
  git bundle create -q "$tmp/in/repo.bundle" "refs/agent-pool/local/$id" 2>/dev/null || die "could not pack the repository"
  cp "$(l_worker_file bootstrap.sh)" "$(l_worker_file git-guard.sh)" "$root/run.sh" "$tmp/in/"
  l_run_files "$tmp/in" 1 "$id" "$O_KIND" "$limit" "$mid" "$O_EFFORT" 0 "$tmp/brief.md" "$h"
  [[ -z "$cap" ]] || printf 'MAXCOST=%s\nPRICES=%s\n' "$cap" "$(m_prices)" >> "$tmp/in/runs/1/opts"
  l_set "$id" STATE starting STARTER "$(l_proc $$)" KIND "$O_KIND" DESC "${O_DESC:-$(grep -m1 '[^[:space:]]' "$tmp/brief.md" | cut -c1-100)}" LABEL "$(label)" REPO "$repo" GITDIR "$(l_gitdir)" \
    HARNESS "$h" MODEL "$model" EFFORT "$O_EFFORT" LIMIT "$limit" JOB_LIMIT "$limit" CPUS "$cpus" MEM "$mem" CREATED "$(date +%s)" RUNS 1
  [[ -z "$where" ]] || l_set "$id" WHERE "$where" TYPE "$type" PROVIDER "$O_PROVIDER"
  [[ "$O_KIND" == script ]] || l_set "$id" TALKED 1   # there is a conversation from now on

  if [[ -n "$where" ]]; then
    c_book "$id" "$type" "$secs" || exit 2   # in the ledger before the sandbox exists
    echo "ap: creating a cloud sandbox ($type) ..." >&2
    t0=$(date +%s)
    # --ttl: it stops by itself then, whatever happens here. No PATH: it only gets the bundle.
    out=$(l_sbx create --name "$sb" --type "$type" --ttl "${secs}s" --on-timeout stop ${ckit[@]+"${ckit[@]}"} "$h" </dev/null 2>&1) \
      || { L_REFUSED=1; case $out in *included_slot_occupied*|*"--type included cannot launch"*) L_REFUSED=sure;; esac; die "could not create the cloud sandbox: $(tail -3 <<<"$out")"; }
    # Its deadline counts from when it was made: at the latest, from now.
    c_fix "$id" $(( $(date +%s) - t0 + secs )) || die "could not write the cloud ledger"
    c_check_new "$id" "$secs" "$t0"
  else
    echo "ap: creating a local sandbox ..." >&2
    # No folder of this computer is given to it (no PATH argument): it only gets the bundle.
    case $h in
      claude|codex) agent=("$h");;
      vibe) agent=(-t "$(l_conf VIBE_TEMPLATE "$L_VIBE_TEMPLATE")" "$L_VIBE_KIT");;
      agy) agent=(--kit "$kit" -e AGY_CLI_DISABLE_AUTO_UPDATE=true -e "SSH_CONNECTION=sandbox 0 sandbox 0" shell);;
    esac
    [[ "$h" != agy ]] || l_builder_watch
    if ! out=$(l_sbx create --name "$sb" --cpus "$cpus" --memory "${mem}g" --skills off --no-progress "${agent[@]}" </dev/null 2>&1); then
      case "$h $(uname -m)" in "agy arm"*|"agy aarch64") out="$out
ap: (the agy kit is for linux/amd64 only)";; esac
      die "could not create the sandbox: $(tail -3 <<<"$out")"
    fi
    l_builder_done
    # Detached: otherwise sbx stops it about 30 s after the last command, whatever still runs in it.
    out=$(l_sbx run -d --name "$sb" </dev/null 2>&1) || die "could not start the sandbox: $(tail -3 <<<"$out")"
  fi
  l_exec "$sb" bash -c '! ssh-add -l >/dev/null 2>&1' || die "the sandbox can use this computer's ssh keys; not starting. Run: ap local setup"
  l_send "$id" "$tmp/in" || die "could not send the job to the sandbox"
  gh=$(origin_repo 2>/dev/null) || gh=""
  [[ "$h" == claude && -z "$where" ]] || need=(-e "APT_PACKAGES=jq procps")   # what run.sh needs, should the image lack it
  out=$(l_exec ${need[@]+"${need[@]}"} -e "JOB_ID=$id" -e "REPO=${gh:-local/none}" -e "BASE=local" -e "BRANCH=agent/$id" -e GIT_TERMINAL_PROMPT=0 \
    "$sb" bash "$L_SB_JOB/bootstrap.sh" 2>&1) || die "setting up the repository in the sandbox failed: $(tail -5 <<<"$out")"
  # Nothing leaves for GitHub from here, also when sbx has a GitHub secret of the user.
  if [[ -n "$gh" ]]; then l_exec "$sb" git -C /home/agent/workspace/repo remote set-url --push origin disabled-in-local-sandboxes
  else l_exec "$sb" git -C /home/agent/workspace/repo remote remove origin; fi || die "could not set the remote in the sandbox"
  l_exec "$sb" touch "$L_SB_JOB/ready" || die "the sandbox does not answer"
  # On record as running before the launch: if its answer gets lost the agent may be at work, and nothing is removed.
  # With the job's lock: another ap that looks in between would take it for a run that never started.
  [[ -z "$cap" ]] || m_book "$id" 1 "$cap" || die "not started"
  l_jlock "$id" || die "could not start the agent in the sandbox"
  l_set "$id" STATE running; L_NEW=""
  l_launch "$id" 1 "$O_KIND" || l_launched "$id" || { L_NEW=$id; die "could not start the agent in the sandbox"; }
  l_junlock "$id"
  echo "$id"
  { l_line "$id"
    if [[ -z "$where" ]]; then echo "local: runs on this computer and stops with it; get the result with: ap wait $id --timeout 540"
    else
      echo "cloud: $([[ "$type" == included ]] && echo "the included sandbox, no compute cost; ap delete frees it for the next job" || echo "costs money while its sandbox runs"). ap wait $id --timeout 540 gets the result and stops it; else it runs until its deadline ($(l_hm "$secs"))."
      out=$(c_sums) && echo "cloud: this month $(c_usd "${out% *}") spent, $(c_usd "${out#* }") reserved, budget $(c_usd "$(c_budget)") (ap cloud)"
    fi; } >&2
}

l_launched() {   # ID: no good answer to a launch; the agent may run all the same, so look. 1: it never started
  l_refresh "$1" || die "no answer from the sandbox of $1, and the agent may be running there; see: ap result $1"
  [[ "$(l_get "$1" REASON)" != "$L_NOT_STARTED" ]]
}

l_followup() {
  local id=$1 tmp n model effort limit kind h cap="" mid; shift
  l_opts followup "$@"; h=$(l_harness "$id"); l_check_agent "$h" "$O_MODEL" "$O_EFFORT"; l_init
  [[ -z "$L_CLOUD" ]] || { c_budget >/dev/null || exit 2; [[ -z "$O_LIMIT" ]] || c_check_limit "$O_LIMIT"; }
  l_lock; l_check_host; l_jlock "$id" || exit 1; l_refresh "$id" collect || exit 1
  case "$(l_get "$id" STATE)" in running|starting) die "$id is still running; wait for it first (local jobs have no followup queue)";; esac
  if [[ -n "$L_CLOUD" ]]; then ! c_open "$id" >/dev/null || die "sbx has not confirmed that the sandbox of $id stopped after its last run; try again later (ap cloud)"
  else l_exec "ap-$id" test -f "$L_SB_JOB/ready" || die "the sandbox of $id was never set up completely; delete it and start a new job"; fi
  tmp=$(mktemp -d); CLEAN_DIR=$tmp; mkdir "$tmp/in"; l_message "$tmp/msg.md"
  [[ "$O_KIND" == script || -n "$(l_get "$id" PROVIDER)" ]] || l_check_login "$h"
  l_room "$id" "$(l_get "$id" MEM)"
  n=$(( $(l_get "$id" RUNS) + 1 )); kind=$O_KIND
  model=${O_MODEL:-$(l_get "$id" MODEL)}; effort=${O_EFFORT:-$(l_get "$id" EFFORT)}; limit=${O_LIMIT:-$(l_get "$id" JOB_LIMIT)}   # one short run must not shorten all later ones
  mid=$model
  if [[ -n "$(l_get "$id" PROVIDER)" ]]; then
    mid=$(m_model "$model") || exit 2; model=${mid%%=*}; mid=$(cut -d= -f2 <<<"$mid")
    [[ "$kind" == script ]] || cap=$(m_cap) || exit 2
  fi
  # Vibe takes model and thinking level for a new conversation only.
  if [[ "$h" == vibe && "$(l_get "$id" TALKED)" == 1 && ! ( "$kind" == agent && $O_FRESH == 1 ) ]]; then
    if [[ "$model" != "$(l_get "$id" MODEL)" || "$effort" != "$(l_get "$id" EFFORT)" ]]; then
      model=$(l_get "$id" MODEL); effort=$(l_get "$id" EFFORT)
      echo "ap: note: a Vibe session keeps its model and effort ($model${effort:+/$effort}); yours are ignored. For a new conversation with them: --fresh" >&2
    fi
  fi
  if [[ "$kind" == agent ]]; then
    printf '\n\n---\n(agent-pool) This is run %s of this job, in the same sandbox. Before you finish, write a fresh %s/result.md for THIS run.\n' "$n" "$L_SB_JOB" >> "$tmp/msg.md"
    # claude and vibe get the time limit with their instructions on every run, these two only at the start.
    [[ "$h" != codex && "$h" != agy ]] || printf 'This run may take %s. Earlier time limits no longer apply.\n' "$(l_hm "$limit")" >> "$tmp/msg.md"
    if [[ $O_FRESH == 1 && -s "$L_JOBS/$id/result.$((n - 1)).md" ]]; then { printf '\nThe previous run'"'"'s result.md, for context:\n\n'; cat "$L_JOBS/$id/result.$((n - 1)).md"; } >> "$tmp/msg.md"; fi
  fi
  [[ "$h" == claude ]] || mid=$model
  l_run_files "$tmp/in" "$n" "$id" "$kind" "$limit" "$mid" "$effort" "$O_FRESH" "$tmp/msg.md" "$h"
  [[ -z "$cap" ]] || printf 'MAXCOST=%s\nPRICES=%s\n' "$cap" "$(m_prices)" >> "$tmp/in/runs/$n/opts"
  if [[ -n "$L_CLOUD" ]]; then
    c_wake "$id" $((limit + C_MARGIN)) || exit 2
    l_exec "ap-$id" test -f "$L_SB_JOB/ready" || die "the sandbox of $id was never set up completely; delete it and start a new job"
  else l_sbx run -d --name "ap-$id" </dev/null >/dev/null 2>&1 || die "could not start the sandbox of $id"; fi
  # A followup that did not get started before may have left files of the same run number.
  l_exec "ap-$id" rm -rf "$L_SB_JOB/runs/$n" && l_send "$id" "$tmp/in" || die "could not send the message to the sandbox"
  [[ -z "$cap" ]] || m_book "$id" "$n" "$cap" || die "not started"
  # Recorded before the launch: if ap is killed right after it, the run is still known.
  l_set "$id" STATE running RUNS "$n" KIND "$kind" MODEL "$model" EFFORT "$effort" LIMIT "$limit" REASON "" ${O_DESC:+DESC "$O_DESC"}
  [[ "$kind" == script ]] || l_set "$id" TALKED 1
  L_WOKE=""   # from here on the record says that it runs
  l_launch "$id" "$n" "$kind" || l_launched "$id" || die "could not start the agent in the sandbox"
  l_line "$id"
}

l_result() {
  local id=$1 n s v; n=$(l_get "$id" RUNS); shift
  if [[ "${1:-}" == --run ]]; then n=${2:-}; [[ "$n" =~ ^[0-9]+$ ]] || die "result: --run N"; fi
  l_refresh "$id" collect || true; s=$(l_get "$id" STATE)
  echo "job $id: $s | $([[ -n "$L_CLOUD" ]] && echo cloud || echo local) | runs $(l_get "$id" RUNS) | $(l_get "$id" DESC)"
  v=$(l_get "$id" REASON); [[ -z "$v" ]] || echo "reason: $v"
  case $s in running|starting) echo "still running"; return 0;; esac
  v=$(l_get "$id" USAGE); [[ -z "$v" ]] || echo "last run: $(l_what "$id") | $v | $(l_get "$id" SECS)s"
  if [[ "$(l_get "$id" COMMITS)" != 1 ]]; then echo "branch: no commits"
  elif [[ "$(l_get "$id" FETCHED)" == 1 ]]; then echo "branch: sandbox/agent/$id (in $(l_get "$id" REPO); review: git diff HEAD...sandbox/agent/$id)"
  else echo "branch: not in your repository yet; run inside it: ap fetch $id"; fi
  v=$(l_get "$id" DIRTY); [[ -z "$v" || "$v" == 0 ]] || echo "warning: $v uncommitted file(s) are only in the sandbox; ap followup $id can ask for a commit"
  if l_has_other "$id"; then echo "warning: $(l_get "$id" OTHER) commit(s) are on another branch in the sandbox and were NOT brought over; use ap followup $id to have them put on agent/$id"; fi
  echo; if [[ -s "$L_JOBS/$id/result.$n.md" ]]; then cat "$L_JOBS/$id/result.$n.md"; else echo "(no result.md from run $n; see: ap logs $id)"; fi
}
l_has_other() { local v; v=$(l_get "$1" OTHER); [[ -n "$v" && "$v" != 0 ]]; }
l_wait() {
  local id=$1 limit=0 t0=$SECONDS bad=0; shift
  while (($#)); do case $1 in --timeout) limit=${2:-}; [[ "$limit" =~ ^[0-9]+$ ]] || die "wait: --timeout SECS"; shift 2;; *) die "wait: unknown option $1";; esac; done
  local rc every=3; [[ -z "$L_CLOUD" ]] || every=10
  while :; do
    rc=0; l_refresh "$id" collect || rc=$?
    [[ $rc != 2 || -z "$L_CLOUD" ]] || exit 2   # a cloud sandbox that may not be started: trying again would not help
    if (( rc == 0 )); then bad=0; else bad=$((bad + 1)); (( bad < 5 )) || die "gave up: the sandbox of $id does not answer"; fi
    [[ -f "$L_JOBS/$id/meta" ]] || die "$id was deleted"
    case "$(l_get "$id" STATE)" in running|starting) ;; *) break;; esac
    if (( limit > 0 && SECONDS - t0 >= limit )); then echo "$id still running after ${limit}s"; return 124; fi
    sleep "${AGENT_POOL_LOCAL_POLL:-$every}"
  done
  l_result "$id"
  [[ "$(l_get "$id" STATE)" == "done" ]]
}
l_logs() {
  local id=$1 tail=40 n out; shift; n=$(l_get "$id" RUNS)
  while (($#)); do case $1 in --tail) tail=${2:-}; [[ "$tail" =~ ^[0-9]+$ ]] || die "logs: --tail N"; shift 2;; --run) n=${2:-}; [[ "$n" =~ ^[0-9]+$ ]] || die "logs: --run N"; shift 2;; *) die "logs: $1 is not available for local jobs";; esac; done
  l_jlock "$id" || exit 1   # its exec must not meet a sandbox another command has just stopped: it would start it
  l_refresh "$id" || true
  # Printed without the lock: a pager would hold it.
  if [[ -f "$L_JOBS/$id/log.$n.txt" ]]; then out=$(tail -n "$tail" "$L_JOBS/$id/log.$n.txt")
  elif [[ "$(l_get "$id" STATE)" != running ]]; then out="(no log of run $n)"
  elif [[ -n "$L_CLOUD" && "$(c_state "$id")" != running ]]; then out="(no log of run $n here yet: its sandbox is not running; ap result $id collects it)"
  else out=$(l_run "$id" log "$n" "$tail" | l_clean); fi
  l_junlock "$id"
  [[ -z "$out" ]] || printf '%s\n' "$out"
}
l_fetch() {
  local id=$1 b; b="sandbox/agent/$id"; l_jlock "$id" || exit 1; l_refresh "$id" collect || true
  # A running job: what it has committed so far.
  if [[ "$(l_get "$id" STATE)" == running ]]; then
    [[ -z "$L_CLOUD" || "$(c_state "$id")" == running ]] && l_pull "$id" || die "could not get the branch out of the sandbox"
  fi
  [[ -s "$L_JOBS/$id/branch.bundle" ]] || die "$id has no commits"
  l_fetch_into "$id" "$(l_gitdir)" || die "could not fetch it here; run it inside the repository the job was started from ($(l_get "$id" REPO))"
  l_set "$id" FETCHED 1; echo "fetched $b"
  git --no-pager log --oneline -n 20 "HEAD..$b" | l_clean; git --no-pager diff --stat "HEAD...$b" | l_clean | tail -15
}
l_stop() {
  local id=$1
  if [[ "$(l_get "$id" STATE)" == starting ]] && l_starter_alive "$id"; then die "$id is still being started; try again in a moment"; fi
  [[ "$L_HELD" == *" $id "* ]] || l_jlock "$id" || exit 1
  l_refresh "$id" collect || true
  if [[ "$(l_get "$id" STATE)" == running ]]; then
    # Collects what the run ended as: it may have finished on its own just before.
    { [[ -z "$L_CLOUD" || "$(c_state "$id")" == running ]] && l_run "$id" stop "$(l_get "$id" RUNS)" && l_refresh "$id" collect \
      && [[ "$(l_get "$id" STATE)" != running ]]; } || {
        # In the cloud, at least nothing must go on costing.
        [[ -z "$L_CLOUD" ]] || { ! c_stop "$id" || die "could not stop the run of $id; its cloud sandbox is stopped now. ap result $id collects what it left"; }
        die "could not stop $id"; }
    echo "$(l_get "$id" STATE) $id"
  else echo "$id is not running ($(l_get "$id" STATE))"; fi
}
l_delete() {
  local id=$1 branch=false force=false repo; shift
  while (($#)); do case $1 in --remote-branch) branch=true;; --force) force=true;; *) die "delete: unknown option $1";; esac; shift; done
  if ! $force && [[ "$(l_get "$id" STATE)" == starting ]] && l_starter_alive "$id"; then die "$id is still being started"; fi
  l_jlock "$id" || exit 1
  if ! $force; then
    # A collected cloud job: its record says it all, and its sandbox is not touched before it is removed.
    if [[ -z "$L_CLOUD" || "$(l_get "$id" STATE)" == running || "$(l_get "$id" STATE)" == starting ]]; then
      l_refresh "$id" collect || die "can't check $id for commits you don't have yet; --force deletes it anyway"
    fi
    [[ "$(l_get "$id" STATE)" != running ]] || l_stop "$id"
    [[ -n "$L_CLOUD" || "$(l_get "$id" VM)" == none || "$(l_vm_state "$id")" != missing ]] || die "sbx does not show the sandbox of $id (another storage folder? see: ap local). --force deletes the job's record anyway"
    ! l_has_other "$id" || die "$id has $(l_get "$id" OTHER) commit(s) on another branch, only in its sandbox. Have them put on agent/$id with ap followup, or --force"
    [[ "$(l_get "$id" COMMITS)" != 1 || "$(l_get "$id" FETCHED)" == 1 ]] || $branch || die "$id has commits that are not in your repository: 'ap fetch $id' first (or --force)"
  fi
  if [[ -n "$L_CLOUD" ]]; then
    c_remove "$id" || { $force && echo "ap: its sandbox may still exist: sbx --cloud rm --force ap-$id" >&2; } || die "not deleted; try again (--force drops the record anyway)"
  elif [[ "$(l_vm_state "$id")" != missing ]]; then l_rm "ap-$id" || die "could not remove the sandbox of $id"
  else l_rm_volumes "$(l_volumes "ap-$id")"; fi
  repo=$(l_get "$id" GITDIR)
  git --git-dir="$repo" update-ref -d "refs/agent-pool/local/$id" 2>/dev/null || true
  if $branch; then git --git-dir="$repo" update-ref -d "refs/remotes/sandbox/agent/$id" 2>/dev/null || true; fi
  rm -rf "${L_JOBS:?}/$id"; L_HELD=${L_HELD/" $id "/" "}; echo "deleted $id$($branch || echo " (a fetched branch sandbox/agent/$id stays; --remote-branch removes it too)")"
}
l_list() {
  local id any=false where head
  for where in "" cloud; do
    head="LOCAL JOBS (this computer)"; [[ -z "$where" ]] || head="CLOUD JOBS (Docker cloud sandboxes, started from this computer)"
    for id in $(l_ids); do
      [[ "$(l_get "$id" WHERE)" == "$where" ]] || continue
      [[ -z "$head" ]] || { any=true; l_init; echo "$head"; head=""; }
      l_refresh "$id" || true; echo "$(l_line "$id") | $(l_get "$id" LABEL) | $(l_get "$id" DESC)"
    done
  done
  $any || [[ "${1:-}" == quiet ]] || echo "(no local jobs)"
}

l_daemon_stop() {
  local n; n=$(l_sbx ls --json </dev/null | tr -d ' \r\n' | { grep -o '"status":"running"' || true; } | wc -l) || n=0
  # The kit builder is a helper nobody works in: it does not count, and is stopped.
  if l_running "$L_BUILDER"; then n=$((n - 1)); l_sbx stop "$L_BUILDER" >/dev/null 2>&1 </dev/null || true; fi
  (( n <= 0 )) || die "stop your running sandboxes first (sbx ls): the sbx service has to restart"
  l_sbx daemon stop >/dev/null 2>&1 </dev/null || true
}
l_setup() {
  local st=""; while (($#)); do case $1 in --storage) st=${2:?--storage DIR}; shift 2;; *) die "local setup: [--storage DIR]";; esac; done
  if [[ -n "$st" ]]; then
    mkdir -p "$st" && st=$(cd "$st" && pwd) || die "can't use the folder $st"
    if l_windows; then st=$(cygpath -w "$st"); [[ "${st,,}" != *'\appdata\'* ]] || die "choose a folder outside AppData (apps like Claude's see a private copy of it)"; fi
    local id; [[ "$st" == "$(l_conf STORAGE)" ]] || for id in $(l_ids); do [[ "$(l_get "$id" WHERE)" == cloud ]] || die "delete the local jobs first (ap local list): their sandboxes are in the old folder"; done
    l_conf_set STORAGE "$st"; unset SANDBOXES_STORAGE_ROOT
  fi
  l_init
  local out; out=$(l_sbx ls </dev/null 2>&1) || die "sbx does not work yet: $(tail -3 <<<"$out")"
  if ! l_same_storage; then
    l_daemon_stop; l_sbx ls >/dev/null 2>&1 </dev/null || die "sbx does not start with $SANDBOXES_STORAGE_ROOT"
    l_same_storage || die "sbx still uses another storage folder than $SANDBOXES_STORAGE_ROOT"
  fi
  if [[ "$(l_sbx settings get ssh.agentForwardingEnabled </dev/null | tr -d '\r')" != false ]]; then
    l_daemon_stop
    l_sbx settings set ssh.agentForwardingEnabled false >/dev/null </dev/null || die "could not turn off ssh key sharing"
    l_sbx daemon stop >/dev/null 2>&1 </dev/null || true
    echo "sandboxes can no longer use this computer's ssh keys (sbx setting ssh.agentForwardingEnabled)"
  fi
  # Only when no policy was chosen yet; an existing one stays.
  l_sbx policy ls </dev/null 2>/dev/null | grep -q 'local-policy' || { l_sbx policy init balanced >/dev/null 2>&1 </dev/null && echo "network policy: balanced (common developer hosts)"; } || true
  l_status
}
l_login() {
  local h=${1:-claude}
  case $h in claude) ;; codex|vibe|agy) l_login_other "$h"; return;; *) die "local login [claude|codex|vibe|agy]";; esac
  [[ -t 0 ]] || die "local login: run this in your own terminal (it asks for a token)"
  echo "Get a token for your Claude subscription in another terminal with: claude setup-token"
  command -v claude >/dev/null || echo "(claude is not on this shell's PATH; install Claude Code, or run its program by its full path)"
  local t; read -rsp "Paste it here (it is not shown): " t; echo; t=${t//[[:space:]]/}
  [[ "$t" =~ ^sk-ant-oat[A-Za-z0-9_-]+$ ]] || die "that is not a token from 'claude setup-token' (they start with sk-ant-oat)"
  mkdir -p "$L_HOME"; ( umask 077; printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$t" > "$L_CLAUDE_ENV.tmp" ); mv "$L_CLAUDE_ENV.tmp" "$L_CLAUDE_ENV"
  echo "stored in $L_CLAUDE_ENV"
}
# The other logins are sbx's own: ap runs its command (or prints it) and never sees the value.
l_login_other() {
  local h=$1 kit c=() shown tmp rc=0
  l_init
  case $h in
    codex) c=(secret set openai --oauth); shown="sbx secret set openai --oauth"
           echo "Codex: log in with your ChatGPT account (not an API key, which would bill the API).";;
    vibe) c=(secret set mistral); shown="sbx secret set mistral"
          echo "Vibe: you need a Vibe API key (https://chat.mistral.ai/code/extensions, Advanced). sbx asks for it.";;
    agy) kit=$(l_agy_kit) || exit 2
         c=(run --name ap-agy-login -e AGY_CLI_DISABLE_AUTO_UPDATE=true -e "SSH_CONNECTION=sandbox 0 sandbox 0" --kit "$kit" shell -- agy)
         shown="sbx run --name ap-agy-login -e AGY_CLI_DISABLE_AUTO_UPDATE=true -e \"SSH_CONNECTION=sandbox 0 sandbox 0\" --kit \"$kit\" shell -- agy"
         echo "agy: sbx starts a scratch sandbox. Allow the antigravity credential if it asks, open the printed Google URL,"
         echo "     approve, paste the localhost:36742 URL or code back, then leave agy (/exit).";;
  esac
  if [[ ! -t 0 || ! -t 1 ]]; then
    echo "In your own terminal, run:"
    echo "  $shown"
    [[ "$h" != agy ]] || printf '%s\n' "(in an empty folder, so that nothing of yours is shared with it; afterwards: sbx rm ap-agy-login)"
    echo "Then check with: ap local   (ap uses the sbx storage folder shown there: SANDBOXES_STORAGE_ROOT)"
    return 0
  fi
  echo "running: $shown"
  if [[ "$h" != agy ]]; then l_env "${c[@]}" || die "that did not work; run it yourself: $shown"; return 0; fi
  [[ "$(l_sbx settings get ssh.agentForwardingEnabled </dev/null | tr -d '\r')" == false ]] || die "sandboxes could use the ssh keys of this computer. Run first: ap local setup"
  local had=false; ! l_has_login antigravity || had=true
  l_rm ap-agy-login || true
  tmp=$(mktemp -d); CLEAN_DIR=$tmp
  l_builder_watch
  ( cd "$tmp" && l_env "${c[@]}" ) || rc=$?   # an empty folder: `sbx run` shares the current one
  l_rm ap-agy-login || true
  l_builder_done
  l_login_result "$had" "$rc" "$shown"
}
l_has_login() { local v; v=$(l_secrets) && l_global_secret "$v" "$1" >/dev/null; }   # SERVICE
# ap can only see that a login is stored, not whether it works or whether this run made it.
l_login_result() {   # HAD_ONE RC COMMAND
  l_has_login antigravity || die "no agy login was stored (sbx run ended with $2); try again, or run it yourself: $3"
  if ! $1; then echo "agy login stored"; return 0; fi
  (( $2 == 0 )) || die "sbx run failed ($2); the agy login stored before is unchanged, and ap can't tell whether it works. Try again, or run it yourself: $3"
  echo "an agy login is stored. There was one before, so ap can't tell whether this run renewed it; if jobs still fail
with 401: sbx secret rm antigravity, then: ap local login agy"
}
l_status() {
  l_init; local v
  echo "sbx: $(l_sbx version </dev/null 2>/dev/null | head -1 | tr -d '\r')"
  echo "storage: ${SANDBOXES_STORAGE_ROOT:-sbx default}$(l_same_storage || echo " (the sbx service runs with ANOTHER folder; run: ap local setup)")"
  v=$(l_sbx settings get ssh.agentForwardingEnabled </dev/null 2>/dev/null | tr -d '\r') || v="?"
  case $v in false) echo "ssh keys of this computer: not available in sandboxes";; *) echo "ssh keys of this computer: AVAILABLE in sandboxes; run: ap local setup";; esac
  if grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "$L_CLAUDE_ENV" 2>/dev/null; then echo "Claude login: stored"; else echo "Claude login: missing; in your own terminal, run: ap local login"; fi
  local h list known=true; list=$(l_secrets 2>/dev/null) || known=false
  for h in codex vibe agy; do
    if ! $known; then echo "$(l_title "$h") login: unknown (sbx can't list its secrets)"
    elif l_global_secret "$list" "$(l_service "$h")" >/dev/null; then echo "$(l_title "$h") login: stored"
    else echo "$(l_title "$h") login: missing; in your own terminal, run: ap local login $h"; fi
  done
  echo "limits: $(l_conf MAX_JOBS 1) job(s) at a time, default $(l_conf CPUS 2) cpu / $(l_conf MEM_GB 4) GB, model $(l_conf MODEL sonnet), run limit $(l_hm "$(l_conf LIMIT 10800)")"
  if [[ -z "$(l_conf CLOUD_BUDGET)" ]]; then echo "cloud sandboxes: off (docs/CLOUD.md)"; else echo "cloud sandboxes: on, budget \$$(l_conf CLOUD_BUDGET) a month; see: ap cloud"; fi
  l_list
}
l_cmd() {
  local sub=${1:-status}; shift || true
  case $sub in
    status) l_status;; setup) l_setup "$@";; login) l_login "$@";; list) l_list;; cloud) c_status "$@";;
    set) case "${1:-}" in CLOUD_PRICES|CLOUD_MODELS) set -- "$1" "${*:2}";; esac
         case "${1:-} ${2:-}" in
           MAX_JOBS\ [1-9]|CPUS\ [1-9]|CPUS\ [1-9][0-9]|MEM_GB\ [1-9]|MEM_GB\ [1-9][0-9]) ;;
           ALLOW_GITHUB\ yes|ALLOW_GITHUB\ no) ;;
           LIMIT\ *) [[ "$2" =~ ^[1-9][0-9]{0,5}$ ]] || die "local set LIMIT SECS";;
           MODEL\ *) [[ "$2" =~ $L_MODEL_RE ]] || die "local set MODEL NAME";;
           CODEX_MODEL\ *|VIBE_MODEL\ *|AGY_MODEL\ *) [[ -z "${2:-}" || ( "$2" =~ $L_MODEL_RE && "$2" != *'['* ) ]] || die "local set $1 NAME ('' for the default)";;
           VIBE_TEMPLATE\ *) [[ -z "${2:-}" || "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@-]*$ ]] || die "local set VIBE_TEMPLATE IMAGE ('' for the default)";;
           AGY_KIT\ *) [[ ! -d "${2:-}" ]] || set -- AGY_KIT "$(cd "$2" && pwd)";;
           CLOUD_BUDGET\ *) [[ -z "${2:-}" ]] || c_micro "$2" >/dev/null || die "local set CLOUD_BUDGET DOLLARS (such as 5 or 2.50; '' turns cloud sandboxes off)";;
           CLOUD_TYPE\ *) [[ -z "${2:-}" ]] || c_type_ok "$2" || die "local set CLOUD_TYPE micro|small|medium|large|xl|included";;
           CLOUD_LIMIT\ *) [[ -z "${2:-}" ]] || c_check_limit "$2";;
           CLOUD_MAX_JOBS\ [1-9]) ;;
           CLOUD_MODEL_BUDGET\ *) [[ -z "${2:-}" ]] || c_micro "$2" >/dev/null || die "local set CLOUD_MODEL_BUDGET DOLLARS (such as 5 or 2.50; '' turns Docker's hosted models off)";;
           CLOUD_MODEL_RUN\ *) [[ -z "${2:-}" ]] || { v=$(c_micro "$2") && (( v >= M_MIN )); } || die "local set CLOUD_MODEL_RUN DOLLARS (what one run may use, at least 0.05; '' for 1)";;
           CLOUD_MODELS\ *) local e; for e in ${2:-}; do m_model_ok "$e" || die "local set CLOUD_MODELS 'NAME=ID=INPUT/CACHED/OUTPUT ...', dollars per million tokens ('' for the built-in ones)"; done;;
           CLOUD_PRICES\ *) local p; for p in ${2:-}; do
               [[ "$p" == *=* ]] && c_type_ok "${p%%=*}" && c_micro "${p#*=}" >/dev/null || die "local set CLOUD_PRICES 'TYPE=DOLLARS_PER_HOUR ...' ('' for the built-in ones)"; done;;
           *) die "local set MAX_JOBS|CPUS|MEM_GB|LIMIT|MODEL|CODEX_MODEL|VIBE_MODEL|AGY_MODEL|VIBE_TEMPLATE|AGY_KIT|ALLOW_GITHUB|CLOUD_BUDGET|CLOUD_TYPE|CLOUD_LIMIT|CLOUD_MAX_JOBS|CLOUD_PRICES|CLOUD_MODEL_BUDGET|CLOUD_MODEL_RUN|CLOUD_MODELS VALUE (storage: ap local setup --storage DIR)";; esac
         l_conf_set "$1" "${2:-}"; echo "$1=${2:-}";;
    *) die "local: status | setup [--storage DIR] | login [claude|codex|vibe|agy] | list | cloud | set KEY VALUE";;
  esac
}
# ap COMMAND l-ID ...
l_job_cmd() {
  local c=$1 id=${2:-}; shift 2; l_need "$id"; l_init; l_mode "$(l_get "$id" WHERE)"
  case $c in
    wait) l_wait "$id" "$@";; result) l_result "$id" "$@";; logs) l_logs "$id" "$@";; fetch) l_fetch "$id";;
    followup) l_followup "$id" "$@";; stop) l_stop "$id";; delete) l_delete "$id" "$@";;
    status) l_refresh "$id" || true; cat "$L_JOBS/$id/meta";;
    *) die "$c is not available for local jobs";;
  esac
}

# shellcheck source=client/local/ap-cloud.sh
source "$(l_files)/ap-cloud.sh"
