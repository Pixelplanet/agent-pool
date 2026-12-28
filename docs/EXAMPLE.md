# What happens when an agent uses agent-pool

You normally don't type any of this: your agent does. This page shows everything it writes and runs, and what agent-pool
turns that into, for one job and for a flow.

## One job
**1. The agent writes a brief.** The worker sees only this text and the repository, nothing of the conversation:
```
Add a function `unslug(text)` to slug.py that turns dashes back into spaces.
Add one unittest for it in test_slug.py. Verify with: python3 -m unittest -v
Only touch these two files.
```

**2. It starts the job, waits, and looks at the result:**
```bash
ap start --profile small --model haiku --desc "Add unslug() with a test" --brief-file brief.md
ap wait j-20260101-120000-ab12 --timeout 540
ap fetch j-20260101-120000-ab12                      # the branch, to review and merge
ap delete j-20260101-120000-ab12 --remote-branch     # when done
```
With `--local` instead of `--profile small`, the same job runs in a sandbox on your own computer ([LOCAL.md](LOCAL.md)).

**3. agent-pool does the rest.** These are the `sbx` commands of a local job, recorded from a real run (shortened: `ID` is the job's
id, and a few checks are left out). A job on the server goes through the same stages.

| `sbx` command | What it does |
|---|---|
| `sbx create --name ap-ID --cpus 2 --memory 4g --skills off claude` | makes a VM with the agent's CLI in it, and no folder of the host |
| `sbx run -d --name ap-ID` | keeps it running with nobody connected |
| `sbx exec -i ap-ID bash -c "… tar -xf -"` | copies in the repository, the brief, the worker rules and the scripts |
| `sbx exec -e BRANCH=agent/ID … ap-ID bash bootstrap.sh` | unpacks the repository on its own branch, runs the project's `.agent-pool/setup.sh` |
| `sbx exec --env-file claude.env ap-ID bash run.sh launch 1` | starts the agent with a time limit |
| `sbx exec ap-ID bash run.sh state 1` | "finished yet?", every few seconds |
| `sbx exec ap-ID …` (four times) | fetches the log, `result.md`, the token usage and the commits |
| `sbx stop ap-ID`, later `sbx rm --force ap-ID` | frees CPU and memory; `ap delete` removes the VM |

**4. Inside the VM, this runs:**
```bash
claude --dangerously-skip-permissions -p --model haiku --append-system-prompt "<worker rules>" < brief.md
```
No approval prompts: the VM is the boundary, not the prompt. The worker rules
([server](../worker/instructions.md), [local](../client/local/instructions.md)) say, in short: nobody answers questions, so make
assumptions and list them; work only on your branch; commit in small steps; verify your work; finish with a `result.md`.

**5. The agent gets back** a state, the usage, a branch and that report:
```
job l-20260101-120000-ab12: done | local | runs 1 | Add unslug() with a test
last run: haiku | in 10 out 1687 cache-w 17831 cache-r 116990 | turns 7 | $0.01 | 11s

## Summary
- Added `unslug(text)` to `slug.py`; it returns `text` with every `-` replaced by a space.
- `test_slug.py` did not exist, so I created it with one unittest.

## Verification
- `python3 -m unittest -v` in the repo root: 1 test ran, `ok`, exit 0.
```

## A flow: build, review, fix
For anything that isn't trivial, a second agent that didn't write the code should review it. As single jobs, your agent would have to wait
for each one and pass its result on. In a flow, it writes all steps down once and the server runs them.

**1. The agent writes one file**, `flow.yaml`:
```yaml
name: unslug
description: Add unslug(), review it, fix the findings
steps:
  build:
    description: Add unslug() with a test
    profile: small                  # size of the VM
    model: sonnet
    brief: |
      Add a function unslug(text) to slug.py that turns dashes back into spaces.
      Add one unittest for it in test_slug.py. Verify with: python3 -m unittest -v
  review:
    description: Review the change
    after: build                    # waits for build
    base_job: build                 # starts from build's branch
    profile: review
    model: sonnet
    brief: |
      Review {{base:build}}..{{branch:build}} (read only, don't push).
      The author's summary, as claims to check:
      {{result:build}}
      End result.md with the FINDINGS: line.
  fix:
    description: Fix what the review found
    followup_of: build              # the same VM as build ...
    fresh: true                     # ... but a new conversation
    after: review
    if: findings(review) > 0        # skipped when the review found nothing
    message: |
      A reviewer found:
      {{result:review}}
      Fix what holds, push, and update result.md.
```

**2. It starts it, once:**
```bash
ap flow start flow.yaml       # prints the flow's id, c-…
ap flow wait c-…              # or come back later
ap flow report c-…
```

**3. The server does this by itself:**
1. `build` gets a VM as above. The worker pushes its branch to GitHub; the VM is stopped and kept.
2. `review` gets a second VM, starting from that branch. The server has replaced the `{{…}}` parts with the real branch and result. The
   review's last line is, for example, `FINDINGS: 2 (high 1, medium 1, low 0)`.
3. The server reads that line. With findings, it wakes the first VM, where tools and build output are still in place, and gives a
   new agent the review. Without findings, it skips the step.

Steps wait in the queue while the server is full, and your computer can be off the whole time. More: [FLOWS.md](FLOWS.md); a longer example:
[examples/build-review-fix.yaml](../examples/build-review-fix.yaml).

## What this saves, and what it doesn't
- **Your attention.** No approval prompts, and no step that waits for you to pass something on.
- **Your computer and your session.** Builds and tests run elsewhere, in parallel, and their output doesn't fill your agent's context.
- **Waiting.** `ap wait` is a shell loop, and a flow needs no agent between its steps, so waiting uses no tokens.
- **Setup.** The queue, VM sizes, time limits, logins, commit guards, results and cleanup are done once, not in every session.
- **Not tokens in total.** The work itself costs about the same as with local subagents, and a review is extra work. In our own
  comparison every independent review found at least one real problem: [the numbers](AGENTS.md#what-was-measured).
- **Not your judgement.** A vague brief gives a guess, and nothing is merged for you.
