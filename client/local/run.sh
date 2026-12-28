#!/usr/bin/env bash
# Runs INSIDE a local sandbox (ap start --local): starts, watches and stops the agent's runs there.
#   launch N | state N | stop N | log N [TAIL] | summary N | bundle BRANCH | _run N
# A run lives in ~/job/runs/N: opts (KEY=VALUE from ap), prompt.md, log.jsonl or out.txt, result.md.
set -uo pipefail
H=${SB_HOME:-/home/agent}; J=$H/job; REPO=$H/workspace/repo
cmd=${1:?}; n=${2:?}; d=$J/runs/$n
opt() { sed -n "s/^$1=//p" "$d/opts" | head -1; }
boot() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo none; }
put() { printf '%s\n' "$2" > "$d/$1.tmp" && mv "$d/$1.tmp" "$d/$1"; }
alive() { local p; p=$(cat "$d/pid" 2>/dev/null) || return 1; [[ "$p" =~ ^[0-9]+$ && "$(cat "$d/boot" 2>/dev/null)" == "$(boot)" ]] && kill -0 "$p" 2>/dev/null; }

# What every end of a run needs, however it ended: the conversation for the next run, its result, uncommitted files.
finish() {
  local s
  s=$(jq -rR 'fromjson? | objects | .session_id // empty' "$d/log.jsonl" 2>/dev/null | tail -1)
  [[ -z "$s" ]] || printf '%s\n' "$s" > "$J/session"
  [[ ! -f "$J/result.md" ]] || cp "$J/result.md" "$d/result.md"
  git -C "$REPO" status --porcelain 2>/dev/null | wc -l | tr -d ' ' > "$d/dirty"
  put finished "$(date +%s)"
}

