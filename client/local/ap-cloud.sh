# shellcheck shell=bash
# ap start --cloud: the same jobs in Docker's cloud sandboxes (docs/CLOUD.md). Sourced by ap-local.sh.
# Cloud sandboxes cost money and keep running when the credit is used up. So:
#  - off until CLOUD_BUDGET (dollars a month) is set;
#  - no sandbox is made or started before its worst case is in the ledger and within the budget;
#  - every sandbox has a deadline (ttl) that is not further away than what is booked for it;
#  - a booking ends only when sbx confirms that the sandbox is stopped or gone;
#  - `sbx exec` only with an open booking (l_sbx): on a stopped sandbox it would start it, and billing;
#  - an answer of sbx that can't be read means "unknown": never stopped, gone or free.
#
# local.conf: CLOUD_BUDGET (none: off), CLOUD_TYPE (small), CLOUD_LIMIT (seconds, 3600), CLOUD_MAX_JOBS (1), CLOUD_PRICES

C_LEDGER=$L_HOME/cloud.ledger   # a line per started period: ID TYPE PRICE START SECONDS END|-
C_MARGIN=900       # deadline = run limit + this: the setup before a run, collecting after it
C_SKEW=120         # how far this computer's clock may be off
C_GUARD=240        # no exec this close to the end of a booking: the sandbox could stop first, and exec restart it
C_COLLECT=600      # booked for a start that only collects a result
C_MAX_LIMIT=21600
# Dollars per hour. CLOUD_PRICES overrides single ones: "small=0.15 xl=1.20"
C_PRICES="micro=0.07 small=0.14 medium=0.28 large=0.56 xl=1.12 included=0"
C_LOCKED=""

c_type_ok() { case $1 in micro|small|medium|large|xl|included) return 0;; esac; return 1; }
c_check_limit() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= C_MAX_LIMIT )) || die "cloud sandboxes: the run limit is at most $(l_hm $C_MAX_LIMIT) (got $1 s)"; }

