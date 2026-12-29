# agent-pool

Run coding-agent **workers** (Claude Code, OpenAI Codex, Google Antigravity, Mistral Vibe) on your
own Linux server, each job in its own [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (`sbx`)
microVM with full permissions inside and no approval prompts. Your local Claude Code sessions, or an
agent running on the server, hand them self-contained tasks (a build, a review, a fix); a queue and a
shared CPU/RAM budget decide when each starts, and the result comes back as a git branch.
It is a small set of bash and jq scripts, a few systemd units and an optional read-only dashboard: no
service of its own to host, no database. Without a server, `ap start --local` runs single jobs in a sandbox
[on your own computer](docs/LOCAL.md).

## What it looks like, and why
You ask your agent for something. It writes a brief and hands the work off:
```bash
ap start --profile medium --desc "Add retry with backoff to the upload client" --brief-file brief.md
# j-20260101-120000-ab12 | medium 4 cpu / 8 GB | sonnet | limit 3h | running
ap wait j-20260101-120000-ab12        # done: a summary, what was verified, and a branch to review
```
Behind that, agent-pool creates a VM, copies in the repository with your uncommitted changes, starts a worker agent with full
permissions and clear rules, and brings back a branch and a short report. For bigger work, the agent describes several steps in one file,
and the server runs them in order by itself:

```
ap flow start flow.yaml
  build ──► review by a fresh agent ──► findings? ── yes ──► fix, in the build's VM
                                                  └─ no ───► skipped
```

- **No approval prompts:** the VM is the boundary, not a prompt. The agent can do what it needs in there, away from your files and keys.
- **No babysitting:** nobody relays results between steps, waiting uses no tokens, and your computer can be off.
- **Several jobs at once:** each has its own VM and branch; the rest queue until there is room.
- **A second pair of eyes:** in a flow, a reviewer that didn't write the code checks it before you do.

**[See a complete example](docs/EXAMPLE.md)**: every file the agent writes, every command that runs, and what comes back.

## Requirements and what runs where
- **A Linux server** (developed and tested on Ubuntu 24.04 and later; `sbx` sets the real requirements) with KVM
  (`lsmod | grep kvm`), root for the one-time install, and [Docker Sandboxes](https://docs.docker.com/ai/sandboxes/)
  (`sbx`, installed by `install.sh`; it needs a free Docker account). Plus `jq`, `git`, `systemd`.
  Docker Engine on the host is only needed for the optional dashboard and compile cache containers.
- **A GitHub token** for the repositories workers may touch (kept in the sbx proxy, never in a VM) and
  **a login for each harness you enable**.
- **Clients:** any machine with `ssh`, `bash` and (for Claude Code integration) `jq` or Python 3: Linux, macOS, or
  Windows with Git Bash.

| Harness | Worker CLI | Login | Notes |
|---|---|---|---|
| `claude` (default) | [Claude Code](https://claude.com/claude-code) | Claude subscription token, or an Anthropic API key in the sbx proxy | also runs other Anthropic-compatible providers (`--provider`) |
| `codex` | [OpenAI Codex CLI](https://github.com/openai/codex) | ChatGPT subscription login in the sbx proxy | off by default |
| `agy` | Google Antigravity CLI | Google subscription login or a Gemini API key | off by default; **you build the kit yourself**, see [below](#antigravity-you-build-the-kit-yourself) |
| `vibe` | [Mistral Vibe](https://github.com/mistralai/mistral-vibe) | Vibe API key in the sbx proxy | off by default |

```
 your machine                       the server (one pool user, "agentpool")                  GitHub
 ap (bash) + Claude subagent ─ssh─► agentctl-ssh ─► agentctl: queue, budget, lifecycle ──►  branch agent/<job-id>
                                                       │ sbx (Docker Sandboxes daemon + credential proxy)
                                                       ▼
                                      one microVM per job: own kernel, own Docker engine, the worker CLI
                                      (claude / codex / agy / vibe) and bootstrap.sh; network allow-list
 optional: dashboard (nginx container, read-only snapshot), compile/package cache containers
```
- **On your machine:** the `ap` client, the `remote-worker` subagent and a CLAUDE.md block
  (`client/`). `ap` only talks to the server over ssh, with a key that can run nothing but `agentctl`.
- **On the server:** `agentctl` (`bin/`), the scheduler (`lib/sched.jq`), the per-job state in
  `/var/lib/agent-pool`, the sbx daemon (a systemd user service of the pool user) holding your credentials,
  and the optional dashboard collector.
- **In each VM:** only the job's repo, the worker CLI and sentinel values for its logins. Real tokens stay
  in the host's sbx proxy wherever the harness allows it (the Claude subscription token is the exception,
  see [Security model](#security-model)).

### Antigravity: you build the kit yourself
Google's terms make the Antigravity CLI licence personal and non-transferable, so this project ships no
`agy` image or kit artifact. `kits/antigravity-mixin` holds a recipe that downloads a pinned, checksum-verified
`agy` release on **your** machine; build it there (or push it to your own private Docker Hub repository). Details,
both routes and troubleshooting: [kits/antigravity-mixin/README.md](kits/antigravity-mixin/README.md).

## What it does
- **One microVM per job.** Each job gets its own kernel and its own Docker engine, with sudo
  inside. Outbound network is deny-by-default with an allowlist (sbx "balanced" preset).
  Workers can't reach the host, its Docker daemon, or each other.
- **Unattended.** Workers run `claude --dangerously-skip-permissions -p` and never ask anything.
  If something is unclear, they make reasonable assumptions and list them in their result.
- **Size profiles and a shared budget.** `small`, `medium` and `large` all draw from one CPU/RAM pool.
  Workers use your Claude login by default; other providers with an Anthropic-compatible API
  (DeepSeek, OpenRouter, ...) can be added, with their keys kept in the sandbox proxy.
  Google Antigravity (`agy`) can also be enabled as a second harness (`--harness agy`), using
  either a Gemini API key or a host-proxied subscription OAuth session (see
  [kits/antigravity-mixin](kits/antigravity-mixin/README.md)).
  OpenAI Codex can be enabled as a third harness (`--harness codex`), on a ChatGPT subscription
  login kept in the sbx proxy (never an API key; see [docs/AGENTS.md](docs/AGENTS.md)).
  Workers start subagents only when a job asks for it. An optional shared compile cache
  (sccache with Redis on the host) lets Rust builds reuse crates other jobs compiled.
  Jobs queue until they fit. Started flows go first, so a flow runs through; smaller jobs fill
  free room only where they can't delay the job at the head of the queue, so big jobs can't starve.
- **Respects the live host.** A job also waits while the server itself is busy: too little free
  RAM (`HOST_MIN_FREE_MEM_GB`) or too high a load (`HOST_MAX_LOAD_PCT`). `capacity` shows the
  live headroom and which profiles would start right now.
- **Exact local state.** `ap start` sends your working tree, including uncommitted changes to
  tracked files, as a git bundle. Untracked files are only sent with `--include-untracked`,
  because they end up on the pushed branch. Your index, branches and stash are untouched.
- **Kept until deleted.** A finished job's VM is stopped, which frees its CPU/RAM; disk
  state remains. `followup` continues the same conversation in the same VM. `delete` removes
  everything. Jobs nobody deletes are removed after `JOB_TTL_DAYS` (default 7).
- **Tokens stay off the workers where possible.** The GitHub token stays on the host: the sbx proxy
  injects it into requests, so workers never see it. The Claude token is passed into the VM
  (see Security).
- **Agents decide what to delegate.** The `remote-worker` subagent sits alongside the built-in
  subagent types, and its description tells Claude when remote makes sense.

## What it doesn't do
- **Workers can't ask you anything mid-task.** Vague briefs produce guesses. Use `followup`
  for a second round.
- **Shared usage limits.** All workers of a harness share one account's plan or quota. N parallel workers use up your limits
  about N times as fast as one session.
- **It doesn't merge anything.** Workers push `agent/<job-id>` and optionally open a draft PR.
  Protect `main` with branch protection.
- **Blocked hosts make a worker wait.** A request to a host outside the allowlist waits for
  approval (`sbx policy approval ls`). Add hosts your projects need up front:
  `sbx policy allow network example.com`.
- **Claude login:** by default `CLAUDE_CODE_OAUTH_TOKEN` (a Claude subscription token from `claude setup-token`). To use an API key
  instead, run `sbx secret set anthropic` and leave the token empty.

---

## Server setup (once)

**Requirements:** Ubuntu 24.04 or later, KVM enabled (`lsmod | grep kvm` shows `kvm_intel`), and a free Docker account.

```bash
sudo git clone https://github.com/Pixelplanet/agent-pool /opt/agent-pool
sudo /opt/agent-pool/install.sh
```
The installer does the following:
- installs `jq` and `sbx`
- creates the user `agentpool` (in the `kvm` group, with lingering enabled)
- installs and starts `sbx-daemon.service`, a systemd **user** service for `agentpool` that keeps
  Docker Sandboxes' daemon running across reboots. Check it with
  `sudo systemctl --user -M agentpool@ status sbx-daemon`.
- creates `/etc/agent-pool/{config,claude.env}` and `/var/lib/agent-pool`
- installs a daily cleanup timer

Then complete these steps:

1. **Claude token.** On any machine with a browser, run `claude setup-token`. Then on the server:
   `sudo -u agentpool nano /etc/agent-pool/claude.env` and set `CLAUDE_CODE_OAUTH_TOKEN=...`
2. **Docker login.** The sbx daemon must be running first (install.sh starts it). Then either:
   - **Device code (easiest):** `sudo -iu agentpool sbx login`. sbx uses Docker's OAuth device
     flow: it shows a URL and a code to open on any device with a browser.
   - **Access token:** create one with Read scope at
     https://app.docker.com/settings/personal-access-tokens, then run
     `sudo -iu agentpool /opt/agent-pool/bin/agentpool-docker-login <docker-id>`.
     It reads the token hidden, runs `sbx login` with no terminal attached and deletes the temporary
     token file. Don't pipe the token into `sbx login --password-stdin` yourself at a terminal:
     sbx 0.54.1 then fails with "password from stdin is empty".

   Either way, check that it stuck: `sudo -iu agentpool sbx ls` must succeed. sbx can exit
   without an error and still not be signed in (the helper checks this for you).
3. **Network preset.** `sudo -iu agentpool sbx policy init balanced`. Add extra hosts with
   `sbx policy allow network host1,host2`.
4. **GitHub token.** Create a fine-grained PAT for only the repos workers may touch. It needs
   Contents (read/write) and Pull requests (read/write). Store it with
   `sudo -iu agentpool sbx secret set github` (it prompts for the value). Turn on branch
   protection for `main` in those repos.
5. **Sizing.** Edit `/etc/agent-pool/config`: `POOL_CPUS` and `POOL_MEM_GB` are what all
   workers together may use (defaults 16 CPU / 32 GB). Also set the profiles there (defaults:
   review 1/2, small 2/4, medium 4/8, large 6/14, huge 12/24). `HOST_MIN_FREE_MEM_GB` and
   `HOST_MAX_LOAD_PCT` make jobs wait while the host is busy, so the budget can be generous.
   install.sh never overwrites this file: after an update that changes the defaults, compare it
   with `config/config.example`.
6. **Smoke test** against a scratch repo:
   `sudo -iu agentpool /opt/agent-pool/tests/smoke.sh OWNER/<scratch-repo>`

### SSH access (laptops and the host agent)
Each machine gets a key that can only run `agentctl`. Add one line per key to
`/home/agentpool/.ssh/authorized_keys`. The word after `agentctl-ssh` is that key's
**owner name**:
```
command="/opt/agent-pool/bin/agentctl-ssh laptop",restrict ssh-ed25519 AAAA... laptop
command="/opt/agent-pool/bin/agentctl-ssh host",restrict ssh-ed25519 AAAA... host-agent
```
- `agentctl-ssh` allows only `agentctl <simple args>`. It permits no shell, no file
  arguments, no `--owner`/`--force` and no admin commands; briefs and bundles arrive on stdin.
- Jobs a key starts belong to its owner name. A key can see every job, but it can only
  stop, follow up or delete its own.

## Local machine setup
**Short version.** Do the ssh part once per machine (step 1, plus "Windows clients" on Windows).
Then, in any project, give Claude this prompt. It's self-contained, so it also works on a machine
that has never seen agent-pool:

> agent-pool is my tool for sending coding tasks to worker agents on my server. Its repo is
> https://github.com/Pixelplanet/agent-pool (branch `main`; use your fork's URL if you have one). If `~/agent-pool` doesn't
> exist, clone that branch there; otherwise `git -C ~/agent-pool pull`. Then follow
> `~/agent-pool/docs/CLIENT-SETUP.md` to set it up for this repo.

For all projects at once, say "for all my projects (--user)" instead of "for this repo".

The agent runs `client/install-claude.sh`. It installs the subagent, the CLAUDE.md block, the `ap`
permissions and `ap` itself, and checks the connection. "Update agent-pool in this repo" pulls
and reruns it. Running it by hand works too:
`~/agent-pool/client/install-claude.sh --project . --dry-run` (or `--user` for all projects).

The manual steps, for reference:
1. Create a key with `ssh-keygen -t ed25519 -f ~/.ssh/agent-pool`, then add it on the server as shown above.
   Add this to `~/.ssh/config`:
   ```
   Host agent-pool
     HostName <your-server>
     User agentpool
     IdentityFile ~/.ssh/agent-pool
   ```
   Test it: `ssh agent-pool agentctl capacity`
2. Put `client/ap` on your PATH, e.g. `cp client/ap ~/.local/bin/`.
3. Make the subagent available in all projects: `cp client/claude/agents/remote-worker.md ~/.claude/agents/`
4. Merge the instructions and permissions (auto-allows `ap`, but not `ap delete` or `ap stop`):
   `bin/merge-claude-config --settings client/claude/settings.snippet.json --claude-md client/claude/CLAUDE.md.snippet --dry-run`,
   then the same without `--dry-run`. This needs `jq` or Python 3 (see "Windows clients" for
   Windows). Without either, merge the settings file by hand.
5. Optional per project: commit `.agent-pool/setup.sh` with what a fresh worker needs
   (e.g. `npm ci`, `sudo apt-get install -y postgresql`). Every worker runs it before starting.

## Windows clients
`ap` is a bash script. On Windows it runs in **Git Bash** (from Git for Windows), which is also
the shell Claude Code on Windows uses for its Bash tool. Paths below: `%USERPROFILE%` (cmd),
`$HOME` (PowerShell) and `~` (Git Bash) are all the same folder: your Windows user profile folder.

1. **Key.** Pick the line for your shell:
   - PowerShell: `ssh-keygen -t ed25519 -f $HOME\.ssh\agent-pool`
   - cmd.exe: `ssh-keygen -t ed25519 -f %USERPROFILE%\.ssh\agent-pool`
     (`$HOME` is not expanded in cmd)
   - Git Bash: `ssh-keygen -t ed25519 -f ~/.ssh/agent-pool`

   Add the `.pub` file on the server with its own owner name (see "SSH access").
2. **`~/.ssh/config`.** It must be named `config` with **no extension**. Notepad likes to save it
   as `config.txt`, and ssh then silently ignores it. Check with `Get-ChildItem $HOME\.ssh` and
   fix with `Rename-Item $HOME\.ssh\config.txt config`. Content as above, e.g.
   `HostName 100.x.y.z` (your Tailscale IP) and `IdentityFile ~/.ssh/agent-pool`.
3. **ssh-agent: required for Claude.** Claude runs `ap` without a terminal, so ssh can't ask for
   your key's passphrase. `ap` then fails at once with a hint; it doesn't hang. Load the key into
   Windows' own agent once.
   - PowerShell **as Administrator**:
     `Get-Service ssh-agent | Set-Service -StartupType Automatic; Start-Service ssh-agent`
   - Then as yourself: `ssh-add $HOME\.ssh\agent-pool`. Windows' agent keeps the key across
     reboots.
4. **Windows' ssh is used automatically.** Git Bash ships its own `ssh` (`/usr/bin/ssh`), which
   can't see keys held by the Windows ssh-agent service. So in Git Bash (MSYS/MINGW/Cygwin), `ap`
   uses `C:\Windows\System32\OpenSSH\ssh.exe` by itself, as long as `SSH_AUTH_SOCK` is not set
   (if it is, you run a Git Bash agent on purpose and `ap` uses that). To force a specific ssh, set
   `AGENT_POOL_SSH_BIN`, e.g. as a user environment variable in PowerShell (then restart Claude
   Code and Git Bash):
   ```powershell
   [Environment]::SetEnvironmentVariable("AGENT_POOL_SSH_BIN", "C:/Windows/System32/OpenSSH/ssh.exe", "User")
   ```
   On failure, `ap` prints which ssh it used.
5. **Install `ap`** in Git Bash: `mkdir -p ~/bin && cp client/ap ~/bin/ap`. Git Bash puts `~/bin`
   on the PATH; check with `which ap`, after opening a new Git Bash window if needed.
6. **Subagent and config.** Run `cp client/claude/agents/remote-worker.md ~/.claude/agents/`.
   `merge-claude-config` (and `install-claude.sh`) needs `jq` or Python 3 for `settings.json`;
   Git for Windows ships neither. Get one with `winget install jqlang.jq` (or install Python).
   Without either, the CLAUDE.md block is still installed, and the script lists the permission
   rules to add by hand.
7. **Check it works without a terminal**, the way Claude will call it. In Git Bash, inside a repo:
   ```bash
   /c/Windows/System32/OpenSSH/ssh.exe agent-pool agentctl capacity   # no passphrase prompt
   ap capacity 2>&1 | cat                                             # piped = no terminal = batch mode
   ```
   Then send one tiny job (`echo "Add a line to README" | ap start --profile small`), to make sure
   the bundle upload over Windows' ssh.exe works, and delete it with `ap delete ID --remote-branch`.

`ap`'s side of this was tested (batch mode without a terminal, the ssh auto-detection and the
`AGENT_POOL_SSH_BIN` override, the hint on failure, no CRLF warnings) on Linux with fakes. The Windows parts come from how Git for Windows
and Windows OpenSSH are documented to behave, not from a Windows test: Git Bash's ssh not using
the Windows agent, and binary stdin through `ssh.exe`. Step 7 checks both.

## Host agent (your Remote Control session on the server)
- Give its user a restricted key with owner name `host`, and an `~/.ssh/config` entry
  `Host agent-pool` → `HostName localhost`, `User agentpool`.
- Merge the pool's permissions and instructions into its existing config with
  `bin/merge-claude-config`. It only adds: other permissions, hooks (e.g. a docker guard) and
  settings stay as they are. Rerunning it changes nothing. Look at the diff first:
  ```bash
  sudo /opt/agent-pool/bin/merge-claude-config --claude-dir /root/.claude \
    --settings /opt/agent-pool/host/settings.snippet.json \
    --claude-md /opt/agent-pool/host/CLAUDE.md.snippet --dry-run
  ```
  Then run the same command without `--dry-run`. Changed files are backed up as
  `*.agent-pool-bak.<timestamp>`. The CLAUDE.md text goes between `agent-pool:begin/end` markers
  and is updated in place on later runs.
- `host/settings.snippet.json` only **allows** the pool commands. If the agent is a dedicated
  dispatcher, not your general admin session, also merge `host/settings.strict.snippet.json`:
  it denies `sbx`, `docker`, `sudo` and editing the pool's files. Don't add it to a root
  session that manages the rest of the server.
- From your phone you can now say "start a worker on repo X to do Y" or "how are my jobs?"

### Troubleshooting setup
- **`sbx ls` fails or `sbx diagnose` says "Daemon — not reachable":** check that the service runs
  (`sudo systemctl --user -M agentpool@ status sbx-daemon`) and that the shell has
  `XDG_RUNTIME_DIR=/run/user/<agentpool uid>` (install.sh adds it to `~agentpool/.profile`).
  Log in to Docker again after the daemon is running.
- **Login prints nothing but doesn't stick:** this is the same issue. Logins and secrets are stored
  by the daemon, so `sbx login` and `sbx secret set` need it running.
- **`error: password from stdin is empty` although you passed a token:** this is an sbx 0.54.1
  bug at interactive terminals. Use `sbx login` (device code) or `bin/agentpool-docker-login`.

## Usage
```bash
# in a repo on your laptop (or let Claude do it via the remote-worker subagent)
ap capacity
ap start --profile medium --desc "Add retry with backoff to the upload client" \
         --brief-file brief.md                      # prints j-20261128-142233-a1b2
ap logs j-... --follow                              # live progress
ap wait j-... --timeout 540                         # 0 done, 1 failed, 124 still running
ap result j-...                                     # worker's summary
ap fetch j-...                                      # git fetch origin/agent/j-..., diffstat
echo "Also add tests for the edge case" | ap followup j-... --desc "Add edge-case tests for the upload retry"
ap delete j-... --remote-branch                     # when done: job + its agent/ branch on GitHub
ap bump j-... [--priority high|normal|low]          # prioritize urgent queued/waiting work
ap list            # this project's jobs   |   ap list --mine (all of yours)   |   ap list --all
ap history         # lightweight stats kept after jobs are deleted (ap history --json)
```
Options for `ap start`:
- `--desc "TEXT"`: always give one: a line (under ~100 characters) saying in plain words what the
  job does. The dashboard shows it; without it, the brief's first line (and `ap` prints a note).
  `ap followup --desc` replaces it when the work changes.
- `--pr` opens a draft PR.
- `--no-local` clones the branch from GitHub instead of sending your local state.
- `--include-untracked` also sends untracked (non-ignored) files.
- `--setup-file f.sh` runs job-specific setup.
- `--timeout SECS` sets this job's run limit: default `JOB_TIMEOUT_SECS` (3h), up to
  `JOB_MAX_TIMEOUT_SECS` (12h). `ap capacity` shows both. Also works on `ap followup`.

`ap start` prints the job ID alone on stdout (easy to capture), and on stderr a summary line
(`j-… | large 4 cpu / 10 GB | sonnet/high | limit 3h | running`, or `| queued: pool budget`), the
pool state, and for queued jobs when they'll start. Agents are told to show you this as a table.

`ap result` lists every run with its model/effort, tokens (input, output, cache writes, cache
reads), turns, duration and cost, plus a job total; `ap result ID --json` has the raw numbers.
How to choose between the pool, local subagents and local workflows, with measured token numbers:
[docs/AGENTS.md](docs/AGENTS.md).
- `--model M` picks the worker's model (`opus`, `sonnet`, `haiku` or a full model name).
  `--effort low|medium|high|xhigh|max` sets its reasoning effort. Both also work on `ap followup`.
- `--harness claude|agy|codex|vibe` picks the worker CLI (`claude` by default; `agy` when `AGY_ENABLED=on`;
  `codex` when `CODEX_ENABLED=on`; `vibe`, Mistral's agent 3.x on the Vibe API key of the Mistral subscription, when `VIBE_ENABLED=on`). Check status with `ap agy` / `ap codex` / `ap vibe` (admin setup: `agentctl
  agy set-key` or `agentctl agy allow-hosts`; `agentctl codex login-help`, `agentctl codex status --smoke`).

### Model and effort
- **Default when a job doesn't choose:** the server's `WORKER_MODEL` / `WORKER_EFFORT`
  (`/etc/agent-pool/config`); if those are empty, Claude Code's own default.
- **Allow-list:** `WORKER_MODELS="opus sonnet haiku"` limits what jobs may pick; anything else is
  refused with a clear error. Empty means any model name.
- **Model policy (optional):** the owner's order, `avoid` and `blocked` lists per harness and
  provider, in `$STATE_DIR/model-policy.json` (see [docs/AGENTS.md](docs/AGENTS.md#model-and-effort)).
  The first allowed, not-avoid model in the order is the default; `avoid` models run only when named
  (with a warning and an `[avoid]` tag); `blocked` ones are refused with the alternatives. The
  allow-lists above stay the upper bound. `ap models [--json]` shows it to agents. Admin:
  `agentctl models init [--from FILE]` (installs the neutral starter `config/model-policy.example.json`, or your own file), `models set --stdin
  --base-rev N`, `models rollback REV`, `models log`. Root-config pins (`MODEL_PINNED_AVOID`,
  `MODEL_PINNED_BLOCK`) can't be undone by the policy; `MODEL_POLICY=off` turns it off.
- **Effort is only applied if the worker's Claude Code supports `--effort`.** agentctl checks
  before each run. If it isn't supported, the job runs with the default, and `ap result` says so;
  it never claims an effort that wasn't used.
- **The model a worker really ran with** is taken from Claude Code's own start-up message. It
  shows in `ap list` (MODEL column), `ap result` (`model: …`, every model if followups switched)
  and `ap logs` (`[init] model=…`).

### What workers get, and what they don't
- **Base packages:** every worker VM gets `build-essential`, `pkg-config` and `ca-certificates`
  before the agent starts (`WORKER_APT_PACKAGES`; skipped if already installed). Rust, C and other
  native builds work without per-job setup.
- **apt retries:** mirrors sometimes serve a file mid-sync ("unexpected size"). The VM's apt
  retries automatically (`Acquire::Retries 5`), and so do setup scripts and the agent's own installs.
- **No build cache between jobs.** Every job compiles from scratch (cargo registry, `target/`,
  `node_modules`, …). Docker Sandboxes only offers persistent volumes for its cloud sandboxes,
  not local ones. To speed up a heavy project, keep the build lean in the brief (e.g. debug
  builds and only the affected crates for checks), or have the project's `.agent-pool/setup.sh`
  download a prebuilt cache (e.g. a `target/` or sccache archive published by CI). For Rust,
  that can save the first 6–14 minutes of compiling. A followup in the same sandbox keeps
  its warm build directory.

### Profiles (defaults)
| profile | CPU | RAM | for |
|---|---|---|---|
| review | 1 | 2 GB | read-only code reviews, docs |
| small | 2 | 4 GB | small fixes, dependency bumps, one package's tests |
| medium | 4 | 8 GB | typical feature/bug work with tests |
| large | 6 | 14 GB | heavy builds, big test suites, browsers, many subagents |
| huge | 12 | 24 GB | very large tasks only (one medium fits next to it) |

With the default pool (16 CPU / 32 GB) you could run, for example, 2 large + 1 small, 4 medium, or 1 huge + 1 medium.
A job also starts only when the server itself has room (live RAM and load headroom). Agents: see
[docs/AGENTS.md](docs/AGENTS.md) for choosing profiles and reading `capacity`.
RAM is a hard limit: the VM can't use more. CPU is a share.

## Dashboard
A read-only web page with everything running, queued (with when it starts) and waiting, flow
steps, pool and server headroom, and what each sandbox VM costs the server right now. A
collector under the `agentpool` user writes a sanitized snapshot; an unprivileged nginx
container (a Portainer stack) shows it, reachable only over Tailscale. Setup and details:
[docs/DASHBOARD.md](docs/DASHBOARD.md).

## Flows: build → review → fix on the server
`ap flow start flow.yaml` (or reusable template `ap flow start feature-flow --var task="..." --var desc="what it does"`; `ap chain` works identically as an alias) creates a whole pipeline at once: jobs that wait for each other
(`after`), start from another job's branch (`base_job`), continue a job in its sandbox
(`followup_of`), and run only if a condition holds (`if: findings(review) > 0`). Give the flow a
top-level `description:` and each step one (a line saying what it does): the dashboard shows them. The server runs
it by itself, so no agent has to wait (no tokens) and your PC can be off. Waiting jobs take no
budget and survive a restart. Reference: [docs/FLOWS.md](docs/FLOWS.md); example:
[examples/build-review-fix.yaml](examples/build-review-fix.yaml).

## Local sandboxes: the same on your own computer
`ap start --local` runs a job in a sandbox on this computer instead of the server: same brief, same result, and
the branch comes straight back into your repository without touching GitHub. It runs Claude Code, or with
`--harness` Codex, Mistral Vibe or Antigravity on your own login. It needs Docker's `sbx` and a one-time setup:
[docs/LOCAL.md](docs/LOCAL.md). With a Docker Sandboxes subscription, `ap start --cloud` runs the same jobs in
Docker's cloud, within a monthly budget you set; one very small sandbox (`--type included`) costs no compute:
[docs/CLOUD.md](docs/CLOUD.md).

## Job lifecycle
```
waiting ─► queued ─► starting ─► running ─► done | unfinished | failed | timed_out   (VM stopped, disk kept)
   └─► cancelled (predecessor didn't succeed) | skipped (condition false)
   ▲                     │
   └──── followup ◄──────┘          stop: running/queued ─► stopped
delete: removes VM + job data       gc: deletes finished jobs older than JOB_TTL_DAYS
delete --remote-branch: first deletes agent/<id> on GitHub, from inside the job's sandbox (the
  host has no GitHub credentials; they live in the sbx proxy). If GitHub can't be reached, the
  job is kept so you can retry. gc never deletes remote branches.
```
`gc` also frees what `sbx` keeps: data volumes of agent-pool sandboxes that are gone (a kit's, such as Vibe's), and
agent images that `gc` has found unused for `IMAGE_TTL_DAYS` (7; 0 keeps them). Only Docker's images and those `sbx`
assembled from them, and none that the config names; one that is needed again is downloaded again. `delete` removes a job's volumes right away.
`timed_out` means the run hit its limit. The worker knows its deadline; for limits of 40 min or
more it gets a short wrap-up turn (`WRAPUP_SECS`, default 10 min) to commit, push and write
result.md. Its commits and tokens are kept, and `ap followup` continues it.
`unfinished` means the model ended its turn, but the check given with `--until CMD` still fails after
the allowed extra turns (`--max-turns-again N`; docs/FLOWS.md, "Repeat until done").

Server files: `/var/lib/agent-pool/jobs/<id>/`
- `meta.json`
- `log.jsonl` (raw stream-json)
- `runner.log`
- `result.md` (previous runs are kept as `result.N.md`)
- `input/`

## Security model
- **Worker → host.** The worker is separated from the host by a microVM boundary. It has no host
  filesystem and no host Docker, and its network is allowlisted.
- **Secrets.** The GitHub token is never inside the VM (it's injected by the proxy). The **Claude
  OAuth token is inside the VM** as an env var, so a malicious brief, repo or setup script could
  read and leak it. Only point workers at repos you trust. If a token may have leaked, revoke it
  in your Claude account settings and run `claude setup-token` again. An API key stored with
  `sbx secret set anthropic` would stay outside the VM instead.
- **Laptops/agents → server.** SSH keys are forced to `agentctl-ssh`. They can create and manage jobs
  but can't run a shell or read files.
- **Owners.** Each key's owner name is fixed in `authorized_keys`, so a key can only stop,
  follow up or delete its own jobs. As the `agentpool` user on the server you are admin and
  can manage all jobs.
- **Repo reach.** Workers can push to any repo the GitHub token allows, and "only push your
  own branch" is a prompt rule. Keep the token's repo list tight and protect `main`.

## Development
See [CONTRIBUTING.md](CONTRIBUTING.md) (tests, test image, deploying an update) and
[SECURITY.md](SECURITY.md) (reporting vulnerabilities).
`tests/test.sh` runs the whole flow against a fake `sbx`, `claude` and `ssh`, with no Docker
needed. It covers:
- local-state bundle (tracked/untracked), results and log rendering
- followups: `--resume`, the right message each time, per-run results, cost accounting,
  and concurrent followups
- queueing and the capacity budget
- failure, stop and reaping dead runners
- per-key ownership for stop, followup and delete
- SSH gate rejections
- gc

### Verified on a real server
These were confirmed on Ubuntu 26.04 with sbx 0.54.1:
- `CLAUDE_CODE_OAUTH_TOKEN` via `--env-file` authenticates Claude in the sbx `claude` kit.
- `git push` and `gh` work through the proxy-injected GitHub secret, with no network approvals
  needed under the `balanced` preset.
- `sbx exec` restarts a stopped sandbox, so followups resume the conversation.

For new installs, `tests/smoke.sh` checks all of this end to end.

## Documentation
- [docs/EXAMPLE.md](docs/EXAMPLE.md): one job and one flow from start to end, with every command
- [docs/AGENTS.md](docs/AGENTS.md): the guide agents read (commands, profiles, models and harnesses, runbooks)
- [docs/FLOWS.md](docs/FLOWS.md): flows (build -> review -> fix) and templates
- [docs/LOCAL.md](docs/LOCAL.md): sandboxes on your own computer (`ap start --local`)
- [docs/CLOUD.md](docs/CLOUD.md): Docker cloud sandboxes (`ap start --cloud`): setup, costs, spending protection
- [docs/PROVIDERS.md](docs/PROVIDERS.md): endpoints, the provider registry, secrets flow, Codex and Vibe facts
- [docs/DASHBOARD.md](docs/DASHBOARD.md): the dashboard, and the security of its two write routes
- [docs/CLIENT-SETUP.md](docs/CLIENT-SETUP.md): what an agent does to set up a project
- [kits/antigravity-mixin/README.md](kits/antigravity-mixin/README.md): building the Antigravity kit yourself
- [config/config.example](config/config.example): every server setting, commented
- [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md)

## License
agent-pool is released under the [Apache License 2.0](LICENSE). Copyright 2026 Pixelplanet and contributors.
`kits/antigravity-mixin` is adapted from [shelajev/agy-sbx-kit](https://github.com/shelajev/agy-sbx-kit)
(Apache-2.0) and carries its own [LICENSE](kits/antigravity-mixin/LICENSE) and [NOTICE](kits/antigravity-mixin/NOTICE).

## Third-party components
agent-pool drives, but does not include or redistribute, the following. Each stays under its own licence
and terms, which you accept when you install or use it:
- **Docker Sandboxes (`sbx`)**, installed from Docker's package repository by `install.sh`, and the sandbox
  base images and kits it pulls (Docker's terms and the images' licences).
- **Claude Code** (Anthropic), **OpenAI Codex CLI** (Apache-2.0), **Mistral Vibe** (Apache-2.0) and the
  **Google Antigravity CLI** (proprietary, personal licence): downloaded by `sbx`, by the VM's bootstrap or,
  for `agy`, by your own build of the kit (see above). You need your own accounts, and your use of each
  service is governed by that provider's terms, including their rules on automation and subscription use.
- Optional containers, pulled from public registries when you turn the feature on: `nginxinc/nginx-unprivileged`
  (dashboard, package cache), `redis` (sccache backend; the pinned 7.4 image is under RSALv2/SSPL, not OSI-approved,
  and a protocol-compatible server should do), and `sccache` (Apache-2.0; downloaded into worker VMs
  by `WORKER_SCCACHE=on`). Portainer and Tailscale are suggested for running and reaching the dashboard,
  not required.
- Tools used by the scripts: `bash`, `jq` (MIT), `git`, `curl`, `ssh`.
