# shellcheck shell=bash
# ap start --cloud: the same jobs in Docker's cloud sandboxes (docs/CLOUD.md). Sourced by ap-local.sh.
# Cloud sandboxes cost money and keep running when the credit is used up. So:
#  - off until CLOUD_BUDGET (dollars a month) is set;
#  - no sandbox is made or started before the worst case it could get is in the ledger and within the budget;
#  - every sandbox has a deadline (ttl);
#  - a booking ends before its deadline only when sbx lists the sandbox as stopped, or ap removed one it had
#    seen. "Not listed" proves nothing (a create still on its way, another Docker account, removed elsewhere);
#  - one open booking is one cloud job, whatever its record says;
#  - `sbx exec` only with an open booking (l_sbx): on a stopped sandbox it would start it, and billing;
#  - an answer of sbx that isn't fully understood means "unknown": never stopped, gone or free.
#
# local.conf: CLOUD_BUDGET (none: off), CLOUD_TYPE (small), CLOUD_LIMIT (seconds, 3600), CLOUD_MAX_JOBS (1), CLOUD_PRICES
#             CLOUD_MODEL_BUDGET (none: off), CLOUD_MODEL_RUN (dollars a run, 1), CLOUD_MODELS: see "Docker's hosted models"

# A line: ID TYPE PRICE START SECONDS END|- . Only ever appended to, so nothing late can be put over newer
# lines; of the lines with one ID and START (a period) the last one counts.
C_LEDGER=$L_HOME/cloud.ledger
C_MARGIN=900       # deadline = run limit + this: the setup before a run, collecting after it
C_SKEW=120         # how far this computer's clock may be off
C_GUARD=240        # no exec this close to the end of a booking: the sandbox could stop first, and exec restart it
C_COLLECT=600      # needed by a start that only collects a result
C_RESTART=3600     # the deadline a restarted sandbox may get (sbx's default): booked before the start
C_MOST=22500       # the longest a sandbox of ap can be made for (6 h + 15 min)
C_MAX_LIMIT=21600
# Dollars per hour. CLOUD_PRICES overrides single ones: "small=0.15 xl=1.20"
C_PRICES="micro=0.07 small=0.14 medium=0.28 large=0.56 xl=1.12 included=0"
C_LOCKED=""; C_WAS=""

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
c_fold() {   # the periods as they are now, one line each
  [[ ! -e "$C_LEDGER" ]] || awk '{ k = $1 " " $4; if (!(k in v)) o[++n] = k; v[k] = $0 } END { for (i = 1; i <= n; i++) print v[o[i]] }' "$C_LEDGER"
}
# Prints "SPENT RESERVED" of this month (UTC). A period counts in full in each month it can reach into.
# With ID, its open period is left out. Fails if the ledger is not as ap writes it: then nothing can be counted.
c_sums() {
  local skip=${1:-} id type price start secs end y m m0 now s cost spent=0 res=0 rc=0 out=""
  local re='^l-[0-9]{8}-[0-9]{6}-[0-9a-f]+ [a-z]+ [0-9]+ [0-9]+ [0-9]+ (-|[0-9]+)$'
  if [[ -e "$C_LEDGER" ]]; then
    grep -qvE "$re" "$C_LEDGER" || rc=$?
    [[ $rc == 1 || ! -s "$C_LEDGER" ]] && out=$(c_fold) || { echo "ap: $C_LEDGER is damaged or unreadable; no cloud sandbox is started until it is repaired" >&2; return 1; }
  fi
  read -r y m <<<"$(date -u '+%Y %m')"; m0=$(c_epoch "$y" "$m" 1 0 0 0); now=$(c_now)
  while read -r id type price start secs end; do
    [[ -n "$id" && ! ( "$id" == "$skip" && "$end" == - ) ]] || continue
    # An end before the start (the clock was set back) says nothing: the full reservation counts.
    s=$secs; [[ "$end" == - ]] || (( end < start || end - start >= s )) || s=$((end - start))
    (( start + s + C_SKEW >= m0 )) || continue
    cost=$(c_cost "$price" "$s")
    # An open period whose deadline has certainly passed counts as spent, in full.
    if [[ "$end" == - ]] && (( now < start + secs )); then res=$((res + cost)); else spent=$((spent + cost)); fi
  done <<<"$out"
  echo "$spent $res"
}
c_open() {   # ID: "START SECONDS" of its open period
  local v; v=$(c_fold | grep "^$1 .* -\$" | tail -1) || return 1
  [[ -n "$v" ]] || return 1
  awk '{print $4, $5}' <<<"$v"
}
c_passed() {   # ID: it has no open period whose deadline is still to come
  local o start secs; o=$(c_open "$1") || return 0
  read -r start secs <<<"$o"; (( $(c_now) >= start + secs ))
}
c_live() {   # the IDs with an open period that has not reached its deadline
  c_fold | awk -v now="$(c_now)" '$6 == "-" && now < $4 + $5 {print $1}' | sort -u
}
c_edit() {   # ID END|- [SECONDS]: change its open periods (with the lock held)
  local v; v=$(c_fold | awk -v id="$1" -v e="$2" -v n="${3:-}" '$1 == id && $6 == "-" { if (n != "") $5 = n; $6 = e; print }') || return 1
  [[ -z "$v" ]] || printf '%s\n' "$v" >> "$C_LEDGER"
}
c_add() {   # ID TYPE PRICE SECONDS: a new period (with the lock held)
  local start; start=$(c_now)
  # (one closed in this very second keeps its own line)
  while grep -q "^$1 [a-z]* [0-9]* $start " "$C_LEDGER" 2>/dev/null; do start=$((start - 1)); done
  echo "$1 $2 $3 $start $4 -" >> "$C_LEDGER"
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
    else c_add "$id" "$type" "$price" "$secs" || rc=1; fi
  else rc=1; fi
  c_unlock; return $rc
}
c_fix() {   # ID SECONDS: how long its open period really is. No budget check: that time is taken already.
  local rc=0
  c_lock || return 1
  c_edit "$1" - "$2" || rc=1
  c_unlock; return $rc
}
c_close() {   # ID: its sandbox no longer costs anything
  local rc=0
  c_open "$1" >/dev/null || return 0
  c_lock || return 1
  c_edit "$1" "$(c_now)" || rc=1
  c_unlock; return $rc
}