# --- money, in millionths of a dollar ---
c_micro() {   # DOLLARS
  [[ "$1" =~ ^([0-9]{1,6})(\.([0-9]{1,6}))?$ ]] || return 1
  local f="${BASH_REMATCH[3]}000000"; echo $(( 10#${BASH_REMATCH[1]} * 1000000 + 10#${f:0:6} ))
}
c_usd() { local c=$(( ($1 + 9999) / 10000 )); printf '$%d.%02d\n' $((c / 100)) $((c % 100)); }
c_cost() { echo $(( ($1 * $2 + 3599) / 3600 )); }   # PRICE_PER_HOUR SECONDS
c_price() {   # TYPE: per hour
  local p v=""
  for p in $C_PRICES $(l_conf CLOUD_PRICES); do [[ "$p" != "$1="* ]] || v=${p#*=}; done
  c_micro "$v"
}
c_budget() {
  local v; v=$(l_conf CLOUD_BUDGET)
  [[ -n "$v" ]] || { echo "ap: cloud sandboxes are off: they cost money, and Docker goes on billing when your credit is used up.
ap: To turn them on, set what ap may spend a month, in dollars: ap local set CLOUD_BUDGET 5   (docs/CLOUD.md)" >&2; return 1; }
  c_micro "$v" || { echo "ap: CLOUD_BUDGET in $L_CONF is not an amount: $v" >&2; return 1; }
}

# --- time (no `date -d`: macOS has none) ---
c_now() { date +%s; }
c_epoch() {   # Y M D h m s (UTC)
  local y=$((10#$1)) m=$((10#$2)) d=$((10#$3)) yoe doy
  (( m > 2 )) || y=$((y - 1))
  yoe=$((y % 400)); doy=$(( (153 * ((m + 9) % 12) + 2) / 5 + d - 1 ))
  echo $(( (y / 400 * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468) * 86400 + 10#$4 * 3600 + 10#$5 * 60 + 10#$6 ))
}
c_time() {   # RFC 3339 -> seconds since 1970
  local re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|([+-])([0-9]{2}):?([0-9]{2}))$' t o
  [[ "$1" =~ $re ]] || return 1
  t=$(c_epoch "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[5]}" "${BASH_REMATCH[6]}")
  if [[ -n "${BASH_REMATCH[9]}" ]]; then
    o=$(( 10#${BASH_REMATCH[10]} * 3600 + 10#${BASH_REMATCH[11]} * 60 ))
    if [[ "${BASH_REMATCH[9]}" == + ]]; then t=$((t - o)); else t=$((t + o)); fi
  fi
  echo "$t"
}

# --- the ledger ---
c_lock() {
  mkdir -p "$L_HOME"
  local i; for ((i = 0; i < 100; i++)); do
    if l_take "$C_LEDGER.lock"; then C_LOCKED=1; return 0; fi
    sleep 0.1
  done
  echo "ap: the cloud ledger is locked (if no other ap is running: remove $C_LEDGER.lock and .lock.steal)" >&2; return 1
}
c_unlock() { rm -f "$C_LEDGER.lock"; C_LOCKED=""; }
# Prints "SPENT RESERVED" of this month (UTC). A period counts in full in each month it can reach into.
# With ID, its open period is left out. Fails if the ledger is not as ap writes it: then nothing can be counted.
c_sums() {
  local skip=${1:-} id type price start secs end y m m0 now s cost spent=0 res=0 rc=0 out=""
  local re='^l-[0-9]{8}-[0-9]{6}-[0-9a-f]{4} [a-z]+ [0-9]+ [0-9]+ [0-9]+ (-|[0-9]+)$'
  if [[ -e "$C_LEDGER" ]]; then
    grep -qvE "$re" "$C_LEDGER" || rc=$?
    [[ $rc == 1 || ! -s "$C_LEDGER" ]] && out=$(cat "$C_LEDGER") || { echo "ap: $C_LEDGER is damaged or unreadable; no cloud sandbox is started until it is repaired" >&2; return 1; }
  fi
  read -r y m <<<"$(date -u '+%Y %m')"; m0=$(c_epoch "$y" "$m" 1 0 0 0); now=$(c_now)
  while read -r id type price start secs end; do
    [[ -n "$id" && ! ( "$id" == "$skip" && "$end" == - ) ]] || continue
    s=$secs; [[ "$end" == - ]] || (( end - start >= s )) || s=$(( end > start ? end - start : 0 ))
    (( start + s >= m0 )) || continue
    cost=$(c_cost "$price" "$s")
    # An open period whose deadline has certainly passed counts as spent, in full.
    if [[ "$end" == - ]] && (( now < start + secs )); then res=$((res + cost)); else spent=$((spent + cost)); fi
  done <<<"$out"
  echo "$spent $res"
}
c_open() {   # ID: "START SECONDS" of its open period
  local v; v=$(grep "^$1 .* -\$" "$C_LEDGER" 2>/dev/null | tail -1) || return 1
  [[ -n "$v" ]] || return 1
  awk '{print $4, $5}' <<<"$v"
}
c_edit() {   # ID END|- [SECONDS]: change its open periods (with the lock held)
  awk -v id="$1" -v e="$2" -v n="${3:-}" '$1 == id && $6 == "-" { if (n != "") $5 = n; $6 = e } { print }' "$C_LEDGER" > "$C_LEDGER.tmp" && mv "$C_LEDGER.tmp" "$C_LEDGER"
}
# Put SECONDS into the ledger for ID: a new period, or its open one made longer or shorter. Over budget: refused.
c_book() {   # ID TYPE SECONDS
  local id=$1 type=$2 secs=$3 price budget o start old="" sums spent res cost rc=0
  budget=$(c_budget) || return 1
  price=$(c_price "$type") || { echo "ap: no usable price for type $type (CLOUD_PRICES in $L_CONF?)" >&2; return 1; }
  c_lock || return 1
  if o=$(c_open "$id"); then read -r start old <<<"$o"; fi
  if [[ -n "$old" ]] && (( secs <= old )); then c_edit "$id" - "$secs" || rc=1
  elif sums=$(c_sums "$id"); then
    read -r spent res <<<"$sums"; cost=$(c_cost "$price" "$secs")
    if (( spent + res + cost > budget )); then
      echo "ap: over the cloud budget: $(c_usd "$spent") spent + $(c_usd "$res") reserved this month + up to $(c_usd "$cost") for this run ($type, $(( (secs + 59) / 60 )) min) is more than CLOUD_BUDGET $(c_usd "$budget").
ap: Take a smaller --type or --timeout, wait for running jobs, or raise the budget: ap local set CLOUD_BUDGET N" >&2
      rc=1
    elif [[ -n "$old" ]]; then c_edit "$id" - "$secs" || rc=1
    else echo "$id $type $price $(c_now) $secs -" >> "$C_LEDGER" || rc=1; fi
  else rc=1; fi
  c_unlock; return $rc
}
c_close() {   # ID: its sandbox is confirmed stopped or gone
  local rc=0
  c_open "$1" >/dev/null || return 0
  c_lock || return 1
  c_edit "$1" "$(c_now)" || rc=1
  c_unlock; return $rc
}

# --- what sbx says (no jq on this computer; the exact JSON is not documented) ---
# One line per JSON object, with its own fields only (objects inside it are left out). Fails on anything
# that is not complete JSON.
c_objects() {
  awk '{ s = s $0 }
    END {
      if (s !~ /^[ \t\r]*[[{]/) exit 1
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (q) { if (d) o[d] = o[d] c; if (e) e = 0; else if (c == "\\") e = 1; else if (c == "\"") q = 0; continue }
        if (c == " " || c == "\t" || c == "\r") continue
        if (c == "{") { o[++d] = ""; continue }
        if (c == "}") { if (d < 1) exit 1; print "{" o[d--] "}"; continue }
        if (c == "[") a++
        if (c == "]") a--
        if (c == "\"") q = 1
        if (d) o[d] = o[d] c
      }
      if (d || q || a) exit 1
    }'
}
c_field() { grep -oE "\"($2)\":\"[^\"]*\"" <<<"$1" | head -1 | cut -d'"' -f4; }   # OBJECT NAMES: a string field
# running | stopped | stopping | ... | missing | unknown. Only looks.
c_state() {
  local out objs o s v
  out=$(l_sbx ls --json </dev/null 2>/dev/null) && objs=$(c_objects <<<"$out") || { echo unknown; return 0; }
  o=$(grep -E "\"name\":\"([^\"]*/)?ap-$1\"" <<<"$objs" | head -1) || o=""
  if [[ -n "$o" ]]; then
    s=$(c_field "$o" 'status|state' | tr 'A-Z' 'a-z') || s=""
    echo "${s:-unknown}"; return 0
  fi
  # Gone only from a list that is understood. An empty one is also what an account without access gets.
  v=$(tr -d ' \t\r\n' <<<"$out")
  if [[ "$out" == *"ap-$1"* ]]; then echo unknown
  elif [[ "$v" == "[]" || "$v" == '{"sandboxes":[]}' ]]; then
    if l_sbx secret ls --json </dev/null >/dev/null 2>&1; then echo missing; else echo unknown; fi
  elif [[ "$v" == "["* || "$v" == '{"sandboxes":['* ]] && grep -q '"name":"' <<<"$objs"; then echo missing
  else echo unknown; fi
}
c_confirm() {   # ID STATE...: wait until sbx says one of these
  local id=$1 i s; shift
  for ((i = 0; i < 30; i++)); do
    s=$(c_state "$id")
    [[ " $* " != *" $s "* ]] || return 0
    sleep "${AGENT_POOL_CLOUD_POLL:-2}"
  done
  return 1
}
# Seconds until its deadline; while paused, what is left when it runs again (counted from the stop, or earlier).
# Never less than the truth: from a time of day, C_SKEW is added.
c_ttl() {   # ID
  local out o v since p left
  out=$(l_sbx ttl "ap-$1" --json </dev/null 2>/dev/null) && o=$(c_objects <<<"$out" | grep -E '"(expires_at|remaining_seconds)":' | head -1) || return 1
  [[ "$o" != *'"no_deadline":true'* ]] || return 1
  v='"remaining_seconds":([0-9]{1,9})[,}]'
  if [[ "$o" =~ $v ]]; then echo "${BASH_REMATCH[1]}"; return 0; fi
  left=$(c_time "$(c_field "$o" expires_at)") || return 1
  if [[ "$o" == *'"ttl_paused":true'* || "$o" == *'"stopped":true'* ]]; then
    # It stopped no earlier than ap asked it to, or than its last period began.
    since=$(l_get "$1" CREATED); p=$(grep "^$1 " "$C_LEDGER" 2>/dev/null | tail -1 | awk '{print $4}') || p=""
    for v in "$p" "$(l_get "$1" STOPREQ)"; do [[ -z "$v" ]] || (( v <= ${since:-0} )) || since=$v; done
  else since=$(c_now); fi
  left=$(( left - ${since:-0} )); (( left > 0 )) || left=0
  echo $(( left + C_SKEW ))
}
c_no_ttl() {   # ID
  local v; v=$(l_sbx ttl "ap-$1" --json </dev/null 2>&1 | l_clean | tr '\n' ' ' | cut -c1-200) || true
  echo "ap: could not read the deadline of the cloud sandbox of $1 (sbx --cloud ttl says: $v)" >&2
}

# --- stop, start, remove ---
c_stop() {   # ID: stop its sandbox. The booking ends only once sbx confirms it.
  local id=$1 s; s=$(c_state "$id")
  if [[ "$s" != stopped && "$s" != missing ]]; then
    [[ "$s" != running || ! -f "$L_JOBS/$id/meta" ]] || l_set "$id" STOPREQ "$(c_now)"
    l_sbx stop "ap-$id" >/dev/null 2>&1 </dev/null || true
    c_confirm "$id" stopped missing || { echo "ap: WARNING: sbx has not confirmed that the cloud sandbox of $id stopped. It stays booked in full, and ends at its
ap: deadline at the latest. Check: ap cloud   (by hand: sbx --cloud stop ap-$id)" >&2; return 1; }
  fi
  c_close "$id"
}
c_remove() {   # ID
  if [[ "$(c_state "$1")" != missing ]]; then
    l_sbx rm --force "ap-$1" >/dev/null 2>&1 </dev/null || { echo "ap: could not remove the cloud sandbox of $1" >&2; return 1; }
    c_confirm "$1" missing || { echo "ap: WARNING: sbx has not confirmed that the cloud sandbox of $1 is gone; it stays booked (see: ap cloud)" >&2; return 1; }
  fi
  c_close "$1"
}
c_may_exec() {   # the sandbox an exec names has a booking with time left
  local a o start secs
  for a in "$@"; do [[ "$a" != ap-l-* ]] || break; done
  o=$(c_open "${a#ap-}") || return 1
  read -r start secs <<<"$o"
  (( $(c_now) < start + secs - C_GUARD ))
}
# For a sandbox without a booking: book NEED seconds (or what its deadline still allows, if that is more: it can't
# be shortened), start it, and make the deadline fit. L_WOKE: ap stops it again if it ends before a run started.
c_wake() {   # ID NEED
  local id=$1 need=$2 type left start; type=$(l_get "$id" TYPE)
  left=$(c_ttl "$id") || { c_no_ttl "$id"; return 1; }
  c_book "$id" "$type" $(( left > need ? left : need )) || return 1
  L_WOKE=$id; l_set "$id" ASLEEP ""
  read -r start _ <<<"$(c_open "$id")"
  if ! l_exec "ap-$id" true; then echo "ap: could not start the cloud sandbox of $id" >&2
  elif ! left=$(c_ttl "$id"); then c_no_ttl "$id"
  # (what is left counts from now: the seconds the start took are billed too)
  elif ! c_book "$id" "$type" $(( $(c_now) - start + (left > need ? left : need) )); then :
  elif (( left < need )) && ! l_sbx ttl "+$((need - left))s" "ap-$id" >/dev/null 2>&1 </dev/null; then echo "ap: could not extend the deadline of the cloud sandbox of $id" >&2
  else return 0; fi
  c_stop "$id" || true; L_WOKE=""; return 1
}
# A new sandbox is used only if ap can see it run and end: it must understand sbx's answers.
c_check_new() {   # ID SECONDS T0
  local s left
  c_confirm "$1" running || { s=$(c_state "$1"); die "sbx --cloud ls does not show the new sandbox as running (ap reads: $s); not using it. ap may not understand this version of sbx"; }
  left=$(c_ttl "$1") || { c_no_ttl "$1"; die "not using a sandbox whose deadline ap can't read"; }
  (( left <= $2 + 2 * C_SKEW && left + $(c_now) >= $3 + $2 - 10 )) || die "the new sandbox ends in about $((left - C_SKEW)) s, not $2 s after its start; not using it (is this computer's clock right?)"
}
# A start that did not get through. Its record goes only once no sandbox can be left over.
c_abandon() {   # ID; 1: keep the record
  local id=$1 removed=false
  l_mode cloud
  c_open "$id" >/dev/null || return 0   # nothing was booked, so nothing was created
  ! l_sbx rm --force "ap-$id" >/dev/null 2>&1 </dev/null || removed=true
  # Interrupted while sbx was creating it (L_MAKING) and nothing to remove yet: it may still appear.
  if { $removed || [[ -z "$L_MAKING" ]]; } && c_confirm "$id" missing; then c_close "$id"; return 0; fi
  l_set "$id" STATE failed REASON "its start failed, and it is not sure that no sandbox is left (see: ap cloud; then: ap delete $id)"
  echo "ap: WARNING: it is not sure that the cloud sandbox of $id is gone; it stays booked. See: ap cloud   then: ap delete $id" >&2
  return 1
}

# --- a job ---
# Like l_refresh_held. MODE collect (wait, result, ...): a stopped sandbox with a run still to collect is started.
# 1: could not find out; 2: did not get it started.
c_refresh_held() {   # ID MODE; with the job's lock held
  local id=$1 mode=$2 st vm s; st=$(l_get "$id" STATE)
  case $st in
    running) ;;
    starting) ! l_starter_alive "$id" || return 0;;
    *) c_open "$id" >/dev/null || return 0; c_stop "$id" || true; return 0;;   # collected, but still booked
  esac
  vm=$(c_state "$id")
  if [[ "$st" == starting ]]; then   # ap was killed during the start; had it got as far as the agent?
    case $vm in
      stopped|missing) c_close "$id";;
      running) s=$(l_exec "ap-$id" bash -c "cat $L_SB_JOB/runs/1/state 2>/dev/null || echo none" | tr -d '\r') || s=none
        [[ "$s" == none ]] || { l_set "$id" STATE running; c_refresh_held "$id" "$mode"; return; }
        c_stop "$id" || true;;
      *) echo "ap: could not tell what became of the cloud sandbox of $id (see: ap cloud)" >&2; return 1;;
    esac
    l_set "$id" STATE failed REASON "its start was interrupted"; return 0
  fi
  case $vm in
    running)
      if c_may_exec "ap-$id"; then
        [[ "$(l_get "$id" ASLEEP)" != 1 ]] || l_set "$id" ASLEEP ""
        s=$(l_run_state "$id") || return 1
        [[ $s == running ]] || l_collect "$id" "$s" || return 1
        return 0
      elif c_open "$id" >/dev/null; then c_stop "$id" || return 1   # its booked time is up
      elif [[ $mode != collect ]]; then
        echo "ap: the cloud sandbox of $id runs although ap did not start it (your own sbx, or Docker's console?). ap stop $id stops it" >&2; return 1
      fi;;
    stopped) c_close "$id" || return 1;;
    stopping|starting) return 0;;
    missing) c_close "$id" || true; echo "ap: the cloud sandbox of $id is gone (removed outside ap); to drop the job: ap delete $id --force" >&2; return 1;;
    *) echo "ap: could not tell from sbx --cloud ls whether the sandbox of $id is running; its booking stays" >&2; return 1;;
  esac
  [[ $mode == collect ]] || { l_set "$id" ASLEEP 1; return 0; }
  c_collect_asleep "$id"
}
c_collect_asleep() {   # a start of its own, only to collect what the run left. 2: not collected, don't just retry
  local id=$1 s rc=2
  c_wake "$id" "$C_COLLECT" || { echo "ap: the result of $id is still in its stopped sandbox" >&2; return 2; }
  if s=$(l_run_state "$id"); then
    if [[ $s == running ]]; then   # suspended in the middle of the run, and going on now
      l_run "$id" stop "$(l_get "$id" RUNS)" && s=$(l_run_state "$id") || s=running
      [[ $s != stopped ]] || s=interrupted
    fi
    [[ $s == running ]] || ! l_collect "$id" "$s" || rc=0
  fi
  c_stop "$id" || true; L_WOKE=""
  return $rc
}
c_room() {   # ID: room for one more cloud job (not counting ID)?
  local id n=0 max busy=""
  max=$(l_conf CLOUD_MAX_JOBS 1)
  for id in $(l_ids); do
    [[ "$id" != "$1" && "$(l_get "$id" WHERE)" == cloud ]] || continue
    l_refresh "$id" || true
    case "$(l_get "$id" STATE)" in running|starting) n=$((n + 1)); busy="$busy $id";; esac
  done
  (( n < max )) || die "$n cloud job(s) already running:$busy (limit $max; ap local set CLOUD_MAX_JOBS N). Finish it first: ap wait ID (or ap stop ID)"
}