case $cmd in
  launch)
    [[ ! -e "$d/state" ]] || { echo "run $n was already started" >&2; exit 1; }
    rm -f "$J/result.md"; put boot "$(boot)"; put started "$(date +%s)"
    setsid nohup bash "$0" _run "$n" </dev/null >"$d/runner.log" 2>&1 &
    put pid "$!"; put state running;;
  _run)
    # Wait until launch has written the state, so that a quick run cannot be overwritten by it.
    for _ in $(seq 100); do [[ -e "$d/state" ]] && break; sleep 0.1; done
    cd "$REPO" || { put state failed; exit 1; }
    limit=$(opt LIMIT); rc=0
    if [[ "$(opt KIND)" == script ]]; then
      timeout --kill-after=15 "$limit" bash -lc "$(cat "$d/prompt.md")" >"$d/out.txt" 2>&1 || rc=$?
      { echo "## Script step"; echo; echo '```'; tail -c 6000 "$d/out.txt"; echo '```'; echo; echo "Exit code: $rc"; } > "$J/result.md"
    else
      a=(claude --dangerously-skip-permissions -p --output-format stream-json --verbose --disallowedTools Agent
         --append-system-prompt "$(cat "$d/instructions.md")")
      m=$(opt MODEL); [[ -z "$m" ]] || a+=(--model "$m")
      e=$(opt EFFORT); [[ -z "$e" ]] || a+=(--effort "$e")
      s=$(cat "$J/session" 2>/dev/null) || s=""
      [[ -z "$s" || "$(opt FRESH)" == 1 ]] || a+=(--resume "$s")
      timeout --kill-after=30 "$limit" "${a[@]}" <"$d/prompt.md" >"$d/log.jsonl" 2>"$d/err.txt" || rc=$?
      if [[ $rc == 0 ]]; then
        # No result event, or one that reports an error: not done, whatever the exit code says.
        ok=$(jq -rR 'fromjson? | objects | select(.type == "result") | (.is_error // false) | not' "$d/log.jsonl" | tail -1)
        [[ "$ok" == true ]] || rc=1
      fi
    fi
    put exit "$rc"; finish
    # 137 is also what a run killed for lack of memory ends with: a timeout only when the time was up.
    if [[ $rc == 137 ]] && (( $(cat "$d/finished") - $(cat "$d/started") < limit )); then rc=1; fi
    case $rc in 0) put state "done";; 124|137) put state timed_out;; *) put state failed;; esac;;
  state)
    s=$(cat "$d/state" 2>/dev/null) || s=missing
    if [[ "$s" == running ]] && ! alive; then
      sleep 0.3; s=$(cat "$d/state")   # it may have ended just now
      [[ "$s" != running ]] || { finish; s=interrupted; put state "$s"; }
    fi
    echo "$s";;
  stop)
    if alive; then
      p=$(cat "$d/pid"); put state stopped
      # The whole session: timeout puts the agent in a process group of its own.
      pkill -TERM -s "$p"
      for _ in $(seq 20); do pgrep -s "$p" >/dev/null || break; sleep 0.25; done
      pkill -KILL -s "$p"
      finish; put state stopped
    fi; true;;
  log)
    if [[ -f "$d/out.txt" ]]; then cat "$d/out.txt"
    elif [[ -f "$d/log.jsonl" ]]; then
      jq -rR 'fromjson? | objects
        | if .type == "system" and .subtype == "init" then "[init] model=\(.model)"
          elif .type == "assistant" then (.message.content[]?
            | if .type == "text" then .text
              elif .type == "tool_use" then "[\(.name)] " + ((.input.command // .input.file_path // .input.pattern // .input.description // "") | tostring | gsub("\n"; " ") | .[0:200])
              else empty end)
          elif .type == "result" then "[result] \(.subtype) turns=\(.num_turns // "?")" + (if .is_error then " error: \(.result // "" | tostring | .[0:300])" else "" end)
          else empty end' "$d/log.jsonl"
      [[ ! -s "$d/err.txt" ]] || { echo "[stderr]"; tail -20 "$d/err.txt"; }
    fi | tail -n "${3:-40}";;
  summary)   # KEY=VALUE lines for ap ($3: the job's branch)
    # Commits the job's branch doesn't have: made on another branch or a detached HEAD. ap doesn't fetch those.
    own=$(git -C "$REPO" rev-parse -q --verify "refs/heads/${3:-}" 2>/dev/null) || own=""   # it may have been renamed
    # REPO=gone: the agent removed or replaced the repository; there is nothing ap could bring over.
    git -C "$REPO" rev-parse -q --verify refs/agent-pool/base >/dev/null 2>&1 || echo "REPO=gone"
    other=$(git -C "$REPO" rev-list --count HEAD --branches --not refs/agent-pool/base ${own:+"$own"} --remotes 2>/dev/null) || other=unknown
    echo "OTHER=$other"
    echo "EXIT=$(cat "$d/exit" 2>/dev/null)"; echo "DIRTY=$(cat "$d/dirty" 2>/dev/null)"
    a=$(cat "$d/started" 2>/dev/null); b=$(cat "$d/finished" 2>/dev/null); [[ -z "$a" || -z "$b" ]] || echo "SECS=$((b - a))"
    [[ ! -f "$d/log.jsonl" ]] || jq -rR 'fromjson? | objects | select(.type == "result")
      | "USAGE=in \(.usage.input_tokens // 0) out \(.usage.output_tokens // 0) cache-w \(.usage.cache_creation_input_tokens // 0) cache-r \(.usage.cache_read_input_tokens // 0) | turns \(.num_turns // 0) | $\((.total_cost_usd // 0) * 100 | round / 100)"' "$d/log.jsonl" | tail -1;;
  bundle)   # N = branch: its commits since the state ap sent, as a git bundle on stdout (nothing if none)
    cd "$REPO" || exit 1
    git rev-parse -q --verify "refs/heads/$n" >/dev/null || exit 0
    [[ "$(git rev-list --count "refs/agent-pool/base..refs/heads/$n")" != 0 ]] || exit 0
    git bundle create -q - "refs/agent-pool/base..refs/heads/$n";;
  *) echo "run.sh: unknown command $cmd" >&2; exit 2;;
esac