# --- what sbx says (no jq on this computer; the exact JSON is not documented) ---
# JSON as lines "PATH<tab>VALUE" (.0.name<tab>"x): an object is {, a list [, a string "text, others =text.
# Fails on anything that is not one complete, well-formed JSON value.
c_json() {
  awk '
    function ws() { while (i <= n && index(" \t\r\n", substr(s, i, 1))) i++ }
    function str(   j, c) {   # at a quote: v is what is inside
      for (j = i + 1; j <= n; j++) { c = substr(s, j, 1); if (c == "\\") j++; else if (c == "\"") break }
      if (j > n) exit 1
      v = substr(s, i + 1, j - i - 1); i = j + 1
      if (v ~ /[\001-\037]/) exit 1
    }
    function many(p, d, open,   close_, k, key, c) {   # the members of an object or a list
      close_ = (open == "{") ? "}" : "]"
      i++; ws()
      if (substr(s, i, 1) == close_) { i++; return }
      for (k = 0; ; k++) {
        key = k
        if (open == "{") {
          ws(); if (substr(s, i, 1) != "\"") exit 1
          str(); key = v; ws()
          if (substr(s, i, 1) != ":") exit 1
          i++
        }
        val(p "." key, d + 1); ws()
        c = substr(s, i, 1); i++
        if (c == close_) return
        if (c != ",") exit 1
      }
    }
    function val(p, d,   c, r) {
      if (d > 20) exit 1
      ws(); c = substr(s, i, 1)
      if (c == "{" || c == "[") { print p "\t" c; many(p, d, c) }
      else if (c == "\"") { str(); print p "\t\"" v }
      else {
        r = substr(s, i, 80)
        if (!match(r, /^(true|false|null|-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?)/)) exit 1
        print p "\t=" substr(r, 1, RLENGTH); i += RLENGTH
      }
    }
    { s = s $0 "\n" }
    END { n = length(s); i = 1; val("", 0); ws(); if (i <= n) exit 1 }'
}
c_value() {   # JSON_LINES KEY: the first value of a field of that name
  awk -F'\t' -v k=".$2" 'substr($1, length($1) - length(k) + 1) == k {print $2; exit}' <<<"$1"
}
# The sandboxes of a listing, a line "NAME<tab>STATE" each. Fails unless every entry of it is understood: it
# is a list, or {"sandboxes": list or null}, of objects that each have one name.
c_listed() {   # JSON_LINES
  awk -F'\t' '
    NR == 1 { if ($2 == "{") r = ".sandboxes"; else if ($2 != "[") bad = 1 }
    $1 == r && ($2 == "[" || (r != "" && $2 == "=null")) { list = 1 }
    index($1, r ".") != 1 { next }
    { k = substr($1, length(r) + 2); f = ""; p = index(k, "."); if (p) { f = substr(k, p + 1); k = substr(k, 1, p - 1) } }
    k !~ /^[0-9]+$/ { bad = 1; next }
    f == "" { if ($2 != "{") bad = 1; else e[++n] = k; next }
    f == "name" { if ($2 !~ /^"./ || (k in name)) bad = 1; name[k] = substr($2, 2); next }
    f == "status" || f == "state" { if (k in st) st[k] = "unknown"; else if ($2 ~ /^"./) st[k] = tolower(substr($2, 2)) }
    END {
      for (j = 1; j <= n; j++) if (!(e[j] in name)) bad = 1
      if (bad || !list) exit 1
      for (j = 1; j <= n; j++) { x = name[e[j]]; sub(/.*[\/]/, "", x); print x "\t" ((e[j] in st) ? st[e[j]] : "unknown") }
    }' <<<"$1"
}
c_list() {
  local out; out=$(l_sbx ls --json </dev/null 2>/dev/null) && out=$(c_json <<<"$out") || return 1
  c_listed "$out"
}
# An account has one included sandbox, and a stopped one still takes the place (measured, sbx 0.57: a second create
# answers included_slot_occupied). Asked before anything is booked.
c_included_free() {
  local out name id
  out=$(l_sbx ls --json </dev/null 2>/dev/null) && out=$(c_json <<<"$out") || die "could not read sbx's list of cloud sandboxes"
  name=$(awk -F'\t' '{ k = $1; sub(/\.[^.]*$/, "", k) } $1 ~ /\.name$/ { n[k] = substr($2, 2) } $1 ~ /\.(shape|type)$/ && tolower($2) ~ /^"included/ { i[k] = 1 }
    END { for (k in i) if (k in n) { sub(/.*\//, "", n[k]); print n[k]; exit } }' <<<"$out")
  [[ -n "$name" ]] || return 0
  id=${name#ap-}
  [[ "$name" == ap-* && -f "$L_JOBS/$id/meta" ]] || die "your account's one included cloud sandbox is taken by $name, which is not a job of this computer. Wait until it is gone, or take a paid --type (micro costs $(c_usd "$(c_price micro)") an hour)"
  die "your account has one included cloud sandbox, and job $id still has it (also when it is stopped). Get its result, then: ap delete $id   Or continue in it: ap followup $id   Or take a paid --type (micro costs $(c_usd "$(c_price micro)") an hour)"
}
# running | stopped | stopping | ... | missing (not listed) | unknown. Only looks.
c_state() {
  local list v
  list=$(c_list) || { echo unknown; return 0; }
  v=$(awk -F'\t' -v n="ap-$1" '$1 == n {print $2}' <<<"$list" | sort -u)
  case $v in "") echo missing;; *$'\n'*) echo unknown;; *) echo "$v";; esac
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
# Seconds until its deadline. For a stopped one: the most a start could give it. sbx says nothing about that then
# ("expires_at": ""), and a start gives the full time it was made with again, not what was left (measured, sbx 0.57,
# also after its deadline stopped it). No period in the ledger was booked for less than its sandbox could run.
# Never less than the truth: from a time of day, C_SKEW is added.
c_ttl() {   # ID
  local out v left
  out=$(l_sbx ttl "ap-$1" --json </dev/null 2>/dev/null) && out=$(c_json <<<"$out") || return 1
  ! grep -q $'\\.no_deadline\t=true$' <<<"$out" || return 1
  if grep -qE $'\\.(ttl_paused|stopped)\t=true$' <<<"$out"; then
    v=$(c_fold | awk -v id="$1" '$1 == id && $5 > m { m = $5 } END { print m + 0 }') || return 1
    (( v > 0 )) || v=$C_MOST
    echo "$v"; return 0
  fi
  for v in "$(c_value "$out" remaining_seconds)" "$(c_value "$out" expires_in_seconds)"; do
    if [[ "$v" =~ ^=([0-9]{1,9})$ ]]; then echo "${BASH_REMATCH[1]}"; return 0; fi
  done
  v=$(c_value "$out" expires_at); left=$(c_time "${v#\"}") || return 1
  left=$(( left - $(c_now) )); (( left > 0 )) || left=0
  echo $(( left + C_SKEW ))
}
# Does the time of day of its deadline fit the seconds left? (Nothing to compare: yes.)
c_clock() {   # ID SECONDS_LEFT
  local out v off
  out=$(l_sbx ttl "ap-$1" --json </dev/null 2>/dev/null) && out=$(c_json <<<"$out") || return 0
  v=$(c_value "$out" expires_at) && v=$(c_time "${v#\"}") || return 0
  off=$(( v - $(c_now) - $2 )); (( off < 0 )) && off=$(( -off ))
  (( off <= 3 * C_SKEW ))
}
c_no_ttl() {   # ID
  local v; v=$(l_sbx ttl "ap-$1" --json </dev/null 2>&1 | l_clean | tr '\n' ' ' | cut -c1-200) || true
  echo "ap: could not read the deadline of the cloud sandbox of $1 (sbx --cloud ttl says: $v)" >&2
}

# --- stop, start, remove ---
# ID is listed as stopped. That ends its booking, unless it is so new that a start may still be on its way
# (its ap was killed or gave up, the request wasn't): then it stays for now. STARTREQ: when ap last sent a start or
# gave up on it. STOPREQ: ap saw it run since then, and stopped it; that counts at once.
c_seen_stopped() {
  local o start req; o=$(c_open "$1") || return 0
  read -r start _ <<<"$o"; req=$(l_get "$1" STARTREQ)
  [[ -z "$req" ]] || (( req <= start )) || start=$req
  [[ -n "$(l_get "$1" STOPREQ)" ]] || (( $(c_now) - start >= ${AGENT_POOL_CLOUD_SETTLE:-120} )) || return 0
  c_close "$1"
}
c_stop() {   # ID: stop its sandbox. 0: its booking has ended.
  local id=$1 s; s=$(c_state "$id")
  case $s in
    stopped) c_seen_stopped "$id" && ! c_open "$id" >/dev/null; return;;
    missing) c_passed "$id" || return 1;;   # not proof that nothing runs: booked until the deadline
    *) [[ "$s" != running || ! -f "$L_JOBS/$id/meta" ]] || l_set "$id" STOPREQ "$(c_now)"
       l_sbx stop "ap-$id" >/dev/null 2>&1 </dev/null || true
       c_confirm "$id" stopped || { echo "ap: WARNING: sbx has not confirmed that the cloud sandbox of $id stopped. It stays booked in full, and ends at its
ap: deadline at the latest. Check: ap cloud   (by hand: sbx --cloud stop ap-$id)" >&2; return 1; }
       # (never seen running: the stop may have met a sandbox that had not started yet)
       [[ "$s" != unknown ]] || { c_seen_stopped "$id" && ! c_open "$id" >/dev/null; return; };;
  esac
  c_close "$id"
}
c_remove() {   # ID: remove its sandbox. 0: there is none to see any more (the booking may stay).
  local s; s=$(c_state "$1")
  if [[ "$s" == missing ]]; then
    if c_passed "$1"; then c_close "$1"; return; fi
    echo "ap: note: sbx does not list the sandbox of $1; what is booked for it stays until its deadline" >&2; return 0
  fi
  l_sbx rm --force "ap-$1" >/dev/null 2>&1 </dev/null || { echo "ap: could not remove the cloud sandbox of $1" >&2; return 1; }
  c_confirm "$1" missing || { echo "ap: WARNING: sbx has not confirmed that the cloud sandbox of $1 is gone; it stays booked (see: ap cloud)" >&2; return 1; }
  [[ "$s" == unknown ]] || c_close "$1"   # only what ap saw and removed is proven gone
}
c_may_exec() {   # the sandbox an exec names has a booking with time left
  local a o start secs now
  for a in "$@"; do [[ "$a" != ap-l-* ]] || break; done
  o=$(c_open "${a#ap-}") || return 1
  read -r start secs <<<"$o"; now=$(c_now)
  (( now >= start && now < start + secs - C_GUARD ))
}
# For a sandbox without a booking: book the most it could get, start it with COMMAND, then book what its
# deadline really is and make it fit NEED. L_WOKE: ap stops it again if it ends before a run started.
c_wake() {   # ID NEED [COMMAND...]
  local id=$1 need=$2 type left most start; shift 2; type=$(l_get "$id" TYPE)
  (($#)) || set -- l_exec "ap-$id" true
  left=$(c_ttl "$id") || { c_no_ttl "$id"; return 1; }
  # (a restart may give it sbx's default, and takes a while)
  most=$(( left > need ? left : need )); (( most >= C_RESTART )) || most=$C_RESTART
  l_set "$id" STOPREQ "" STARTREQ "$(c_now)"
  c_book "$id" "$type" $((most + C_SKEW)) || return 1
  L_WOKE=$id; l_set "$id" ASLEEP ""
  read -r start _ <<<"$(c_open "$id")"
  l_set "$id" STARTREQ "$(c_now)"
  if ! "$@"; then l_set "$id" STARTREQ "$(c_now)"; echo "ap: could not start the cloud sandbox of $id" >&2
  elif ! left=$(c_ttl "$id"); then c_no_ttl "$id"
  # (what is left counts from now: the seconds the start took are billed too)
  elif ! c_book "$id" "$type" $(( $(c_now) - start + (left > need ? left : need) )); then :
  elif (( left < need )) && ! l_sbx ttl "+$((need - left))s" "ap-$id" >/dev/null 2>&1 </dev/null; then echo "ap: could not extend the deadline of the cloud sandbox of $id" >&2
  else return 0; fi
  c_stop "$id" || true; L_WOKE=""; return 1
}
# The first command of a start for collecting: whatever run is still going ends with it, also if ap dies
# right after. A fresh run.sh goes with it. C_WAS: the state the run was in.
c_end_run() {   # ID N
  local sh=$L_SB_JOB/run.sh
  C_WAS=$(l_sbx exec -i "ap-$1" bash -c "mkdir -p $L_SB_JOB && cat > $sh.new && mv $sh.new $sh && bash $sh state $2; bash $sh stop $2 >/dev/null" < "$(l_files)/run.sh" | tr -d '\r')
}
# A new sandbox is used only if ap can see it run and end: it must understand sbx's answers.
c_check_new() {   # ID SECONDS T0
  local s left start
  c_confirm "$1" running || { s=$(c_state "$1"); die "sbx --cloud ls does not show the new sandbox as running (ap reads: $s); not using it. ap may not understand this version of sbx"; }
  left=$(c_ttl "$1") || { c_no_ttl "$1"; die "not using a sandbox whose deadline ap can't read"; }
  (( left <= $2 + 2 * C_SKEW && left + $(c_now) >= $3 + $2 - 10 )) || die "the new sandbox ends in about $((left - C_SKEW)) s, not $2 s after its start; not using it (is this computer's clock right?)"
  c_clock "$1" "$left" || die "this computer's clock and sbx's deadline are far apart: the booking would land in the wrong month. Set the clock right; not using the new sandbox"
  read -r start _ <<<"$(c_open "$1")"
  c_fix "$1" $(( $(c_now) - start + left )) || die "could not write the cloud ledger"
}
# A start that did not get through. Its record goes only once no sandbox can be left over.
c_abandon() {   # ID; 1: keep the record
  local id=$1
  l_mode cloud
  grep -q "^$id " "$C_LEDGER" 2>/dev/null || return 0   # nothing was booked, so nothing was created
  # sbx refused to make it: whatever has that name is only stopped, not removed.
  if [[ "$L_REFUSED" == sure ]]; then c_close "$id" && return 0; fi   # sbx's answer says that it made none
  if [[ -n "$L_REFUSED" ]]; then c_stop "$id" || true
  elif c_remove "$id" && ! c_open "$id" >/dev/null; then return 0; fi
  l_set "$id" STATE failed REASON "its start failed, and it is not sure that no sandbox is left (see: ap cloud; then: ap delete $id)"
  echo "ap: WARNING: it is not sure that the cloud sandbox of $id is gone or was never made; what is booked stays until sbx
ap: confirms it or its deadline passes. See: ap cloud   then: ap delete $id" >&2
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
      stopped) c_seen_stopped "$id";;
      missing) ! c_passed "$id" || c_close "$id";;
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
    stopped) c_seen_stopped "$id" || return 1;;
    stopping|starting) return 0;;
    missing) ! c_passed "$id" || c_close "$id" || true
      echo "ap: the cloud sandbox of $id is gone or not visible (removed outside ap? another Docker account?); what is booked
ap: stays until its deadline. To drop the job: ap delete $id --force" >&2; return 1;;
    *) echo "ap: could not tell from sbx --cloud ls whether the sandbox of $id is running; its booking stays" >&2; return 1;;
  esac
  [[ $mode == collect ]] || { l_set "$id" ASLEEP 1; return 0; }
  c_collect_asleep "$id"
}
c_collect_asleep() {   # a start of its own, only to collect what the run left. 2: not collected, don't just retry
  local id=$1 s rc=2
  c_wake "$id" "$C_COLLECT" c_end_run "$id" "$(l_get "$id" RUNS)" || { echo "ap: the result of $id is still in its stopped sandbox" >&2; return 2; }
  if s=$(l_run_state "$id"); then
    [[ $s != stopped || "$C_WAS" != running ]] || s=interrupted   # suspended in the middle of the run
    [[ $s == running ]] || ! l_collect "$id" "$s" || rc=0
  fi
  c_stop "$id" || true; L_WOKE=""
  return $rc
}
c_settle() {   # bookings of jobs that have no record any more end as the others do
  local id
  for id in $(c_fold | awk '$6 == "-" {print $1}'); do
    [[ ! -f "$L_JOBS/$id/meta" ]] || continue
    case "$(c_state "$id")" in stopped) c_seen_stopped "$id" || true;; missing) ! c_passed "$id" || c_close "$id" || true;; esac
  done
}
c_room() {   # ID: room for one more cloud job (not counting ID)? Counted by bookings, not by what records say.
  local id n=0 max busy=""
  max=$(l_conf CLOUD_MAX_JOBS 1)
  for id in $(l_ids); do [[ "$id" == "$1" || "$(l_get "$id" WHERE)" != cloud ]] || l_refresh "$id" || true; done
  c_settle
  for id in $(c_live); do [[ "$id" == "$1" ]] || { n=$((n + 1)); busy="$busy $id"; }; done
  (( n < max )) || die "$n cloud job(s) already running or still booked:$busy (limit $max; ap local set CLOUD_MAX_JOBS N). Finish it first: ap wait ID (or ap stop ID); see: ap cloud"
}

