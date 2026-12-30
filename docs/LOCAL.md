# Local sandboxes: `ap start --local`

Runs a job in an isolated sandbox VM on **this computer** instead of the pool server. The agent has full permissions
inside the sandbox and sees nothing of the computer around it. The server isn't involved at all.
The same jobs in Docker's cloud, for money: [`ap start --cloud`](CLOUD.md).

```bash
ap start --local --desc "Fix the parser" --brief-file brief.md     # prints an id like l-20260101-120000-ab12
                                                                   # --harness codex|vibe|agy: another agent than Claude
ap wait l-20260101-120000-ab12 --timeout 540                       # exit 0 done, 1 failed/timed out/stopped, 124 still running
git diff HEAD...sandbox/agent/l-20260101-120000-ab12               # review its branch
ap delete l-20260101-120000-ab12 --remote-branch                   # when you have merged or discarded it
```

## Setup (once per computer)
1. Install Docker Sandboxes (`sbx`), and sign in with `sbx login`. Docker Desktop is not needed. On Windows, the
   "Windows Hypervisor Platform" feature must be on.
2. `ap local setup`, or `ap local setup --storage DIR` to keep images and VM disks on another drive (several GB; on
   Windows a folder outside `AppData`). It stops sandboxes from using your ssh keys (`sbx` shares your ssh agent with them by
   default) and, if you have no network policy yet, picks `balanced` (common developer hosts only).
3. `ap local login`, in your own terminal: asks for a token from `claude setup-token` and stores it in
   `~/.agent-pool/claude.env`. Jobs with `--run` don't need it. For the other agents see "Codex, Vibe and agy".
4. `ap local` shows the state of all this, with each agent's login as stored or missing.

Storage applies to `ap` only. For your own `sbx` commands on the same sandboxes, set `SANDBOXES_STORAGE_ROOT` to the
folder that `ap local` shows.

## What is the same, what is different
| | server | `--local` |
|---|---|---|
| Your code | exact local state, uncommitted and staged changes included; untracked files with `--include-untracked` | the same |
| Result | `agent/ID` on GitHub | `sandbox/agent/ID` in your repository; nothing goes to GitHub |
| Agents | Claude, Codex, agy, Vibe, other providers | Claude, Codex, agy, Vibe (no other providers) |
| Size | profiles | 2 CPUs / 4 GB; `--cpus N --mem GB`, or `--profile small` (1/2), `medium` (2/4), `large` (4/8) |
| At the same time | as many as fit | one (`ap local set MAX_JOBS 2`), refused if there isn't enough free memory (not checked on macOS) |
| Run limit | per profile | 3 hours, `--timeout SECS` |
| Computer off | keeps running | the run is interrupted; commits and files stay, continue with `ap followup` |

`wait`, `result`, `logs`, `status`, `fetch`, `followup`, `stop` and `delete` take local ids; `ap list` shows local jobs first.
A followup keeps the job's model and effort unless you pass others, and gets the run limit from the job's start or its own `--timeout`; `--fresh` starts a new conversation.
`--run 'CMD'` runs a command instead of an agent. Not available: flows, `--after`, `--until`, queued followups, the dashboard,
automatic resume.

Two limits of the snapshot: files you hid from git with `skip-worktree` or `assume-unchanged` are sent as committed, and a shallow
clone needs `git fetch --unshallow` first.

`ap start --local` returns when the agent is running: usually under a minute, longer the first time (image download) or
with a slow `.agent-pool/setup.sh`.

## Codex, Vibe and agy
`ap start --local --harness claude|codex|vibe|agy` picks the agent (default `claude`). A followup keeps its job's agent.
Each one except Claude logs in with `sbx` itself: `ap local login codex|vibe|agy` runs the `sbx` command (without a
terminal it prints it) and never sees what you type. A start without the login is refused before anything is created.

| | Login (`ap local login …`, runs) | Model (default) | `--effort` | Sandbox |
|---|---|---|---|---|
| `codex` | `sbx secret set openai --oauth`: your ChatGPT login | the CLI's own; `CODEX_MODEL` | `low` … `xhigh`, `max`, `ultra` | sbx's `codex` agent |
| `vibe` | `sbx secret set mistral`: a Vibe API key from <https://chat.mistral.ai/code/extensions> (Advanced) | `mistral-5-flash`; `VIBE_MODEL` | `low`, `high`, `max` | kit `docker.io/sbx/vibe` with an image that has Vibe 3.2.10; `VIBE_TEMPLATE` |
| `agy` | a scratch sandbox with the kit: Google sign-in in your browser | the CLI's own; `AGY_MODEL` | `low` … `max` | sbx's `shell` agent with the kit `kits/antigravity-mixin`; `AGY_KIT` |

