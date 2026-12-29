# Cloud sandboxes: `ap start --cloud`

Runs a job in a [Docker cloud sandbox](https://docs.docker.com/sandboxes-cli/cloud/) instead of on your computer or
the pool server. Everything else is as with [`--local`](LOCAL.md): the record, the brief, the snapshot of your code and
the branch `sandbox/agent/ID` stay on your computer, and the job's id starts with `l-`.

**It costs money, and your code is sent to Docker's servers.** When your Docker credit is used up, sandboxes keep
running and Docker bills your account; there is no command that shows what is left. So `ap` has its own budget, and
`--cloud` is off until you set it. **To spend no compute credit at all, use
`--type included`** (small and slow, see [below](#the-included-sandbox-no-compute-cost)). Agents: the server comes first; when to use the cloud is in
[AGENTS.md](AGENTS.md#cloud-sandboxes---cloud).

```bash
ap local set CLOUD_BUDGET 5                                         # dollars a month; turns --cloud on
ap start --cloud --desc "Fix the parser" --brief-file brief.md     # prints an id like l-20260101-120000-ab12
ap wait l-20260101-120000-ab12 --timeout 540                       # gets the result AND stops the sandbox
git diff HEAD...sandbox/agent/l-20260101-120000-ab12               # review its branch
ap delete l-20260101-120000-ab12 --remote-branch
ap cloud                                                           # spent and reserved this month, what runs
```

**Wait for your jobs.** A cloud sandbox goes on running, and costing, after its agent is done. It stops when `ap` sees that
the run has ended (`wait`, `result`, `list`, ...) and otherwise at its deadline.

## Setup
1. Install `sbx` 0.57 or later and sign in with `sbx login`, with a Docker account that has a
   [Docker Sandboxes subscription](https://docs.docker.com/subscription-billing/plans/docker-sandboxes/).
2. `ap local set CLOUD_BUDGET 5`: what `ap` may spend on compute in a month.
3. Logins. The cloud has a secret store of its own.
   - Claude: `ap local login`, as for local sandboxes (the token stays in a file on your computer and is given to the
     agent's process).
   - Codex: `sbx --cloud secret set openai --oauth`, in your own terminal. Don't store an API key: it bills your API account.
4. If the sandbox can't reach a host it needs: cloud sandboxes follow your account's cloud network policy, not the one of
   your computer (`sbx --cloud policy init balanced`).
5. `ap cloud` shows whether the account works, the logins and the month.

## Options
As for `--local` (`--model`, `--effort`, `--setup-file`, `--brief-file`, `--include-untracked`, `--run`, `--desc`,
followups with `--fresh`), except:

| | Cloud |
|---|---|
| Agents | `claude` (default) and `codex`; `--run`. Not yet `vibe` or `agy`: their kits are untested there. |
| Size | `--type micro\|small\|medium\|large\|xl\|included` (default `small`); no `--profile`, `--cpus`, `--mem` |
| Run limit | 1 hour, `--timeout SECS`, at most 6 hours. It counts wall time, also while the sandbox was paused. |
| At the same time | one cloud job (`CLOUD_MAX_JOBS`), counted apart from local ones |

**No flows.** Flows run on the pool server, so a cloud job can't be a step of one, and `--after`, `--until` and queued
followups don't work either. A cloud job is not a one-off, though: `ap followup` continues in the same sandbox and
conversation. For build, review and fix, the calling agent starts each job itself and passes on the result, and the
computer has to stay on. Anything that should run as a flow belongs on the server.

## Costs

| `--type` | CPUs / memory | per hour | booked for one run with the 1 h limit |
|---|---|---|---|
| `micro` | 1 / 2 GB | $0.07 | $0.09 |
| `small` | 2 / 4 GB | $0.14 | $0.18 |
| `medium` | 4 / 8 GB | $0.28 | $0.35 |
| `large` | 8 / 16 GB | $0.56 | $0.70 |
| `xl` | 16 / 32 GB | $1.12 | $1.40 |
| `included` | 1 / 2 GB | no compute charge: [one per account](#the-included-sandbox-no-compute-cost) with sbx+ | $0.00 |

Billed by the second while a sandbox runs; a stopped one costs no compute. If Docker's prices change:
`ap local set CLOUD_PRICES "small=0.15 xl=1.20"`.

## The included sandbox (no compute cost)
The sbx+ subscription includes **one** cloud sandbox of type `included`, which may run 24/7 without any compute charge.
Every other type uses up your compute credit, and then costs money. `ap` takes `small` unless you say otherwise, so:

```bash
ap start --cloud --type included --desc "Fix the typos in the docs" --brief-file brief.md   # one job
ap local set CLOUD_TYPE included      # or: always, unless a job says --type
ap local set CLOUD_BUDGET 0           # and refuse every type that costs something
```

- **It is very small**: 1 CPU, 2 GB of memory, no swap, about 9 GB of free disk (measured 2026-12-29). Good for text and
  small code changes, scripts, a review of a diff. Not for builds, large test suites, browsers or anything with a
  database: they run out of memory or take very long (agent-pool's own test suite is too much for it).
- **One per account, and a stopped one still counts.** `ap` keeps a job's sandbox for followups, so the next job can only
  use it after `ap delete ID`; `ap` says which job has it. All computers of the account share it.
- **No hosted models in it**: `--provider docker` needs a paid type; Docker refuses the combination. Claude and Codex
  use your own login as usual, and their tokens count there.
- `ap` ends its jobs at the run limit (at most 6 hours) here too. For something that runs permanently, use `sbx` itself:
  `sbx --cloud create --type included claude`. It has no deadline then, and `ap` can't use the place meanwhile.
- Docker doesn't say what storage or traffic of it could cost; its fair use rules allow charges for excessive use.

## Docker's hosted models
Docker also serves open models, paid per token from an inference credit of its own (the sbx+ plan includes some each
month). `--provider docker` runs Claude Code on one of them in a cloud sandbox. No other login is needed, and the job gets
no Claude token.

```bash
ap local set CLOUD_MODEL_BUDGET 10      # dollars a month; turns --provider docker on
ap start --cloud --provider docker --model glm-5.3-flash --type micro --desc "Fix the parser" --brief-file brief.md
```

| `--model` | input / cached input / output, dollars per million tokens (2026-12-29) |
|---|---|
| `glm-5.3-flash` (default) | 0.15 / 0.03 / 0.50 |
| `deepseek-v4.1-flash` | 0.30 / 0.007 / 1.20 |
| `glm-5.3` | 1.40 / 0.14 / 4.40 |
| `kimi-k3.1-pro` | 2.00 / 0.20 / 10.00 |

New model or price: `ap local set CLOUD_MODELS "glm-5.3-flash=zai-org/glm-5.3-flash=0.15/0.03/0.50"` (name, Docker's id,
the three prices; several with a space between).

- **The budget is separate** from `CLOUD_BUDGET`, which pays for the sandbox. Both must have room.
- **Each run has a cap**, `CLOUD_MODEL_RUN` ($1), or what is left of the month if that is less. It is reserved before the
  run. `ap` adds up the tokens while the agent works and ends the run at the cap; commits are kept. The last requests can
  go a little over it.
- After the run the tokens it reported are counted, at the prices above. A run that was stopped, timed out or hit its cap
  reports none: then the whole cap counts, or what `ap` had added up if that is more. A run that was refused before it used
  anything counts as nothing.
- Docker says that its models stop when the credit is used up. That doesn't hold if you turned on automatic top-ups in
  Docker's console, and no command shows the balance.

## What the protection does
- **Nothing without a budget.** Each start, and each followup, first writes its worst case (price × (run limit +
  15 minutes)) into `~/.agent-pool/cloud.ledger`. It is refused if what was spent this month, plus everything reserved,
  plus this, is more than `CLOUD_BUDGET`. After the run only the time it actually took is counted.
- **A restart is booked for the most it could get.** Before a stopped sandbox is started (followup, or collecting a
  result), `ap` books the longest it was booked for before (sbx gives a restarted sandbox its full time again, not what
  was left), at least one hour, plus 2 minutes, and lowers it to the real deadline
  right after. So a short followup or a collection needs that much room in the budget for a moment.
- **A hard end.** Every sandbox is made with a deadline (`--ttl`, `--on-timeout stop`): run limit + 15 minutes. It holds
  if `ap` is killed or your computer is off. A followup extends it only as far as what is booked.
- **A booking ends early only on proof:** sbx lists the sandbox as stopped, or `ap` removed a sandbox it had seen.
  "Stopped" within 2 minutes of a start that `ap` could not follow is no proof: that start may still be on its way.
  "Not listed" is no proof (a create that is still on its way, another Docker account, removed by hand): the booking
  then stays until its deadline and is counted in full. An answer `ap` can't read completely counts as "don't know".
- **One booking, one job.** `CLOUD_MAX_JOBS` counts open bookings, so also a sandbox whose stop is not confirmed or
  whose start failed. `ap cloud` shows them. (The short start that collects a result is not refused by this limit.)
- **Looking is free.** `list`, `status`, `logs`, `cloud`, and `result` of a finished job never start a stopped sandbox.
- **One exception, booked like any other:** if the deadline stopped a sandbox before `ap` collected the result,
  `wait`, `result`, `fetch`, `followup`, `stop` or `delete` starts it once (refused if the budget has no room for it) and
  stops it right afterwards. A run that was suspended in the middle is ended by the first command after the start.
- **Failed starts** remove their sandbox. If sbx said the create failed, `ap` removes nothing by name: it stops what is
  listed under it and keeps the job on record (`ap delete ID` removes it). Once a launch was sent, the sandbox is never
  removed without looking for the agent's work, also when the reply got lost.

## What it does not cover
- `ap` counts **only its own jobs, started from this computer**. Your own `sbx --cloud` sandboxes, other computers,
  sandboxes, schedules and triggers of Docker's web console, and anything Docker bills besides compute are not counted.
  The web console has the real balance.
- A stopped sandbox that you start yourself, or whose deadline you extend (`sbx` or the web console), runs time that is in
  no booking. `ap cloud` lists sandboxes that run without one.
- Months are calendar months (UTC). Docker's billing cycle starts on the day you subscribed.
- The ledger is the memory: if you delete it, the count starts at zero.
- The deadline is Docker's to enforce. A wrong clock on your computer makes `ap` refuse new sandboxes.

## Safety
The same as [local sandboxes](LOCAL.md#safety): the sandbox gets a copy of your repository and gives back a git bundle;
no GitHub credentials (a `github` secret in the cloud store refuses the start, unless `ALLOW_GITHUB yes`); the branch is
code written by an agent, so review it. In addition, your code and the Claude token are on Docker's servers while the
sandbox exists. `ap delete` removes the sandbox.

## Problems
- **`cloud sandboxes can't be used: ... subscription`**: subscribe, or sign in (`sbx login`) with the account that has.
- **`one included cloud sandbox`**: another job has it. Delete that job when you have its result, or take a paid type.
- **`over the cloud budget`**: wait for running jobs (`ap cloud`), take a smaller `--type` or `--timeout`, or raise the budget.
- **`already running or still booked`** although nothing runs: a failed start or a sandbox you removed by hand is booked
  until its deadline (at most 6¼ hours). Wait, or if you are sure that it is gone: `ap local set CLOUD_MAX_JOBS 2`
  (the money stays counted either way).
- **`sbx has not confirmed that ... stopped`**: check `ap cloud` a bit later, or `sbx --cloud stop NAME`. The reservation
  ends once sbx shows the sandbox as stopped or gone.
- **`could not read the deadline`** or **`does not show the new sandbox as running`**: your `sbx` answers in a form `ap`
  doesn't understand. Nothing is started then; please report it with the text `ap` shows.
- **A run stopped early as `interrupted`**: the setup took so long that the deadline came first. The commits are kept;
  `ap followup` continues.
