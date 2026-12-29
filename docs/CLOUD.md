# Cloud sandboxes: `ap start --cloud`

Runs a job in a [Docker cloud sandbox](https://docs.docker.com/sandboxes-cli/cloud/) instead of on your computer or
the pool server. Everything else is as with [`--local`](LOCAL.md): the record, the brief, the snapshot of your code and
the branch `sandbox/agent/ID` stay on your computer, and the job's id starts with `l-`.

**It costs money, and your code is sent to Docker's servers.** When your Docker credit is used up, sandboxes keep
running and Docker bills your account; there is no command that shows what is left. So `ap` has its own budget, and
`--cloud` is off until you set it. Agents: use it only when the user asks for it.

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

## Costs

| `--type` | CPUs / memory | per hour | booked for one run with the 1 h limit |
|---|---|---|---|
| `micro` | 1 / 2 GB | $0.07 | $0.09 |
| `small` | 2 / 4 GB | $0.14 | $0.18 |
| `medium` | 4 / 8 GB | $0.28 | $0.35 |
| `large` | 8 / 16 GB | $0.56 | $0.70 |
| `xl` | 16 / 32 GB | $1.12 | $1.40 |
| `included` | | no compute charge (one sandbox, only with the paid plan) | $0.00 |

Billed by the second while a sandbox runs; a stopped one costs no compute. If Docker's prices change:
`ap local set CLOUD_PRICES "small=0.15 xl=1.20"`.

## What the protection does
- **Nothing without a budget.** Each start, and each followup, first writes its worst case (price × (run limit +
  15 minutes)) into `~/.agent-pool/cloud.ledger`. It is refused if what was spent this month, plus everything reserved,
  plus this, is more than `CLOUD_BUDGET`. After the run only the time it actually took is counted.
- **A hard end.** Every sandbox is made with a deadline (`--ttl`, `--on-timeout stop`): run limit + 15 minutes. It holds
  if `ap` is killed or your computer is off. A followup extends it only as far as what is booked.
- **Only sbx's word ends a booking.** Until sbx confirms that a sandbox is stopped or gone, the whole reservation stays
  counted, with a warning. An answer `ap` can't read counts as "don't know", never as "stopped".
- **Looking is free.** `list`, `status`, `logs`, `cloud`, and `result` of a finished job never start a stopped sandbox.
- **One exception, booked like any other:** if the deadline stopped a sandbox before `ap` collected the result,
  `wait`, `result`, `fetch`, `followup`, `stop` or `delete` starts it once (refused if the budget has no room for it) and
  stops it right afterwards. A run that was suspended in the middle and is past its limit is ended.
- Starts that fail or are killed remove their sandbox, or stay on record for `ap cloud`.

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
- **`over the cloud budget`**: wait for running jobs (`ap cloud`), take a smaller `--type` or `--timeout`, or raise the budget.
- **`sbx has not confirmed that ... stopped`**: check `ap cloud` a bit later, or `sbx --cloud stop NAME`. The reservation
  ends once sbx shows the sandbox as stopped or gone.
- **`could not read the deadline`** or **`does not show the new sandbox as running`**: your `sbx` answers in a form `ap`
  doesn't understand. Nothing is started then; please report it with the text `ap` shows.
- **A run stopped early as `interrupted`**: the setup took so long that the deadline came first. The commits are kept;
  `ap followup` continues.