- **Secrets** stay in `sbx`'s proxy: the sandbox sees placeholders. `ap` hands no `OPENAI_*`, `CODEX_API_KEY`,
  `MISTRAL_*`, `ANTHROPIC_API_KEY`, `GEMINI_API_KEY` or `GOOGLE_API_KEY` variable of your computer to `sbx`, and the Claude token goes into
  Claude jobs only.
- **Codex:** never store an OpenAI API key (`sbx secret set openai` without `--oauth`): it bills your API account.
  `ap` warns when the stored secret doesn't look like a ChatGPT login. A model may accept fewer levels than listed.
- **Vibe:** a conversation keeps its model and effort; a followup's `--model` or `--effort` applies only with `--fresh`.
- **agy:** the kit is built on your computer by `sbx`, so the first start takes longer; it is for linux/amd64 only.
  The installer puts the kit next to `ap`. `sbx` may ask once to allow the kit's `antigravity` credential: that happens
  during the login. Read the terms note in [kits/antigravity-mixin/README.md](../kits/antigravity-mixin/README.md).
  Building starts a helper sandbox `sbx-kit-builder` (up to 8 GB of memory); if it did not run before, `ap` stops it.
- **`AGY_KIT`** is another folder, or a kit you built and pushed yourself, also in a private repository of your own on
  Docker Hub (`sbx login` with that account): `ap local set AGY_KIT docker.io/YOU/agy-kit@sha256:…`. Nothing is built
  on your computer then.
- **agy login:** `ap` only sees that a login is stored, not whether it works. If one was stored before, it says so
  instead of reporting success.
- **`--run 'CMD'`** needs no login and uses the Claude image, unless you pass `--harness`.
- What `ap result` shows as usage is the last run's tokens; only Claude reports a cost.
- Not here, unlike on the server: wrap-up turns at the time limit, holds after a usage limit, model lists and prices.

## Settings
`ap local set KEY VALUE`, stored in `~/.agent-pool/local.conf`: `MAX_JOBS` (1), `CPUS` (2), `MEM_GB` (4), `LIMIT`
(seconds, 10800), `ALLOW_GITHUB` (no), `MODEL` (Claude, sonnet), `CODEX_MODEL`, `VIBE_MODEL`, `AGY_MODEL`,
`VIBE_TEMPLATE`, `AGY_KIT` (`''` sets a model or the template back to the default).

## Safety
- No folder of the computer is shared with the sandbox. It gets a copy of the repository and gives back a git bundle.
- Every start checks that your ssh keys are out of reach and that `sbx` holds no GitHub secret for all sandboxes (with one, the
  agent could push as you), and refuses otherwise. `ap local set ALLOW_GITHUB yes` accepts the second.
- The Claude token is passed to the agent's process and is in no file in the sandbox, but the agent itself can read it, as
  on the server. The other agents' logins never enter the sandbox.
- The branch is code written by an agent: review it before you merge or run it.
- After each run the sandbox is stopped, which frees its memory. Its disk stays until `ap delete`, which refuses while
  the sandbox has commits that you don't have. `ap delete` also removes the data volumes a kit made for it (Vibe's
  `~/.vibe`, 1 GB), which `sbx rm` alone keeps.

## Problems
- **Windows: "The file cannot be accessed by the system"** when `sbx` starts: its storage is below `AppData`. Apps installed as
  packages see a private copy of that folder. Use `ap local setup --storage` with a folder elsewhere.
- **"the sbx service is running with another storage folder"**: on Windows there is one service for all folders, and your own
  `sbx` started it. Stop your sandboxes, then run `ap local setup`.
- **`N local job(s) already running`**: wait for it, or `ap stop ID`.
- **`no … login for local sandboxes yet`** although you stored it: your own `sbx` may use another storage folder than
  `ap`. Run `ap local login …` instead, or set `SANDBOXES_STORAGE_ROOT` to the folder `ap local` shows.
- **A codex, vibe or agy job fails with 401 or "Invalid API key":** log in again with `ap local login …` (for a stored
  secret that `sbx` won't overwrite: `sbx secret rm NAME` first).
- **The agy sandbox can't be created:** `sbx` builds the kit, which downloads from `storage.googleapis.com` and Docker
  Hub. Without Docker on the computer, `SBX_KIT_BUILDER=sandbox` lets `sbx` build in a sandbox of its own.
- **`only N GB of memory free`**: close something (Docker Desktop takes several GB) or use a smaller `--mem`.
