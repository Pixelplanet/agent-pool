# Security policy

agent-pool runs coding agents with **full permissions** inside sandbox VMs, hands them
credentials through a host-side proxy, and exposes a control channel (ssh) and an optional web
dashboard. Please treat security reports about it seriously, and read the
[Security model](README.md#security-model) before deploying.

## Reporting a vulnerability
Report privately through **GitHub Security Advisories**: on the repository, open
*Security* -> *Report a vulnerability*
(<https://github.com/Pixelplanet/agent-pool/security/advisories/new>). Please do **not** open a
public issue or pull request for a suspected vulnerability, and do not post real tokens or keys
anywhere, in a report or elsewhere.

Include what you found, how to reproduce it (the smallest setup that shows it; fake keys only), the
version or commit, and the impact as you see it. You will get an answer as soon as a maintainer can
look at it; this is a volunteer project, so there is no guaranteed response time. We will credit you
in the fix unless you prefer not to be named.

## What is in scope
- The scripts and units in this repository: `agentctl`, `agentctl-ssh` (the forced-command gate for
  ssh keys), `ap`, the installers, the scheduler, the dashboard collector, its nginx configuration and
  static page, the systemd units, the worker bootstrap and git guard.
- Ways to cross a boundary the documentation promises: a client key doing more than `agentctl-ssh`
  allows, one owner touching another owner's jobs, a secret (GitHub token, provider key, harness login)
  reaching a VM, a log, a snapshot, the dashboard or a process argument when it should not,
  the dashboard writing more than its fixed inbox files, command or path injection through briefs,
  chain files, config values or model names.

## What is not
- The agent inside a VM doing what its brief and the repository tell it to: that is the point of the tool.
  A job can read anything the VM holds (for the Claude subscription token, that includes the token) and use
  the network the allow-list permits; only point workers at repositories you trust.
- Vulnerabilities in third-party components (Docker Sandboxes `sbx`, Claude Code, Codex, Vibe, Antigravity, nginx,
  Tailscale, Portainer, ...): please report those to their vendors. If agent-pool makes one worse, tell us.
- Findings that need an attacker who already has root on the server, or a configuration the documentation
  warns against (for example publishing the dashboard to the internet or turning on the write routes on a
  shared host).

## Hardening reminders
Keep the GitHub token's repository list tight and protect `main` with branch protection; use the
restricted ssh keys described in the README; keep `APDASH_WRITE`/`APDASH_SECRETS` off unless you need them;
never store an OpenAI API key next to the Codex login; and never put keys in config files, briefs or chain files.
The repository includes a `.gitleaks.toml` for scanning your own fork for committed secrets.

## Supported versions
Only the latest commit on `main` is supported.
