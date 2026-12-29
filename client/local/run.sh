#!/usr/bin/env bash
# Runs INSIDE a local sandbox (ap start --local): starts, watches and stops the agent's runs there.
#   launch N | state N | stop N | log N [TAIL] | summary N | bundle BRANCH | _run N
# A run lives in ~/job/runs/N: opts (KEY=VALUE from ap), prompt.md, log.jsonl or out.txt, result.md.
# The agent of a job is HARNESS in opts: claude (also when it is not there), codex, vibe or agy.
set -uo pipefail
H=${SB_HOME:-/home/agent}; J=$H/job; REPO=$H/workspace/repo
cmd=${1:?}; n=${2:?}; d=$J/runs/$n
opt() { sed -n "s/^$1=//p" "$d/opts" | head -1; }
boot() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo none; }
put() { printf '%s\n' "$2" > "$d/$1.tmp" && mv "$d/$1.tmp" "$d/$1"; }
h=$(opt HARNESS 2>/dev/null); h=${h:-claude}
alive() { local p; p=$(cat "$d/pid" 2>/dev/null) || return 1; [[ "$p" =~ ^[0-9]+$ && "$(cat "$d/boot" 2>/dev/null)" == "$(boot)" ]] && kill -0 "$p" 2>/dev/null; }

