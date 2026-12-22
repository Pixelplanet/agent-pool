# Set up agent-pool in a project: instructions for an agent

You (a Claude session in some project) were asked to set up, or update, agent-pool for this
project. Follow these steps and report what you did. agent-pool lets you hand big,
self-contained tasks to worker agents on the user's server. Background: `docs/AGENTS.md`.

## 1. Get or update the agent-pool checkout
The checkout normally lives at `~/agent-pool` (in Git Bash on Windows, `~` is your user profile folder).
Use the branch the user named (default `main`):
```bash
BRANCH=main   # or the branch the user named
if [ -d ~/agent-pool/.git ]; then
  git -C ~/agent-pool fetch origin "$BRANCH" && git -C ~/agent-pool checkout "$BRANCH" && git -C ~/agent-pool pull --ff-only
else
  git clone -b "$BRANCH" https://github.com/Pixelplanet/agent-pool ~/agent-pool
fi
```
If the user named another path, use that instead. If `~/agent-pool` has local changes, stop and
ask the user; don't discard them. If the user runs a private fork, they name its URL instead of the
public one above; if the clone fails (no access), ask the user to clone it or to sign in to GitHub.
Don't look for workarounds.

## 2. Preview, then install
From the project's root:
```bash
~/agent-pool/client/install-claude.sh --project "$(git rev-parse --show-toplevel)" --dry-run
```
Read the diff, then run the same command without `--dry-run`. The script only adds or updates its
own parts and keeps everything else:
- `.claude/agents/remote-worker.md`: the subagent that sends tasks to the pool
- an `agent-pool` block in the project's `CLAUDE.md`, between markers, updated in place on reruns
- permissions for `ap` in `.claude/settings.local.json`: personal, and git-ignored by the script
- the `ap` client in `~/.local/bin` or `~/bin`

If the user wants it for **all** their projects instead, use `--user` in place of `--project …`.
Don't do both.

If the script says `jq not found`, tell the user. On Windows: `winget install jqlang.jq`, then
rerun. Otherwise, merge the two snippet files it names by hand.

## 3. Check the connection
```bash
ap capacity 2>&1 | cat      # piped, like you'll call it later: no terminal, no prompts
```
- **It prints pool and host lines:** done.
- **Exit 255, or "ssh to 'agent-pool' failed":** the user's machine isn't set up yet: ssh key,
  `~/.ssh/config`, ssh-agent, and on Windows `AGENT_POOL_SSH_BIN`. Show the user the hint `ap`
  printed and point them to the agent-pool README, sections "Local machine setup" and
  "Windows clients". Don't create keys or edit `~/.ssh` yourself; the server side needs the
  user anyway.

## 4. Optional: project setup for workers
Workers start from a fresh VM. If this project needs more than cloning to build or test (installing
dependencies, system packages, services), propose a `.agent-pool/setup.sh`, e.g.:
```bash
#!/usr/bin/env bash
set -euo pipefail
npm ci
```
Workers run it as a normal user with passwordless `sudo`. Only add what the project's README, CI
config or lockfiles show is needed. Show it to the user before committing.

## 5. Report and commit
Tell the user:
- which files changed (from the script's output)
- whether `ap capacity` worked
- anything they need to do: restart Claude Code to load the subagent, and finish ssh setup if needed

Commit `CLAUDE.md`, `.claude/agents/remote-worker.md` and `.agent-pool/setup.sh` if the user wants
them in the repo. Never commit `.claude/settings.local.json`.

## Updating later
"Update agent-pool in this repo" means: do steps 1 and 2 again. The script reports `up to date`
for anything unchanged.
