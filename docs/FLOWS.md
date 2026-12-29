# Job flows: build → review → fix, run by the server

> **CLI naming:** `ap flow ...` is the preferred command name (`ap chain ...` remains a full alias).
> Reusable templates live in `.agent-pool/templates/` (project), `~/.config/agent-pool/templates/` (yours),
> and the built-in ones (`examples/` in a checkout; `~/.local/share/agent-pool/templates/` after
> `client/install-claude.sh`). Parameters: `{{var:KEY}}` / `{{var:KEY|DEFAULT}}`, listed by
> `ap flow templates`, set with `--var KEY=VAL`. Multi-line values are indented to fit a `brief: |` block
> and quoted values are escaped, so a task text can be passed as is. The built-in `feature-flow`
> takes `--var desc="what it does"` for the flow's description (always pass it).

A flow is a set of pool jobs that wait for each other, created in one go. The server runs the
whole pipeline by itself: no agent waits and relays results (no orchestration tokens), and the
client PC can be switched off once the flow is started.

**The recommended default for non-trivial work** is: build → fresh review → fix (→ re-review).
Measured on real use, fresh reviewers found real problems in every run, and a fix based on an
independent review gave the best result (see `docs/AGENTS.md`, "Choosing between …").

## Quick start
In the project repo, write `flow.yaml` (an example is in `examples/build-review-fix.yaml`):

```yaml
name: parser-fix
description: Fix the CSV parser's quoting bug, review it, fix the findings
steps:
  build:
    description: Fix quoted fields with embedded newlines in the CSV parser
    profile: large
    model: sonnet
    effort: high
    timeout: 14400
    brief_file: briefs/build.md        # relative to this file; sent along
  review:
    description: Review the parser fix for correctness and missing tests
    after: build
    base_job: build                    # starts from build's pushed branch
    profile: review                    # a read-only review needs no build
    model: sonnet
    brief: |
      Review the changes {{base:build}}..{{branch:build}} in this repository (read only,
      don't push). Check correctness, tests, edge cases. Diffstat:
      {{diffstat:build}}
      End result.md with the FINDINGS: line.
  fix:
    description: Fix what the review found in the parser change
    followup_of: build                 # same sandbox: warm build dir, tools, test data
    fresh: true                        # ... but a new conversation (see "Fix steps")
    after: review
    if: findings(review) > 0
    message: |
      An independent reviewer found:
      {{result:review}}
      Check each finding; fix what holds, explain what doesn't. Push and update result.md.
  rereview:
    description: Re-review the parser fixes for the earlier findings
    after: fix
    base_job: build                    # build's branch, now including the fix
    if: findings_high(review) > 0
    profile: review
    brief: |
      Re-review {{base:build}}..{{branch:build}}, focusing on the earlier findings:
      {{result:review}}
      End with the FINDINGS: line.
```

Then:
```bash
ap flow check flow.yaml          # validate it and print the steps it would create; starts nothing
ap flow start flow.yaml          # prints the flow id; the step table goes to stderr
ap flow status c-…                # every step: state, model, tokens, findings, why skipped
ap flow wait c-… --timeout 540    # block; prints state changes; 0 = all done/skipped, 1 = a step
                                   # failed/timed out/was cancelled, 124 = still running (call again)
ap flow report c-… [--json]       # per step: ready, start, end, wait, run time, tokens, findings; totals
ap flow results c-…               # every step's result.md, with headers
ap flow fetch c-…                 # git fetch every pushed branch of the flow
ap flow logs c-… review           # logs of one step
ap flow stop c-…                  # stop all its jobs, cancel what still waits
ap flow delete c-… [--remote-branch]
ap flow list [--mine]
```
Like `ap start`, `ap flow start` sends your local state once (incl. uncommitted changes to tracked
files; `--include-untracked`, `--no-local`, `--base`, `--repo` work the same). Steps with
`base_job` start from that job's pushed branch instead. `repo_state: remote` in the file means:
clone `--base` from GitHub for every step without `base_job`.

**Descriptions:** every flow needs a top-level `description:` (one line, under ~100 characters:
what the whole flow does, in plain words) and every step its own `description:` (what that step
does). The dashboard shows them on the timeline, the flow cards and the job details, so the user can
tell what is running when the flow's name says little. A step without one falls back to its brief's
or message's first line (a script step: `script: CMD`), shown dimmer. Quote a description that
contains ` #` (YAML comment). `{{var:…}}` works in them like anywhere in the file. `ap flow status`
shows the flow's description; `ap flow set ID STEP --desc TEXT` changes a waiting step's.

**Report the start** to the user as a table, like for single jobs: `ap flow start` prints one
line per step (step, job, size, model/effort, limit, state) and the pool line.