# The one place that reads the agents' JSON streams (log.jsonl). Each line becomes objects with some of:
# session, log (readable), ok (did the turn succeed), error, usage {i, o, cw, cr, turns, cost}, started, outcome.
EVENTS='
  def one: tostring | gsub("\n"; " ") | .[0:200];
  def claude:
    {session: .session_id},
    if .type == "system" and .subtype == "init" then {log: "[init] model=\(.model)"}
    elif .type == "assistant" then (.message.content[]?
      | if .type == "text" then {log: .text}
        elif .type == "tool_use" then {log: ("[\(.name)] " + ((.input.command // .input.file_path // .input.pattern // .input.description // "") | one))}
        else empty end)
    elif .type == "result" then {ok: ((.is_error // false) | not),
      log: ("[result] \(.subtype) turns=\(.num_turns // "?")" + (if .is_error then " error: \(.result // "" | tostring | .[0:300])" else "" end)),
      usage: {i: (.usage.input_tokens // 0), o: (.usage.output_tokens // 0), cw: (.usage.cache_creation_input_tokens // 0),
              cr: (.usage.cache_read_input_tokens // 0), turns: (.num_turns // 0), cost: (.total_cost_usd // 0)}}
    else empty end;
  # codex: turn.completed has the conversation so far, not this turn (summary subtracts). An item of type error is a warning.
  def codex:
    def failed($tag): tostring | {ok: false, error: one, log: ("[\($tag)] error: " + .[0:300])};
    if .type == "thread.started" then {session: .thread_id, log: "[init] codex session=\(.thread_id)"}
    elif .type == "turn.started" then {started: true}
    elif .type == "item.completed" then (.item // {}
      | if .type == "agent_message" then {log: (.text // "" | tostring)}
        elif .type == "command_execution" then {log: ("[Bash] " + (.command // "" | one))}
        elif .type == "file_change" then {log: ("[Edit] " + ([.changes[]? | .path // empty] | join(", ") | one))}
        elif .type == "error" then {log: ("[warn] " + (.message // "" | one))}
        else empty end)
    elif .type == "turn.completed" then {ok: true, log: "[result] turn completed",
      usage: (.usage // {} | {i: ([0, (.input_tokens // 0) - (.cached_input_tokens // 0)] | max), o: (.output_tokens // 0),
              cw: (.cache_write_input_tokens // 0), cr: (.cached_input_tokens // 0), turns: 1})}
    elif .type == "turn.failed" then (.error.message? // .error // "turn failed") | failed("result")
    elif .type == "error" and (.message // "" | tostring | startswith("Reconnecting...") | not) then (.message // "error") | failed("stream")
    else empty end;
  # vibe: the stream says nothing about success or usage; vibe_end adds that from export.json.
  def vibe:
    if .type == "agent-pool.vibe-end" then
      ([.usage, .subagents[]?.usage] | map(objects)) as $u
      | ($u | map(.cached_input_tokens // 0) | add // 0) as $k
      | {ok: (.outcome == "finished" and .error == null), outcome: .outcome,
         error: (if .outcome == "finished" and .error == null then null else (.error.message? // .error // "vibe: \(.outcome)") | one end),
         log: ("[result] \(.outcome)" + (if .error then " error: \(.error.message? // .error | one)" else "" end)),
         usage: {i: ([0, ($u | map(.input_tokens // 0) | add // 0) - $k] | max), o: ($u | map(.output_tokens // 0) | add // 0),
                 cw: 0, cr: $k, turns: (.steps // 0)}}
    elif (.turnId // null) == null then empty
    # Any entry of a turn: the conversation was found. (A resume first finishes a turn that was cut off.)
    else {session: .sessionId, started: true},
      if .type == "message" and .role == "assistant" then {log: ([.content[]? | .text? | strings] | join("\n"))}
      elif .type == "effect" then {log: ("[tool] " + (.detail.display.message // .detail.input.command // .title // "" | one))}
      else empty end
    end;
  def agy:
    {session: (.conversation_id // .result.conversation_id // .step_update.conversation_id)},
    if .event == "init" then {log: "[init] agy"}
    elif .event == "step_update" then (.step_update
      | if .step_type == "agent_response" and (.text_delta // "") != "" then {log: .text_delta}
        elif .step_type == "tool" and .state != "ACTIVE" then {log: ("[\(.tool_name // "tool")] " + (.tool_info.parameters
          | if type == "object" then .command // .CommandLine // .TargetFile // .file_path // tostring else . // "" end | one))}
        elif .step_type == "error_message" and .state != "ACTIVE" then {log: ("[error] " + (.error_message // .message // "model request failed" | one))}
        else empty end)
    elif .event == "result" then (.result // {}
      # A turn whose actions were all refused and that answered nothing did not do its work.
      | (((.denied_actions // []) | length) > 0 and (.response // "") == "") as $denied
      | (if .status != "SUCCESS" then .error // .status // "failed" elif $denied then "permission denied" else null end) as $err
      | {ok: ($err == null), error: (if $err then $err | one else null end),
         log: ("[result] \(.status)" + (if $err then " error: \($err | one)" else "" end)),
         usage: {i: (.usage.input_tokens // 0), o: (.usage.output_tokens // 0), cw: 0, cr: (.usage.cache_read_tokens // 0), turns: (.num_turns // 0)}})
    else empty end;'
events() {   # KEY: its values in this run's log, one per line
  [[ -f "$d/log.jsonl" ]] || return 0
  jq -crR --arg h "$h" --arg k "$1" "$EVENTS"'
    fromjson? | objects | (if $h == "codex" then codex elif $h == "vibe" then vibe elif $h == "agy" then agy else claude end)
    | select(.[$k] != null) | .[$k]' "$d/log.jsonl" 2>/dev/null
}
succeeded() {   # claude: the last result counts. The others: something says it worked and nothing says it failed.
  local v; v=$(events ok)
  [[ "$h" != claude ]] || v=$(tail -n 1 <<<"$v")
  [[ -n "$v" ]] && ! grep -qvx true <<<"$v"
}

# Docker's hosted models: what a run used, in millionths of a dollar, by the prices ap sent (PRICES in opts; a model
# without one counts as the dearest). total: the final report, which covers the whole conversation so far; live: the
# messages so far, whose output counts are too low, so the text is measured as well.
hosted_cost() {   # total|live [PRICES]
  [[ -s "$d/log.jsonl" ]] || return 0
  jq -nrR --arg p "${2:-$(opt PRICES)}" --arg how "$1" '
    ($p | split(" ") | map(select(. != "") | split("=") | {key: .[0], value: (.[1] | split("/") | map(tonumber))}) | from_entries) as $t
    | ([$t[]] | transpose | map(max)) as $top
    | def cost($m; $i; $c; $o): ($t[$m | sub("\\[1m\\]$"; "")] // $top) as $x | $i * $x[0] + $c * $x[1] + $o * $x[2];
    [inputs | fromjson? | objects] as $l
    | if $how == "total" then
        # (refused at the first request: a report without any model or token)
        ($l | map(select(.type == "result" and (.modelUsage | type) == "object" and ((.modelUsage | length) > 0
          or ((.usage | type) == "object" and ([.usage | .input_tokens, .output_tokens, .cache_read_input_tokens, .cache_creation_input_tokens | . // 0] | add) == 0
            and ([$l[] | select(.type == "assistant") | .message.usage // {} | (.input_tokens // 0) + (.output_tokens // 0)] | add // 0) == 0)))) | last) // empty
        | [.modelUsage | to_entries[] | .key as $k | .value | cost($k; (.inputTokens // 0) + (.cacheCreationInputTokens // 0); .cacheReadInputTokens // 0; .outputTokens // 0)]
      else [$l | map(select(.type == "assistant") | .message) | group_by(.id)[]
        | (map(.content[]? | (.text // .thinking // (.input | tojson)) | length) | add // 0) as $n
        | (last.model // "") as $m | (last.usage // {})
        | cost($m; (.input_tokens // 0) + (.cache_creation_input_tokens // 0); .cache_read_input_tokens // 0; [.output_tokens // 0, $n / 3] | max)]
      end | add // 0 | ceil' "$d/log.jsonl" 2>/dev/null
}
# One function per agent: its command line (into a) and the file it reads on stdin (into feed).
# $1: the session to resume, or "" for a new conversation; $2: the seconds it may take.
cmd_claude() {
  a=(claude --dangerously-skip-permissions -p --output-format stream-json --verbose --disallowedTools Agent
     --append-system-prompt "$(cat "$d/instructions.md")")
  [[ -z "$m" ]] || a+=(--model "$m")
  [[ -z "$e" ]] || a+=(--effort "$e")
  [[ -z "$1" ]] || a+=(--resume "$1")
}
# With --fresh, ap has put the previous result into the message itself.
previous() {
  local f=$J/runs/$((n - 1))/result.md
  [[ "$(opt FRESH)" == 1 || ! -s "$f" ]] || { printf '\n\nThe previous run'"'"'s result.md, for context:\n\n'; cat "$f"; }
}
# codex and agy have no system prompt of ours: a new conversation gets the instructions in front.
first_prompt() { feed=$d/feed.md; { cat "$d/instructions.md"; printf '\n\n---\n\n'; cat "$d/prompt.md"; previous; } > "$feed"; }
cmd_codex() {   # every flag before `resume`
  a=(codex exec --json --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check -C "$REPO" -c check_for_update_on_startup=false)
  [[ -z "$m" ]] || a+=(-m "$m")
  [[ -z "$e" ]] || a+=(-c "model_reasoning_effort=$e")
  if [[ -n "$1" ]]; then a+=(resume "$1"); else first_prompt; fi
  a+=(-)
}
cmd_agy() {
  export AGY_CLI_DISABLE_AUTO_UPDATE=true SSH_CONNECTION="sandbox 0 sandbox 0"
  a=(agy --dangerously-skip-permissions --input-format stream-json --output-format stream-json --mode accept-edits)
  [[ -z "$m" ]] || a+=(--model "$m")
  if [[ -n "$e" ]]; then
    if [[ "$(agy --help </dev/null 2>&1)" == *--effort* ]]; then a+=(--effort "$e")
    else echo "agent-pool: this agy has no --effort option; running without effort $e" >>"$d/err.txt"; fi
  fi
  if [[ -n "$1" ]]; then a+=(--conversation "$1"); else first_prompt; fi
  jq -cn --rawfile c "$feed" '{event: "user", message: {content: $c}}' > "$d/feed.jsonl" || return 1
  feed=$d/feed.jsonl
}
vibe_config() {   # MODEL (ap allows no quote or backslash in it)
  local w seen=" "
  cat <<TOML
# Written by agent-pool before every run.
active_model = "$1"
default_agent = "auto-approve"
enable_telemetry = false
enable_update_checks = false
enable_notifications = false
enable_connectors = false
enable_model_catalog = false
enable_pr_monitoring = false
enable_file_autocomplete = false
file_watcher_for_autocomplete = false
include_project_context = true

[experiments]
enable = false

[session_logging]
enabled = true
generate_titles = false

[[providers]]
name = "mistral"
api_base = "https://api.mistral.ai/v1"
api_key_env_var = "MISTRAL_API_KEY"
backend = "mistral"
TOML
  for w in "$1" mistral-5-flash mistral-5-nano; do
    [[ -n "$w" && "$seen" != *" $w "* ]] || continue
    seen+="$w "
    printf '\n[[models]]\nname = "%s"\nprovider = "mistral"\nalias = "%s"\n' "$w" "$w"
  done
}
cmd_vibe() {
  local vh=${VIBE_HOME:-$HOME/.vibe} sid t
  export PATH="$HOME/.local/bin:$PATH" MISTRAL_API_KEY=proxy-managed   # the real key is added by sbx's proxy
  mkdir -p "$vh" && vibe_config "$m" > "$vh/config.toml" \
    && { printf '# agent-pool job instructions (rewritten before every run)\n\n'
         printf 'This job runs headless: nobody can answer a question. Everything below is a binding part of the task.\n\n'
         cat "$d/instructions.md"; } > "$vh/AGENTS.md" \
    || { echo "agent-pool: could not write Vibe's config" >>"$d/err.txt"; return 1; }
  # Vibe's own deadline, a little before ours: it then stops cleanly and writes its export.
  t=$(( $2 >= 40 ? $2 - 15 : $2 - 5 )); (( t >= 1 )) || t=1
  a=(vibe -p --output streaming --trust --workdir "$REPO" --agent auto-approve --time-limit "$t" --output-dir "$d/export")
  if [[ -n "$1" ]]; then a+=(--resume "$1"); return 0; fi   # a session keeps its model and thinking level
  sid=$(cat /proc/sys/kernel/random/uuid) && printf '%s\n' "$sid" > "$J/session"   # ours: kept even if the run is killed early
  a+=(--session-id "$sid")
  [[ -z "$m" ]] || a+=(--model "$m")
  [[ -z "$e" ]] || a+=(--thinking "$e")
  feed=$d/feed.md
  { cat "$d/prompt.md"; previous
    printf '\n\n---\n(agent-pool) Your job instructions (result.md, commit rules, time limit) are in the "User instructions" part of your system prompt: follow them.\n'; } > "$feed"
}
turn() {   # SESSION SECONDS: one call of the agent
  local a feed=$d/prompt.md
  : > "$d/log.jsonl"; rm -rf "$d/export"
  "cmd_$h" "$1" "$2" || return 1
  local cap p c; cap=$(opt MAXCOST)
  if [[ -z "$cap" ]]; then timeout --kill-after=30 "$2" "${a[@]}" <"$feed" >"$d/log.jsonl" 2>>"$d/err.txt"; return; fi
  timeout --kill-after=30 "$2" "${a[@]}" <"$feed" >"$d/log.jsonl" 2>>"$d/err.txt" & p=$!
  while kill -0 "$p" 2>/dev/null; do
    sleep "${AP_COST_POLL:-3}"; c=$(hosted_cost live)
    kill -0 "$p" 2>/dev/null || break   # it ended by itself
    [[ "$c" =~ ^[0-9]+$ ]] && (( c >= cap )) || continue
    echo 1 > "$d/costcap"; echo "agent-pool: this run reached its cap for the model's cost" >>"$d/err.txt"
    kill -TERM "$p"; break   # (timeout passes it on, and kills after 30 s)
  done
  wait "$p"
}
# What a vibe run did and used, from the export.json it wrote, as one more line of the log.
vibe_end() {
  [[ "$h" == vibe && -s "$d/export/export.json" ]] || return 0
  { echo; jq -c '{type: "agent-pool.vibe-end", outcome, error, usage, steps, subagents: [.subagents[]? | {usage}]}' "$d/export/export.json"; } \
    >>"$d/log.jsonl" 2>>"$d/err.txt"
  rm -rf "$d/export"
}

# End the run from outside: the whole session, as timeout puts the agent in a process group of its own.
halt() {   # STATE
  local p; p=$(cat "$d/pid"); put state "$1"
  pkill -TERM -s "$p"
  for _ in $(seq 20); do pgrep -s "$p" >/dev/null || break; sleep 0.25; done
  pkill -KILL -s "$p"
  finish; put state "$1"
}
overdue() { [[ "$(opt WALL)" == 1 ]] && (( $(date +%s) - $(cat "$d/started") > $(opt LIMIT) + 45 )); }

# What every end of a run needs, however it ended: the conversation for the next run, its result, uncommitted files.
finish() {
  local s
  vibe_end
  s=$(events session | tail -n 1)
  [[ -z "$s" ]] || printf '%s\n' "$s" > "$J/session"
  [[ ! -f "$J/result.md" ]] || cp "$J/result.md" "$d/result.md"
  git -C "$REPO" status --porcelain 2>/dev/null | wc -l | tr -d ' ' > "$d/dirty"
  put finished "$(date +%s)"
}

case $cmd in
  launch)
    [[ ! -e "$d/state" ]] || { echo "run $n was already started" >&2; exit 1; }
    [[ "$(opt KIND)" == script ]] || command -v jq >/dev/null || { echo "this sandbox image has no jq" >&2; exit 1; }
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
      m=$(opt MODEL); e=$(opt EFFORT); : > "$d/err.txt"
      s=$(cat "$J/session" 2>/dev/null) || s=""
      if [[ "$(opt FRESH)" == 1 ]]; then s=""; [[ "$h" == claude ]] || rm -f "$J/session"; fi
      turn "$s" "$limit" || rc=$?
      # codex and vibe: a conversation that can't be resumed (not one turn started) is replaced by a new one.
      if [[ -n "$s" && $rc != 0 && $rc != 124 && $rc != 137 && ( "$h" == codex || "$h" == vibe ) && -z "$(events started)" ]]; then
        echo "agent-pool: could not resume the conversation $s; starting a new one with the previous result.md" >>"$d/err.txt"
        rc=0; t=$(( limit - $(date +%s) + $(cat "$d/started") )); (( t > 0 )) || t=1
        turn "" "$t" || rc=$?
      fi
      vibe_end
      case "$(events outcome | tail -n 1)" in deadline|terminated) rc=124;; esac
      # No result, or one that reports an error: not done, whatever the exit code says.
      [[ $rc != 0 ]] || succeeded || rc=1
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
    elif [[ "$s" == running ]] && overdue; then   # a cloud sandbox was suspended: timeout did not count that
      halt timed_out; s=timed_out
    fi
    echo "$s";;
  stop)
    if alive; then halt stopped; fi; true;;
  log)
    if [[ -f "$d/out.txt" ]]; then cat "$d/out.txt"
    elif [[ -f "$d/log.jsonl" ]]; then
      events log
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
    cost=""
    if [[ -n "$(opt PRICES)" ]]; then
      [[ ! -e "$d/costcap" ]] || echo "COSTCAP=1"
      p=$(opt PRICES); cost=$(hosted_cost total "$p")
      if [[ -n "$cost" ]]; then   # minus what this conversation had used before, all at today's prices
        s=$(events session | tail -n 1); b=0
        for ((i = n - 1; i > 0; i--)); do
          [[ -n "$s" && "$(d=$J/runs/$i; events session | tail -n 1)" == "$s" ]] || continue
          v=$(d=$J/runs/$i; hosted_cost total "$p")
          if [[ "$v" =~ ^[1-9][0-9]*$ ]]; then b=$((b + v)); break; fi   # (covers the runs before it)
          v=$(d=$J/runs/$i; hosted_cost live "$p"); [[ ! "$v" =~ ^[0-9]+$ ]] || b=$((b + v))   # it had no report
        done
        (( cost < b )) || cost=$((cost - b))
        echo "SPENT=$cost"
      elif [[ -f "$d/opts" && ! -e "$d/started" && ! -e "$d/log.jsonl" ]]; then echo "SPENT=0"   # never started
      else   # no report: the cap counts, or what is known to be more
        cost=$(hosted_cost live "$p"); [[ ! "$cost" =~ ^[0-9]+$ ]] || (( cost <= $(opt MAXCOST) )) || echo "SPENT=$cost"
      fi
    fi
    [[ "$h" == claude ]] || echo "ERROR=$(events error | tail -n 1)"
    u=$(events usage | tail -n 1)
    if [[ "$h" == codex && -n "$u" ]]; then   # minus what an earlier run of this conversation had reached
      s=$(events session | tail -n 1); b=""
      for ((i = n - 1; i > 0 && ${#b} == 0; i--)); do
        [[ "$(d=$J/runs/$i; events session | tail -n 1)" != "$s" ]] || b=$(d=$J/runs/$i; events usage | tail -n 1)
      done
      u=$(jq -c --argjson b "${b:-null}" 'if $b and .i >= $b.i and .o >= $b.o and .cr >= $b.cr
        then .i -= $b.i | .o -= $b.o | .cr -= $b.cr | .cw = ([0, .cw - $b.cw] | max) else . end' <<<"$u")
    fi
    # (Claude Code knows no prices of hosted models: its own figure is far off)
    [[ -z "$(opt PRICES)" || -z "$u" ]] || u=$(jq -c --argjson c "${cost:-0}" '.cost = $c / 1000000' <<<"$u")
    [[ -z "$u" ]] || jq -r '"USAGE=in \(.i) out \(.o)" + (if .cost == null then " cache-r \(.cr) | turns \(.turns)"
      else " cache-w \(.cw) cache-r \(.cr) | turns \(.turns) | $\(if .cost < 0.1 then .cost * 10000 | round / 10000 else .cost * 100 | round / 100 end)" end)' <<<"$u";;
  bundle)   # N = branch: its commits since the state ap sent, as a git bundle on stdout (nothing if none)
    cd "$REPO" || exit 1
    git rev-parse -q --verify "refs/heads/$n" >/dev/null || exit 0
    [[ "$(git rev-list --count "refs/agent-pool/base..refs/heads/$n")" != 0 ]] || exit 0
    git bundle create -q - "refs/agent-pool/base..refs/heads/$n";;
  *) echo "run.sh: unknown command $cmd" >&2; exit 2;;
esac
