# Local sandboxes: `ap start --local`

Runs a job in an isolated sandbox VM on **this computer** instead of the pool server. The agent has full permissions
inside the sandbox and sees nothing of the computer around it. The server isn't involved at all.

```bash
ap start --local --desc "Fix the parser" --brief-file brief.md     # prints an id like l-20260101-120000-ab12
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
   `~/.agent-pool/claude.env`. Jobs with `--run` don't need it.
4. `ap local` shows the state of all this.

Storage applies to `ap` only. For your own `sbx` commands on the same sandboxes, set `SANDBOXES_STORAGE_ROOT` to the
folder that `ap local` shows.

## What is the same, what is different
| | server | `--local` |
|---|---|---|
| Your code | exact local state, uncommitted and staged changes included; untracked files with `--include-untracked` | the same |
| Result | `agent/ID` on GitHub | `sandbox/agent/ID` in your repository; nothing goes to GitHub |
| Agents | Claude, Codex, agy, Vibe, other providers | Claude |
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

## Settings
`ap local set KEY VALUE`, stored in `~/.agent-pool/local.conf`: `MAX_JOBS` (1), `CPUS` (2), `MEM_GB` (4), `MODEL` (sonnet), `LIMIT`
(seconds, 10800), `ALLOW_GITHUB` (no).

## Safety
- No folder of the computer is shared with the sandbox. It gets a copy of the repository and gives back a git bundle.
- Every start checks that your ssh keys are out of reach and that `sbx` holds no GitHub secret for all sandboxes (with one, the
  agent could push as you), and refuses otherwise. `ap local set ALLOW_GITHUB yes` accepts the second.
- The Claude token is passed to the agent's process and is in no file in the sandbox, but the agent itself can read it, as
  on the server.
- The branch is code written by an agent: review it before you merge or run it.
- After each run the sandbox is stopped, which frees its memory. Its disk stays until `ap delete`, which refuses while
  the sandbox has commits that you don't have.

## Problems
- **Windows: "The file cannot be accessed by the system"** when `sbx` starts: its storage is below `AppData`. Apps installed as
  packages see a private copy of that folder. Use `ap local setup --storage` with a folder elsewhere.
- **"the sbx service is running with another storage folder"**: on Windows there is one service for all folders, and your own
  `sbx` started it. Stop your sandboxes, then run `ap local setup`.
- **`N local job(s) already running`**: wait for it, or `ap stop ID`.
- **`only N GB of memory free`**: close something (Docker Desktop takes several GB) or use a smaller `--mem`.