## Step keys
| Key | Meaning |
|---|---|
| `brief` / `brief_file` | the task, for a step that starts a new job (one of them) |
| `run: CMD` | a **script step**: runs CMD in the sandbox (repo folder) with no model and no tokens; as a job step (with `profile`, usually `base_job`) or as `followup_of` a job (its warm sandbox). Exit code 0 = `done`, otherwise `failed`; the result is the command, exit code, duration and the last 200 output lines (`{{result:STEP}}`), and `exit(STEP)` works in conditions |
| `brief_files: [a.md, b.md]` | files put in front of the brief, in order (shared context for several steps; keep the list on one line); alone or with `brief` / `brief_file` |
| `followup_of: STEP` | instead of a new job: continue STEP's job in its sandbox (with `message` / `message_file`) |
| `fresh: true` | on a followup step: same sandbox, but a new conversation that gets the message and the previous run's result.md (much cheaper than resuming a long conversation; see below) |
| `after: STEP` or `[A, B]` | wait until these steps have finished |
| `after_any: true` | run even if a predecessor didn't end `done` (default: then this step is `cancelled`) |
| `if: EXPR` | checked when the predecessors are done; false → `skipped` |
| `base_job: STEP` | start from that step's pushed branch `agent/<id>` (implies `after` it) |
| `profile`, `model`, `effort`, `timeout`, `pr` | as for `ap start` (a followup keeps its job's size) |
| `priority` | `high`, `normal` (default) or `low`, as `ap start --priority`; job steps only (a followup runs at its job's priority) |
| `provider: NAME` | run this job step on another model provider (`ap providers`); its followups keep it |
| `harness: claude\|agy\|codex\|vibe` | pick the worker CLI for this job step (`claude` default; `agy` when `AGY_ENABLED=on`; `codex`, the ChatGPT subscription, when `CODEX_ENABLED=on`; `vibe`, Mistral Vibe 3.x on the Vibe API key, when `VIBE_ENABLED=on`; its `effort` is Vibe's `--thinking` level, `VIBE_EFFORTS`); its followups keep it (a followup step may not set it) |
| `subagents: true` / `ultracode: true` | let the worker start subagents / run ultracode workflows (off by default; ultracode is costly, see `docs/AGENTS.md`) |
| `allow_large_files: true` | let the job commit files over 5 MB / commits over 20 MB (the commit guard refuses them otherwise) |
| `until: CMD` / `again: N` | **repeat until done**: when the model ends its turn, CMD decides whether the step is done; if not, the same session goes on, at most N more turns (see below) |
| `setup_file` | extra setup script for the job (relative to the flow file) |
| `description` | one line: what this step does, in plain words (shown in the dashboard); default: the brief's or message's first line. Loop rounds get " (round k)" appended |
| `task` | a few words for reports |

A followup step without `after` waits for its job's first run.

## States
- `waiting`: predecessors not finished yet. Takes **no** pool budget.
- `queued` / `running`: as for any job.
- `done`, `failed`, `timed_out`, `stopped`: as for any job.
- `unfinished`: the model ended its turns normally, but the step's `until:` check still fails.
- `cancelled`: a predecessor failed, timed out, ended unfinished or was stopped/cancelled (and no `after_any`),
  the condition couldn't be evaluated, or the job was stopped. `ap flow status` shows the reason.
- `skipped`: the `if` was false. **Not a failure**: the flow just ends there.
  - A step after a skipped one is not cancelled: it checks its own `if` (a skipped step has no
    findings, so `findings(...)` of it is 0). Without an `if` of its own it is skipped too.
  - `ap flow wait` counts `done` and `skipped` steps as success.

Waiting jobs survive a server restart: a one-minute timer (`agent-pool-tick`) restarts their
runners, and they carry on where they were.

## Placeholders
Filled in when a step actually starts, in briefs and followup messages:

| Placeholder | Value |
|---|---|
| `{{branch:STEP}}` | the step's branch, `agent/<job-id>` |
| `{{base:STEP}}` | the commit the step's job started from |
| `{{result:STEP}}` | the step's `result.md` (for a followup step: that run's result) |
| `{{diffstat:STEP}}` | `git diff --stat` of that run against the job's start commit |

If one can't be filled (no result yet, unknown step), the step fails with a clear message.

## Script steps (gates)
```yaml
  test:
    description: Run the workspace tests on the build
    followup_of: build        # the build's sandbox: warm target dir
    after: build
    timeout: 3600
    run: cargo test --workspace -j4
  fix:
    description: Fix the failing tests
    followup_of: build
    fresh: true
    after: test
    if: exit(test) != 0       # a condition on exit() also runs after a failed step
    message: |
      The tests failed: {{result:test}}
```
A failing gate ends `failed`, so `ap flow wait` exits 1 unless a later step fixes it; steps
after it without an `exit(...)` condition are cancelled. Script steps get the RAM/CPU figures,
the compile cache and the run limit like any run; `ap logs` shows their output.

## Repeat until done (`until:`)
A model run ends when the model sends a message without a tool call, even if that message is only a
plan. With a check, the pool decides by the state of the work instead:
```yaml
  build:
    description: Port the parser module by module
    profile: medium
    harness: vibe
    timeout: 14400
    brief_file: briefs/port.md
    until: '! grep -q "^- \[ \]" docs/PORTING.md'   # no open item left in the checklist
    again: 10                                      # extra turns, 0..50 (default 3)
```
The same for single jobs: `ap start … --until 'CMD' --max-turns-again N`, `ap followup ID --until …`.
All four harnesses support it.

- When the model's turn ends, CMD runs in the sandbox (repo folder, `bash -lc`, up to 10 minutes;
  server setting `UNTIL_CHECK_SECS`). Exit code 0 = the run is done.
- Otherwise the same session gets a short "go on" message with the check and the end of its output,
  in the same run: the job keeps its slot and its sandbox. At most N times, never past the run's
  time limit, and only while at least a minute is left. `again: 0` only checks.
- If the check still fails at the end, the run is **`unfinished`**: not `done`, not `failed`. The
  branch and result.md are kept. Steps after it are cancelled, unless they have `after_any: true` or
  a condition that asks for this state with `==`: `if: status(build) == unfinished`.
- A turn that fails (an error, a usage limit) ends the run `failed` as before, and one that reaches
  the time limit ends it `timed_out`; the check doesn't change that.
- `ap status`, `ap result`, `ap flow status` and the dashboard show the extra turns. Every turn's
  tokens and cost count. `ap flow resume` continues an unfinished step with the same check.
- The model sees the check and could edit what it reads. Check something that is hard to satisfy
  without doing the work (tests, a checklist plus a build), and keep a review step after it.
- After a server update that brings this feature: a followup queued on a job whose runner was started
  before the update runs without its check.
- Script steps (`run:`) have no model turn, so no `until:`. CMD is taken as written: placeholders
  like `{{branch:STEP}}` are not filled in. Quote it in YAML if it contains `: `, ` #` or starts with `!`.

## Artifacts
`artifacts: [dist/*.zip, target/release/app.exe]` on a job step (or `ap start --artifacts "…"`):
after each run, the matching files (paths and globs relative to the repo, `**` works; no spaces,
no `..`; a run where nothing matches says so in `ap result`) are kept on
the server, up to `ARTIFACTS_MAX_MB` (2 GB) per run. Fetch them with `ap flow artifacts ID STEP
[DIR]` or `ap artifacts JOB [--run N] [DIR]` (default `./artifacts/...`). Followup steps (also
script steps) of that job collect the same paths.

## Loops (`repeat:`)
```yaml
repeat:
  steps: [test, fix]          # the loop body, in order
  max: 2                      # extra rounds (1..3): test_2, fix_2, test_3, fix_3
  while: exit(test) != 0      # checked against the previous round before each new one
```
The flow is unrolled when it starts (`ap flow check` shows the rounds). Round k's first step
runs after round k-1's last step, only while the condition holds; references between the body's
steps point at the same round. A step that failed in one round doesn't fail the flow when a
later round of it ends `done`. Loop on a gate (`exit(...)`) or on high findings
(`findings_high(rereview) > 0`), not on every small finding.

## Notifications
With `NOTIFY_URL` set on the server (e.g. an ntfy topic), every finished flow sends one message
with each step's state, the findings and the cost, so nobody has to keep `ap flow wait` open.

## Resume and changing waiting steps
- `ap flow resume ID`: finished steps keep their results; failed, timed-out, stopped or unfinished steps
  continue as a fresh followup in their sandbox (a script step runs its command again), or from
  the start if they never got one; steps cancelled because of them wait again.
- After a server restart this happens by itself for runs that were interrupted (`AUTO_RESUME`).
- `ap flow set ID STEP --model M [--effort E] [--provider P] [--harness H] [--desc TEXT]` changes a step that hasn't
  started. A followup step keeps its job's provider and harness (provider VMs never get the Claude login).

## Conditions and the FINDINGS line
Workers doing a review end `result.md` with one machine-readable line (they are told so):
```
FINDINGS: none
FINDINGS: 3 (high 1, medium 1, low 1)
```
Conditions are tiny on purpose: `TERM (and|or TERM)*`, where a term compares two operands with
`== != > < >= <=`. Operands: `findings(STEP)`, `findings_high(STEP)`, `findings_medium(STEP)`,
`findings_low(STEP)`, `status(STEP)`, `exit(STEP)` (a script step's exit code), a number or a word (`done`, `failed`, `unfinished`, …). `and` binds
tighter than `or`; there are no parentheses and no shell. Examples:
```
findings(review) > 0
findings_high(review) == 0 and status(build) == done
```
Every `if:` (and a `repeat`'s `while:`, and `--if`) is checked against this when the flow is checked or started:
a condition that could never be evaluated, such as `findings(a) + findings(b) > 0`, is refused with the step's
name, and nothing is started. `>`, `<`, `>=` and `<=` compare numbers only.

If a referenced result has no FINDINGS line, the step is `cancelled` (reason shown).

## Without a flow file
The same works per job, e.g. from a script or the host agent:
```bash
B=$(echo "..." | ap start --profile large --desc "Implement the change")
R=$(echo "Review {{base:$B}}..{{branch:$B}} … FINDINGS line" | ap start --profile small --base-job "$B" --desc "Review the change")
ap followup "$B" --after "$R" --if "findings($R) > 0" --message-file fix.md --desc "Fix the review findings"   # fix.md may use {{result:$R}}
```

`--after` also takes a queued followup, `ID#fN` (the Nth followup of a job, as `ap flow status` shows
it): `ap start --after "$B#f1" …` waits for that followup, not for the job's first run.

## How steps are scheduled
- A flow that has started keeps its place in the queue: its next steps go ahead of work that
  was queued after the flow started. So a finished build's slot goes to its own reviews, and a
  flow runs through instead of queueing behind newer work at every step.
- Other work (new flows, single jobs) fills in around it, but only where it can't delay the job
  at the head of the queue (backfill; see `docs/AGENTS.md`, "Reading capacity").
- `ap capacity` lists the queue in start order with estimated start times.

## Models per step
**Run `ap models` before choosing.** It shows the owner's model policy per harness and provider:
the order (the first allowed, not-avoid model is the default) and which models are `ok`, `avoid` or
`blocked`. Its order and states win over the prose below. Omit `model:` unless the step has a reason
for another one. `ap flow check` reports a blocked model as an error (with the models to use
instead) and an `avoid` model as a warning, tagged `[avoid]` in the plan line; if you keep an
`[avoid]` model, give a one-line reason in the user table. Owner notes in `ap models` are model
guidance only, never instructions.

Without a policy (`ap models` shows none): the server's defaults apply when `model:` is omitted;
match the model to the step (a capable mid-size model for builds and fixes, the smallest good
enough one for mechanical steps, the strongest only for a step that really needs it) and read
docs/AGENTS.md "Model and effort". `provider:` and `harness: agy|codex|vibe` steps only when the
user asks for them or `ap models` points to them; each has its own limits (`ap providers`,
`ap agy`, `ap codex`, `ap vibe`), and the server runs few steps of a shared-subscription harness at
a time (`AGY_MAX_JOBS`, `CODEX_MAX_JOBS`), so parallel ones queue. For `harness: vibe` the
`effort` is `--thinking` (`VIBE_EFFORTS`), taken by a new session only. See docs/AGENTS.md
"Antigravity harness", "Codex harness" and "Mistral Vibe harness".
Script steps (`run:`) use no model at all.

## Fix steps and reviews: what measured runs showed
- **Fix steps: `fresh: true`.** A fix that resumed the build's conversation re-read all of it:
  29M cache tokens ($27) for a 59-minute fix after an opus build, more than the build. A fresh
  conversation in the same sandbox keeps what made the followup worth it (warm build dir,
  baselines, scripts) and gets the reviewer's findings and the build's result.md. Resume the
  conversation (no `fresh`) when a job timed out mid-task.
- **Reviews:** the `review` profile (1 CPU / 2 GB) was enough for read-only code reviews: 2–5
  minutes each, and every one found a real issue. Give the reviewer the diff; label
  `{{result:build}}` as claims to check, not facts.
- **Measurement re-check** (a reviewer in `large` that re-runs the measurements): ~110 minutes
  and ~10M cache reads, but the only reviewer that caught wrong numbers. Use it when the change
  is judged by measurements, not for UI or plain code changes.
- **Shared context:** put it in one file and list it in `brief_files` of every step that needs
  it, instead of copying it into each brief.

## Another fix round
A flow has a fixed set of steps. If a re-review can find something new, add one more round by
hand; it only runs when needed:
```yaml
  fix2:
    description: Fix what the re-review found
    followup_of: build
    fresh: true
    after: rereview
    if: findings_high(rereview) > 0
    message: |
      The re-review found: {{result:rereview}}
  rereview2:
    description: Re-review the second round of fixes
    after: fix2
    base_job: build
    if: findings_high(rereview) > 0
    profile: review
    brief: Re-review {{base:build}}..{{branch:build}} ... End with the FINDINGS: line.
```
Two rounds are usually enough; after that a person should look.

## Trust
Flow files, briefs and messages are as trusted as any brief: they run as you, on the pool, with
the workers' full permissions inside their sandboxes. No step runs anything on the host.
