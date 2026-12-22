# ---------- scheduler ----------
# Which queued jobs may start now, and roughly when the others will. One pure function of the job
# list and the live host state, so every runner (and capacity, list, the dashboard) sees the same
# plan. Input: all jobs. $p: {pc, pm, now, tdef, starv, minfree, maxpct, host, harness_max, holds}.
#
# Per-key caps: $p.harness_max = {"agy": N, "codex": N, "provider:NAME": N, ...} (0 or missing = no
# cap). Keys are opaque strings: a job's key (sched_k) is its harness, or "provider:NAME" for a
# claude-harness job on another model provider, so a provider's cap holds only that provider's jobs. $p.agy_max is still read as a fallback for harness_max.agy. $p.holds = {KEY: {until,
# reason}}: jobs of that key wait until then (e.g. codex after the ChatGPT plan's usage limit).
#
# Order: a unit of work is a chain, or a job with its followups. A unit that has started keeps the
# place it got when it started, so its next steps go ahead of work that arrived later (a chain's
# review gets the slot its build just freed); a unit that hasn't started is ordered by when it was
# queued. Within the same key, earlier queued first.
#
# Backfill (EASY): jobs start in that order while they fit (pool budget and live host headroom).
# The first one that doesn't fit is the head. If it waits for the pool budget, its shadow time is
# when it will fit at the latest, assuming running jobs use their full run limits. A later job may
# start now only if it ends before the shadow time, or still fits beside the head then. So the head
# is never delayed by jobs behind it. If the head waits for the server's RAM or CPU load (which
# can't be predicted), later jobs may pass it only while it has waited less than $p.starv seconds;
# after that, they may start only if they leave room for it.
def sched_lim: (.timeout_secs // $p.tdef);
def sched_pri: if .priority == "high" then 0 elif .priority == "low" then 2 else 1 end;
def sched_live: .status == "starting" or .status == "running";
def sched_h: (.harness // "claude");
def sched_k: if sched_h == "claude" and ((.provider // "") | tostring) != "" then "provider:\(.provider)" else sched_h end;
def sched_caps: (($p.harness_max // {}) + (if ($p.harness_max // {}).agy == null and ($p.agy_max // 0) > 0 then {agy: $p.agy_max} else {} end));
def sched_cap($h): (sched_caps[$h] // 0);
def sched_hold($h): (($p.holds // {})[$h] // null) | if . != null and (.until // 0) > $p.now then . else null end;
# A queued script step (start --run or followup --run) uses no model: a harness hold doesn't apply,
# except codex's: a script in a codex-agent VM can still spend the ChatGPT plan (the sbx proxy adds
# the login to every request there).
def sched_script: ((if .pending == "start" then .script else .pending_script end) // "") | tostring | . != "";
def sched_deadline: ((.run_log // []) | last) as $r
  | if .status == "running" and $r != null and $r.run == .runs and $r.deadline then $r.deadline
    else ((.started_at // $p.now) + sched_lim) end;
def sched_first_start: ((.run_log // [])[0].started_at) // (if sched_live then .started_at else null end);
# Why the live host can't take $c cpu / $m GB more, "" if it can. $xc/$xm: jobs this plan starts
# that the host doesn't show yet.
def sched_hostwhy($c; $m; $xc; $xm):
  $p.host as $h
  | [ (if $p.minfree > 0 and ($h.mem_avail_gb - $h.recent_mem_gb - $xm - $m) < $p.minfree then
         "host memory: \($h.mem_avail_gb) GB available - \($h.recent_mem_gb + $xm) GB just reserved - \($m) GB for this job < \($p.minfree) GB to keep free"
       else empty end),
      (if $p.maxpct > 0 and ($h.load1 + $xc + $c) > ($h.ncpu * $p.maxpct / 100) then
         "host load: \($h.load1 + $xc) + \($c) cores > \($p.maxpct)% of \($h.ncpu) cores" else empty end) ]
  | join("; ");
def sched_clock($t): $t | strftime("%H:%M UTC");
def sched_plan:
  . as $all
  | ($all | map(select(sched_live))) as $run
  | (reduce ($all[] | select(sched_first_start != null)) as $j ({};
       ($j.chain // $j.id) as $u | .[$u] = ([.[$u], ($j | sched_first_start)] | map(select(. != null)) | min))) as $ustart
  | ($all | map(select(.status == "queued"))
     | map(. + {_key: ($ustart[.chain // .id] // .queued_at)}) | sort_by(sched_pri, ._key, .queued_at, .id)) as $q
  | (reduce $q[] as $j (
       {fc: ($p.pc - ($run | map(.cpus) | add // 0)), fm: ($p.pm - ($run | map(.mem_gb) | add // 0)), xc: 0, xm: 0,
        live: (reduce $run[] as $r ({}; .[$r | sched_k] += 1)), x: {},
        rel: ($run | map({t: sched_deadline, c: .cpus, m: .mem_gb})), head: null, info: [], pos: 0};
       .pos += 1
       | . as $s
       | def start: .fc -= $j.cpus | .fm -= $j.mem_gb | .xc += $j.cpus | .xm += $j.mem_gb
           | .x[$j | sched_k] += 1
           | .rel += [{t: ($p.now + ($j | sched_lim)), c: $j.cpus, m: $j.mem_gb}]
           | .info += [{id: $j.id, position: $s.pos, starts_now: true, waiting_for: null}];
         def wait($why): .info += [{id: $j.id, position: $s.pos, starts_now: false, waiting_for: $why}];
       if $j.cpus > $p.pc or $j.mem_gb > $p.pm then wait("larger than the pool (\($p.pc) cpu / \($p.pm) GB)")
       elif (($j | sched_script | not) or ($j | sched_h) == "codex") and sched_hold($j | sched_k) != null then wait(sched_hold($j | sched_k).reason // "\($j | sched_k) limit reached")
       elif sched_cap($j | sched_k) > 0 and ((.live[$j | sched_k] // 0) + (.x[$j | sched_k] // 0)) >= sched_cap($j | sched_k) then
         wait("harness limit (\($j | sched_k): max \(sched_cap($j | sched_k)) concurrent)")
       else
         ($j.cpus <= .fc and $j.mem_gb <= .fm) as $fitp
         | sched_hostwhy($j.cpus; $j.mem_gb; .xc; .xm) as $hw
         | if .head == null then
             if $fitp and $hw == "" then start
             elif $fitp then .head = {id: $j.id, cpus: $j.cpus, mem: $j.mem_gb, host: true, since: $j.queued_at} | wait($hw)
             else
               ({c: .fc, m: .fm, t: $p.now, r: (.rel | sort_by(.t))}
                | until((.c >= $j.cpus and .m >= $j.mem_gb) or (.r | length) == 0;
                        .r[0] as $x | .t = ([.t, $x.t] | max) | .c += $x.c | .m += $x.m | .r = .r[1:])) as $sh
               | .head = {id: $j.id, cpus: $j.cpus, mem: $j.mem_gb, host: false, t: $sh.t, sc: ($sh.c - $j.cpus), sm: ($sh.m - $j.mem_gb)}
               | wait("pool budget")
             end
           elif ($fitp | not) then wait("pool budget")
           elif $hw != "" then wait($hw)
           elif .head.host | not then
             if $p.now + ($j | sched_lim) <= .head.t then start
             elif $j.cpus <= .head.sc and $j.mem_gb <= .head.sm then .head.sc -= $j.cpus | .head.sm -= $j.mem_gb | start
             else wait("pool budget: behind \(.head.id), which starts by about \(sched_clock(.head.t)); this job would delay it") end
           elif $p.now - .head.since < $p.starv then start
           elif $j.cpus <= .fc - .head.cpus and $j.mem_gb <= .fm - .head.mem
                and sched_hostwhy($j.cpus + .head.cpus; $j.mem_gb + .head.mem; .xc; .xm) == "" then start
           else wait("behind \(.head.id), which waits for the server's RAM or CPU load") end
       end)) as $s
  # Estimated start of the jobs that wait: each one at the first time it fits for its whole run
  # limit next to the running jobs and those placed before it, assuming every job uses its full
  # limit. Jobs waiting for the server's RAM/CPU load get none (that can't be predicted).
  | def usage($iv; $t): [$iv[] | select(.s <= $t and $t < .e)] | {c: (map(.c) | add // 0), m: (map(.m) | add // 0)};
    def fits($iv; $t; $l; $c; $m):
      ([$t] + [$iv[].s | select(. > $t and . < $t + $l)]) | all(.[]; usage($iv; .) as $u | ($u.c + $c <= $p.pc and $u.m + $m <= $p.pm));
    def cap_fits($h; $hiv; $t; $l):
      ([$t] + [$hiv[].s | select(. > $t and . < $t + $l)]) | all(.[]; . as $x | ([$hiv[] | select(.s <= $x and $x < .e)] | length) < sched_cap($h));
    ($q | map({key: .id, value: .}) | from_entries) as $byid
  | (reduce $s.info[] as $e ({iv: [$run[] | {s: $p.now, e: sched_deadline, c: .cpus, m: .mem_gb}],
                                hiv: (reduce $run[] as $r ({}; .[$r | sched_k] += [{s: $p.now, e: ($r | sched_deadline)}])), out: []};
       $byid[$e.id] as $j | ($j | sched_lim) as $l
       | if $e.starts_now then
           .iv += [{s: $p.now, e: ($p.now + $l), c: $j.cpus, m: $j.mem_gb}]
           | .hiv[$j | sched_k] += [{s: $p.now, e: ($p.now + $l)}]
           | .out += [$e + {eta: $p.now}]
         elif ($e.waiting_for | test("^host|^larger|server|limit reached")) then .out += [$e + {eta: null}]
         else .iv as $iv | ($j | sched_k) as $h | (.hiv[$h] // []) as $hv
           | (sched_cap($h) > 0) as $cap
           | ([$p.now] + [$iv[].e | select(. > $p.now)] + (if $cap then [$hv[].e | select(. > $p.now)] else [] end)
              | unique | map(select(fits($iv; .; $l; $j.cpus; $j.mem_gb) and (($cap | not) or cap_fits($h; $hv; .; $l)))) | first) as $t
           | .out += [$e + {eta: $t}]
           | if $t then
               .iv += [{s: $t, e: ($t + $l), c: $j.cpus, m: $j.mem_gb}]
               | .hiv[$h] += [{s: $t, e: ($t + $l)}]
             else . end
         end)).out
  | {generated_at: $p.now, head: ($s.head | if . then .id else null end), queue: .};
sched_plan