# --- the cloud's own secrets: separate from the local ones ---
c_secrets() { local v; v=$(l_sbx secret ls --json </dev/null 2>/dev/null) || return 1; v=$(tr -d ' \t\r\n' <<<"$v"); [[ "$v" == "["* || "$v" == "{"* ]] && printf '%s\n' "$v"; }
# Without the entries of single sandboxes: what every new sandbox gets.
c_shared() { sed -E 's/\{[^{}]*"scope":"sandbox[^{}]*\}//g' <<<"$1"; }
c_why() { l_sbx secret ls </dev/null 2>&1 | l_clean | tail -n 2; }
c_check_host() {
  local v
  v=$(c_secrets) || die "cloud sandboxes can't be used: $(c_why)
ap: sign in with 'sbx login'; they need a Docker Sandboxes subscription (docs/CLOUD.md, ap cloud)"
  # With a GitHub secret the agent could push with the user's rights.
  v=$(c_shared "$v")
  if [[ "$(l_conf ALLOW_GITHUB no)" != yes ]] && grep -qi github <<<"$v"; then
    die "sbx has a GitHub secret for all cloud sandboxes: the agent could push to GitHub as you. Remove it (sbx --cloud secret rm github), or allow this: ap local set ALLOW_GITHUB yes"
  fi
}
c_codex_secret() { local v; v=$(c_secrets) && v=$(c_shared "$v") && grep -oE '\{[^{}]*\}' <<<"$v" | grep -i '"openai"'; }
c_check_login() {   # HARNESS (not claude: its token is a file here)
  local s
  s=$(c_codex_secret) || die "no Codex login for cloud sandboxes yet (they have their own). In your own terminal, run: sbx --cloud secret set openai --oauth"
  grep -qi oauth <<<"$s" || echo "ap: note: the cloud's openai secret does not look like a ChatGPT login; with an API key, codex bills your API account" >&2
}