# --- Docker's hosted models (--provider docker): paid per token, from a credit of their own ---
# What a run will use is not known before. So each run gets a cap: it is booked before the run, and run.sh ends the
# run when what it used reaches it. After the run the real use counts; without a final report of it (a run that was
# stopped, timed out or hit the cap) the whole cap does, or more if more is known.
# A line: ID RUN YYYY-MM MICRODOLLARS r(eserved)|s(pent) . Only appended to; the last line of a run counts.
M_LEDGER=$L_HOME/cloud-models.ledger
# NAME=ID=INPUT/CACHED/OUTPUT, dollars per million tokens (docker.com/products/docker-sandboxes, 2026-12-29). The
# first is the default. CLOUD_MODELS adds to these, or replaces them.
M_MODELS="glm-5.3-flash=zai-org/glm-5.3-flash=0.15/0.03/0.50 deepseek-v4.1-flash=deepseek-ai/deepseek-v4.1-flash-1017=0.30/0.007/1.20
glm-5.3=zai-org/glm-5.3=1.40/0.14/4.40 kimi-k3.1-pro=moonshotai/kimi-k3.1-pro=2.00/0.20/10.00"
M_MIN=50000        # a run with a smaller cap is not worth starting
m_model_ok() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*=[A-Za-z0-9][A-Za-z0-9._/-]*=[0-9]{1,4}(\.[0-9]{1,6})?/[0-9]{1,4}(\.[0-9]{1,6})?/[0-9]{1,4}(\.[0-9]{1,6})?$ ]]; }
m_model() {   # NAME or ID -> "NAME=ID=PRICES"
  local e v=""
  for e in $M_MODELS $(l_conf CLOUD_MODELS); do
    m_model_ok "$e" || { echo "ap: CLOUD_MODELS in $L_CONF: not understood: $e" >&2; return 1; }
    [[ "$1" != "${e%%=*}" && "$1" != "$(cut -d= -f2 <<<"$e")" ]] || v=$e
  done
  [[ -n "$v" ]] || { echo "ap: '$1' is not one of Docker's hosted models ap has a price for: $(m_names) (docs/CLOUD.md)" >&2; return 1; }
  echo "$v"
}
m_names() { local e; for e in $M_MODELS $(l_conf CLOUD_MODELS); do echo "${e%%=*}"; done | awk '!s[$0]++' | paste -sd' ' -; }
m_prices() { local e; for e in $M_MODELS $(l_conf CLOUD_MODELS); do echo "${e#*=}"; done | paste -sd' ' -; }   # ID=PRICES ...
m_budget() {
  local v; v=$(l_conf CLOUD_MODEL_BUDGET)
  [[ -n "$v" ]] || { echo "ap: Docker's hosted models are off: they cost money per token.
ap: To turn them on, set what ap may spend on them a month, in dollars: ap local set CLOUD_MODEL_BUDGET 5   (docs/CLOUD.md)" >&2; return 1; }
  c_micro "$v" || { echo "ap: CLOUD_MODEL_BUDGET in $L_CONF is not an amount: $v" >&2; return 1; }
}
m_fold() { [[ ! -e "$M_LEDGER" ]] || awk '{ k = $1 " " $2; if (!(k in v)) o[++n] = k; v[k] = $0 } END { for (i = 1; i <= n; i++) print v[o[i]] }' "$M_LEDGER"; }
m_sums() {   # "SPENT RESERVED" of this month (UTC)
  local rc=0
  if [[ -s "$M_LEDGER" ]]; then
    grep -qvE '^l-[0-9]{8}-[0-9]{6}-[0-9a-f]+ [0-9]+ [0-9]{4}-[0-9]{2} [0-9]+ [rs]$' "$M_LEDGER" || rc=$?
    [[ $rc == 1 ]] || { echo "ap: $M_LEDGER is damaged or unreadable; no hosted model is used until it is repaired" >&2; return 1; }
  fi
  m_fold | awk -v m="$(date -u +%Y-%m)" '$3 == m { if ($5 == "s") s += $4; else r += $4 } END { printf "%d %d\n", s, r }'
}
m_cap() {   # what the next run may use: the cap of a run, or what is left of the month
  local budget cap sums spent res left
  budget=$(m_budget) && sums=$(m_sums) || return 1
  cap=$(c_micro "$(l_conf CLOUD_MODEL_RUN 1)") || { echo "ap: CLOUD_MODEL_RUN in $L_CONF is not an amount" >&2; return 1; }
  (( cap >= M_MIN )) || { echo "ap: CLOUD_MODEL_RUN in $L_CONF is less than $(c_usd "$M_MIN"), too little for a run" >&2; return 1; }
  read -r spent res <<<"$sums"; left=$((budget - spent - res)); (( cap <= left )) || cap=$left
  (( cap >= M_MIN )) || { echo "ap: over the budget for Docker's hosted models: $(c_usd "$spent") spent + $(c_usd "$res") reserved this month, CLOUD_MODEL_BUDGET is $(c_usd "$budget")" >&2; return 1; }
  echo "$cap"
}
m_book() {   # ID RUN MICRODOLLARS, before the run
  local sums budget rc=1
  budget=$(m_budget) && c_lock || return 1
  if sums=$(m_sums); then
    if (( ${sums% *} + ${sums#* } + $3 > budget )); then echo "ap: over the budget for Docker's hosted models (ap cloud)" >&2
    else echo "$1 $2 $(date -u +%Y-%m) $3 r" >> "$M_LEDGER" && rc=0; fi
  fi
  c_unlock; return $rc
}
m_spent() {   # ID RUN MICRODOLLARS: what the run really used
  local month rc=0
  month=$(m_fold | awk -v i="$1" -v n="$2" '$1 == i && $2 == n && $5 == "r" {print $3}'); [[ -n "$month" ]] || return 0
  c_lock || return 1
  echo "$1 $2 $month $3 s" >> "$M_LEDGER" || rc=1
  c_unlock; return $rc
}
m_status() {
  local sums spent res budget
  if [[ -z "$(l_conf CLOUD_MODEL_BUDGET)" ]]; then echo "Docker's hosted models: off (to turn them on: ap local set CLOUD_MODEL_BUDGET 5)"; return 0; fi
  budget=$(m_budget) && sums=$(m_sums) || return 0
  read -r spent res <<<"$sums"
  echo "Docker's hosted models (--provider docker): $(m_names) | this month spent $(c_usd "$spent") + reserved $(c_usd "$res") of $(c_usd "$budget"), at most \$$(l_conf CLOUD_MODEL_RUN 1) a run"
}

# --- the cloud's own secrets: separate from the local ones ---
c_secrets() { local v; v=$(l_sbx secret ls --json </dev/null 2>/dev/null) || return 1; v=$(tr -d ' \t\r\n' <<<"$v"); [[ "$v" == "["* || "$v" == "{"* ]] && printf '%s\n' "$v"; }
# Without the entries of single sandboxes: what every new sandbox gets.
c_shared() { sed -E 's/\{[^{}]*"scope":"sandbox[^{}]*\}//g' <<<"$1"; }
# May this account use cloud sandboxes? `ls` and `secret ls` also answer without a subscription; `policy ls` doesn't.
c_access() { l_sbx policy ls </dev/null >/dev/null 2>&1; }
c_why() { l_sbx policy ls </dev/null 2>&1 | l_clean | tail -n 2; }
c_check_host() {
  local v
  c_access || die "cloud sandboxes can't be used: $(c_why)
ap: sign in with 'sbx login'; they need a Docker Sandboxes subscription (docs/CLOUD.md, ap cloud)"
  v=$(c_secrets) || die "could not check the cloud's stored secrets"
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
c_status_boxes() {   # what runs, and what is booked without being listed
  local list name s id any=false
  list=$(c_list) || { echo "cloud sandboxes: could not read sbx's list"; return 0; }
  echo "cloud sandboxes not stopped, and ap's without a record here:"
  while IFS=$'\t' read -r name s; do
    [[ -n "$name" ]] || continue
    id=${name#ap-}
    if [[ "$name" == ap-* && ! -f "$L_JOBS/$id/meta" ]]; then
      any=true; echo "  $name | $s | NO RECORD here (another computer's job?); if it is not needed: sbx --cloud rm --force $name"
    elif [[ "$s" != stopped ]]; then
      any=true
      if [[ "$name" != ap-* ]]; then echo "  $name | $s | not ap's: not counted"
      elif c_open "$id" >/dev/null; then echo "  $name | $s | booked"
      else echo "  $name | $s | NOT booked by ap; to stop it: sbx --cloud stop $name"; fi
    fi
  done <<<"$list"
  for id in $(c_live); do
    grep -q "^ap-$id"$'\t' <<<"$list" || { any=true; echo "  ap-$id | not listed | booked until its deadline"; }
  done
  $any || echo "  (none)"
}
c_status() {
  (($# == 0)) || die "usage: ap cloud"
  l_init
  local id sums spent res budget left
  l_mode cloud
  if [[ -z "$(l_conf CLOUD_BUDGET)" ]]; then echo "cloud sandboxes: off (to turn them on: ap local set CLOUD_BUDGET 5)"
  else echo "cloud sandboxes: on | default type $(l_conf CLOUD_TYPE small), run limit $(l_hm "$(l_conf CLOUD_LIMIT 3600)"), $(l_conf CLOUD_MAX_JOBS 1) job(s) at a time"; fi
  if c_access; then echo "Docker account: signed in, cloud access works"
    if c_codex_secret >/dev/null; then echo "Codex login (cloud): stored"; else echo "Codex login (cloud): missing; sbx --cloud secret set openai --oauth"; fi
  else echo "Docker account: cloud sandboxes NOT usable (signed in? subscribed?): $(c_why)"; fi
  if grep -q '^CLAUDE_CODE_OAUTH_TOKEN=.' "$L_CLAUDE_ENV" 2>/dev/null; then echo "Claude login: stored"; else echo "Claude login: missing; in your own terminal, run: ap local login"; fi

  for id in $(l_ids); do [[ "$(l_get "$id" WHERE)" != cloud ]] || l_refresh "$id" || true; done
  c_settle
  if sums=$(c_sums); then
    read -r spent res <<<"$sums"
    echo "this month (UTC): spent $(c_usd "$spent") + reserved $(c_usd "$res") = $(c_usd $((spent + res)))$(
      budget=$(c_budget 2>/dev/null) && { left=$((budget - spent - res)); (( left > 0 )) || left=0; echo " of $(c_usd "$budget"), left $(c_usd "$left")"; })"
  fi
  m_status
  c_status_boxes
  echo "ap counts only its own jobs, started from this computer. Docker's web console has the real balance."
}