# --- ap cloud ---
c_status() {
  (($# == 0)) || die "usage: ap cloud"
  l_init
  local id v sums spent res budget left objs o name s out any=false
  l_mode cloud
  if [[ -z "$(l_conf CLOUD_BUDGET)" ]]; then echo "cloud sandboxes: off (to turn them on: ap local set CLOUD_BUDGET 5)"
  else echo "cloud sandboxes: on | default type $(l_conf CLOUD_TYPE small), run limit $(l_hm "$(l_conf CLOUD_LIMIT 3600)"), $(l_conf CLOUD_MAX_JOBS 1) job(s) at a time"; fi
  if c_secrets >/dev/null; then echo "Docker account: signed in, cloud access works"
    if c_codex_secret >/dev/null; then echo "Codex login (cloud): stored"; else echo "Codex login (cloud): missing; sbx --cloud secret set openai --oauth"; fi
  else echo "Docker account: cloud sandboxes NOT usable (signed in? subscribed?): $(c_why)"; fi
  if grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "$L_CLAUDE_ENV" 2>/dev/null; then echo "Claude login: stored"; else echo "Claude login: missing; in your own terminal, run: ap local login"; fi

  for id in $(l_ids); do [[ "$(l_get "$id" WHERE)" != cloud ]] || l_refresh "$id" || true; done
  # Bookings of jobs that have no record any more end as the others do: on sbx's word.
  for id in $(grep -- ' -$' "$C_LEDGER" 2>/dev/null | awk '{print $1}'); do
    [[ -f "$L_JOBS/$id/meta" ]] || case "$(c_state "$id")" in stopped|missing) c_close "$id" || true;; esac
  done
  if sums=$(c_sums); then
    read -r spent res <<<"$sums"
    echo "this month (UTC): spent $(c_usd "$spent") + reserved $(c_usd "$res") = $(c_usd $((spent + res)))$(
      budget=$(c_budget 2>/dev/null) && { left=$((budget - spent - res)); (( left > 0 )) || left=0; echo " of $(c_usd "$budget"), left $(c_usd "$left")"; })"
  fi

  if out=$(l_sbx ls --json </dev/null 2>/dev/null) && objs=$(c_objects <<<"$out"); then
    echo "cloud sandboxes not stopped, and ap's without a record here:"
    while IFS= read -r o; do
      name=$(c_field "$o" name) || continue
      name=${name##*/}; id=${name#ap-}
      # (an object inside a sandbox's entry may have a name too, but no state)
      s=$(c_field "$o" 'status|state') || { [[ "$name" == ap-* ]] || continue; s=unknown; }
      if [[ "$name" == ap-* && ! -f "$L_JOBS/$id/meta" ]]; then
        any=true; echo "  $name | $s | NO RECORD here (another computer's job?); if it is not needed: sbx --cloud rm --force $name"
      elif [[ "$s" != stopped ]]; then
        any=true
        if [[ "$name" != ap-* ]]; then echo "  $name | $s | not ap's: not counted"
        elif c_open "$id" >/dev/null; then echo "  $name | $s | booked"
        else echo "  $name | $s | NOT booked by ap; to stop it: sbx --cloud stop $name"; fi
      fi
    done <<<"$objs"
    $any || echo "  (none)"
  else echo "cloud sandboxes: could not read sbx's list"; fi
  echo "ap counts only its own jobs, started from this computer. Docker's web console has the real balance."
}
