# Dashboard

A web page that is **read-only by default**. With `APDASH_WRITE=on` it can change exactly one
thing, the model policy, and only within the bounds of the root config (see
[Saving the model policy](#saving-the-model-policy-opt-in)). With `APDASH_SECRETS=on` in the root
config as well, the Models page's **Endpoints** panel can also manage API-key endpoints (add,
edit, set/rotate/test a key, refresh a catalog, approve a host, remove key/endpoint) through a
second, separate write route (see
[Endpoint requests](#endpoint-requests-from-the-dashboard-opt-in-apdash_secrets)). It shows:
- everything running, queued (with the reason and an estimated start) and waiting in
  chains
- chain steps with their findings
- the pool budget and the server's headroom
- what the sandbox VMs cost the server right now
- per-run models and tokens

## How it fits together
```
 agentpool user (host)                          Docker (Portainer stack "agent-pool-dash")
 ┌──────────────────────────────┐              ┌──────────────────────────────────────┐
 │ agent-pool-dash.service      │ snapshot.json│ nginx (unprivileged, read-only root, │
 │  agentctl snapshot --json    │─────────────►│  no capabilities, 64 MB)             │
 │  every 5 s, no network port  │  0640, group │  /data:ro  www:ro  127.0.0.1:8090    │
 └──────────────────────────────┘  apdash      └──────────────────┬───────────────────┘
                                                                  │ tailscale serve (HTTPS)
                                                       your browser on the tailnet
```
- **The collector** (`bin/agentpool-dash-collect`, user unit `agent-pool-dash.service`) runs as
  `agentpool`, because only that user can read the pool's state and talk to its sbx daemon.
  - It writes `/var/lib/agent-pool-dash/snapshot.json`, group `apdash`, mode 0640.
  - It keeps a cache of finished chains in `/var/lib/agent-pool-dash/.chain-cache` (mode 0700,
    see "Snapshot speed" below). That is the collector's own data, not pool state, and nginx can't
    serve it: the web container only reaches the two files it aliases (`snapshot.json`,
    `policy-result.json`).
  - It has no network port.
  - It **never changes anything**: `agentctl snapshot` doesn't reap, lock or start runners, and
    the only sbx command it runs is `sbx ls`. It never runs `sbx exec`, which would boot a stopped
    VM. Tests enforce this.
- **The web container** (Portainer stack) is an unprivileged nginx.
  - It reads the snapshot (and, after a Save, `policy-result.json`) and the static page from
    this repo.
  - Its writable mounts are the inbox `/var/lib/agent-pool-dash-inbox` and the tmpfs
    `/run/agent-pool-dash-secrets` (mounted at `/inbox-secrets`), and nginx writes there only
    when Save is enabled: one fixed file each, `policy-request.json` and `request.json`.
  - It can't reach the pool, the sbx daemon, Docker or the Claude token.
  - It is published on `127.0.0.1` only. You reach it through Tailscale.
- **Portainer** manages the web part: logs, restart, health, redeploy. It doesn't manage the
  sandboxes; this page is where you see them.

The snapshot is built from an **allowlist** of fields. It never contains briefs, followup
messages, setup scripts, `result.md` contents, logs, raw script commands, or tokens. Error texts
are cut to 300 characters, and only an explicit `FINDINGS: ...` line (capped at 120 chars) is kept
in archived job history.

## Setup
1. `sudo git pull` in `/opt/agent-pool` and `sudo ./install.sh` (safe to rerun). It creates the
   `apdash` group and `/var/lib/agent-pool-dash`, starts `agent-pool-dash.service`, and prints the
   group's gid. Check it with:
   ```bash
   sudo systemctl --user -M agentpool@ status agent-pool-dash
   sudo -u agentpool jq '.generated_at, .warnings' /var/lib/agent-pool-dash/snapshot.json
   ```
2. **Portainer:** Stacks → Add stack, name `agent-pool-dash`. Choose one of the two build methods:
   - **Repository** (Portainer clones the repo itself; the public repo needs no credentials):

     | Field | Value |
     |---|---|
     | Repository URL | `https://github.com/Pixelplanet/agent-pool` |
     | Repository reference | `refs/heads/main` |
     | Compose path | `deploy/dashboard/compose.yml` |
     | Authentication | off for the public repo. Only for a private fork: on, with your GitHub username and a fine-grained token with **read-only** access to that fork's contents |
     | Environment variables | `APDASH_GID` = the gid printed by install.sh; optional `APDASH_OWNER_LOGIN` (step 3) and `APDASH_WRITE` ([Saving the model policy](#saving-the-model-policy-opt-in)) |

     Optional: turn on *GitOps updates* (polling) so Portainer redeploys when `main` changes.
   - **Web editor** (no repo access needed): paste the contents of
     `/opt/agent-pool/deploy/dashboard/compose.yml` and add the `APDASH_GID` variable. This works
     because the compose file only uses absolute paths on the host.

   Deploy. (Without Portainer: `cd /opt/agent-pool/deploy/dashboard && APDASH_GID=<gid> docker
   compose up -d`.)
   - Either way, the container serves the page and the nginx config from `/opt/agent-pool` on
     the host (absolute bind mounts), not from Portainer's own clone. So **keep `/opt/agent-pool`
     up to date with `git pull`**; Portainer's clone only provides the compose file.
   - The compose file bind-mounts absolute paths under `/opt/agent-pool`. So `git pull` there
     updates the page itself, with no redeploy needed. **Changes to `deploy/dashboard/conf/` or
     `deploy/dashboard/templates/` (nginx) need a restart of the stack, and changes to
     `compose.yml` a redeploy.** The nginx config depends on the template and the environment
     that `compose.yml` provides; with an older compose file nginx refuses to start. After a
     pull, rerun `sudo ./install.sh`; it restarts the collector so it picks up its updates.
   - Port: `127.0.0.1:8090`. To change it, set `APDASH_PORT`.
3. **Tailscale** (once, as root):
   ```bash
   tailscale serve --bg --https=8443 http://127.0.0.1:8090
   ```
   Open `https://<your-server-tailnet-name>:8443` on your PC (the MagicDNS name `tailscale serve` prints). Undo with
   `tailscale serve --https=8443 off`. Tailscale needs MagicDNS and HTTPS certificates enabled for
   the tailnet. In your Tailscale ACLs you can restrict port 8443 on this server to yourself.
4. **Owner login (recommended):** set `APDASH_OWNER_LOGIN` in the stack's environment to your
   Tailscale login (as shown by `tailscale status` or the admin console, e.g. `you@github` or
   `you@example.com`) and redeploy. Then every page and file except `/healthz` answers 403
   unless the request carries that login in the `Tailscale-User-Login` header, which
   `tailscale serve` adds for tailnet users. The comparison ignores case. Unset or empty means
   no login check (as before). The value goes into the nginx config, so set only a plain login.

**Who can read it:** besides you over Tailscale, anything running *on the server itself* can
reach `127.0.0.1:8090`: other local accounts, website processes, containers with host
networking. The page holds job metadata (repos, branches, step names, models, tokens), not
briefs, results or secrets, but keep that in mind on a shared host. The owner login check only
helps against requests coming through `tailscale serve`; a local process can send the header
itself.

## Saving the model policy (opt-in)
The Models page (`models.html`, the **Models** button in the header) always shows the model policy and can copy a ready-made `agentctl models set`
command. One-click **Save** is off by default. When it is off, `PUT /api/model-policy` answers
403 and nothing else differs from the read-only setup.

**What Save can change:** only the model policy (`/var/lib/agent-pool/model-policy.json`):
order, avoid and block lists, `unlisted` and notes per target. agentctl validates every request
against the root config `/etc/agent-pool/config`: the policy can reorder or narrow what the
config allows, never widen it, and it can't undo the root pins `MODEL_PINNED_AVOID` and
`MODEL_PINNED_BLOCK`. The web side never writes the config, the pool state or anything else.

**How a Save travels:**
1. The page sends `PUT api/model-policy` with `{request_id, base_rev, policy}`.
2. nginx checks the guards below and writes the body to the one fixed file
   `/inbox/policy-request.json` (host: `/var/lib/agent-pool-dash-inbox`, agentpool:apdash, 2770).
3. The user unit `agent-pool-policy.path` (agentpool) sees the file and starts
   `agent-pool-policy.service`, which runs `agentctl models apply-inbox`: it moves the file out
   of the inbox, refuses symlinks, non-regular files and anything over 32 KB, validates it, checks
   `base_rev` (a stale page is refused), applies it as `by: dashboard` and writes
   `/var/lib/agent-pool-dash/policy-result.json`.
4. The page polls `GET api/policy-result.json` until its `request_id` appears and shows the new
   revision or the error.

**The result file** (`policy-result.json`, 0640, group apdash) is written after every policy
write, not only after a Save: `agentctl models init`, `set` and `rollback` write it too, and so
does a refused Save. A CLI write keeps the last dashboard request's `request_id`, `ok`, `rev` and
`error` (a page may still be waiting for them) and refreshes only `current` and `at`; when there
was no dashboard request it writes `request_id: null` with `rev` = `current.rev`.
```json
{"request_id": "…" | null, "ok": true, "rev": 7, "error": null, "at": 1796822000,
 "current": {"rev": 7, "updated_at": "…", "updated_by": "dashboard",
             "policy": {"schema": 1, "target_order": [...], "targets": {...}}}}
```
`current` is the server's policy at that moment (null when there is none). The CLI skips the file
silently when `/var/lib/agent-pool-dash` doesn't exist or isn't writable; a write never fails
because of it. `agentctl snapshot` never writes it.

**Which revision the page edits:** the snapshot can be several seconds behind the policy, so the
Models page also reads `policy-result.json` when it loads and on every snapshot poll (404 = no
write yet; the browser console then shows a harmless 404). When `current.rev` is newer than the
snapshot's `models.rev`, `current.policy` is the base the draft is built on. Catalogs, defaults and
locked rows still come from the snapshot. The base never moves back to an older revision, so
reloading right after a Save edits the saved revision even while the snapshot still shows the
previous one.

**When the policy changes while you edit** (another Save, `agentctl models set`, a rollback),
or a Save is refused as stale, the page rebases your draft instead of throwing it away. The new
base is the server's current policy, and each target is decided against the revision you started
from:
- changed only in your draft: your version;
- changed only on the server: the server's version;
- changed in both: your version, marked "check" in the target list and named in the footer
  ("Changed on the server too, check before saving").

The target order follows the same rule. A banner says which revisions were involved, and the
footer lists what is still pending against the new base; Save again when it looks right (no
reload needed). If nothing of the draft is left, it is dropped. Discard throws the draft away and
shows the server's policy.

**Guards on the write location** (all must hold, otherwise 403; anything not listed is refused):
- Save enabled in the stack (`APDASH_WRITE=on`) and `APDASH_OWNER_LOGIN` set: an empty login
  never matches, so Save without an owner login stays closed.
- `Tailscale-User-Login` equals `APDASH_OWNER_LOGIN`.
- Method `PUT` only (so a CORS preflight never succeeds), header `X-Apdash-Write: 1`,
  `Sec-Fetch-Site: same-origin`, `Origin` (when sent) naming this host, `Content-Type:
  application/json`.
- At most 32 KB per request and 6 saves a minute (429 beyond that).
- Only `/api/model-policy`, only to `/inbox/policy-request.json`, without creating directories.
  Every other path stays GET-only.

**Enabling it:**
1. In `/etc/agent-pool/config` set `APDASH_WRITE=on` (the page then shows the Save button), and
   rerun `sudo ./install.sh` (it enables `agent-pool-policy.path`; with `APDASH_WRITE` off it
   disables it).
2. In the Portainer stack's environment set `APDASH_WRITE=on` and `APDASH_OWNER_LOGIN=<your
   Tailscale login>`, then redeploy. Never put the login into the repo.
3. Recommended: limit port 8443 on this server to your own devices in the Tailscale ACLs, e.g.
   ```json
   {"grants": [{"src": ["you@example.com"], "dst": ["tag:agent-pool"], "ip": ["tcp:8443"]}]}
   ```
   (with the server tagged `tag:agent-pool`, and no other rule granting that port).
4. Check: `sudo systemctl --user -M agentpool@ status agent-pool-policy.path` is active, and a
   Save on the page reports a new revision. `agentctl models log` lists it.

**Disabling it:** set `APDASH_WRITE=off` (or remove it) in the stack and redeploy; set it off in
`/etc/agent-pool/config` and rerun `sudo ./install.sh`. Either one alone already blocks Save:
with the config off, `agentctl models apply-inbox` refuses every request (and reports that to the
page) even before install.sh has disabled the path unit.

**Rolling back a change:** every change gets a revision and an audit line.
```bash
sudo -u agentpool /opt/agent-pool/bin/agentctl models log 10       # who changed what, when
sudo -u agentpool /opt/agent-pool/bin/agentctl models rollback 6   # restore revision 6
```
`MODEL_POLICY=off` in `/etc/agent-pool/config` switches policy enforcement off altogether.

**Residual risk:** any process *on the server* can reach `127.0.0.1:8090` directly and forge
every header, the login included. So with Save on, a local process could change the model
policy, within the config bounds and pins above (at worst blocking models down to the last
usable one per target, preferring a costlier allowed model, or writing a misleading owner
note). This is acceptable on a single-owner host: every write is audited and can be rolled
back, and the root pins cap the damage. On a shared host, leave Save off.

**If Save hangs or fails:** `sudo journalctl _SYSTEMD_USER_UNIT=agent-pool-policy.service -n 50`.
If the service failed repeatedly, systemd stops the path unit after its trigger limit: fix the
cause, then `sudo systemctl --user -M agentpool@ reset-failed agent-pool-policy.path
agent-pool-policy.service` and `... start agent-pool-policy.path`. A 403 on Save means a guard
did not match (check the stack env and that you open the page through `tailscale serve`); a 500
usually means the inbox is missing or not writable for group apdash (rerun `sudo ./install.sh`).

**Don't** publish it through Nginx Proxy Manager, Tailscale Funnel or a `0.0.0.0` port. It is
meant for you only.

## Write-path security (both routes)
The two write routes (model policy, endpoints) share one design. What the web container can and
cannot do:
- **It can only drop a file.** nginx (DAV `PUT`, `create_full_put_path off`) writes the request body
  to one fixed file per route in a write-only **inbox**: `policy-request.json` in
  `/var/lib/agent-pool-dash-inbox`, `request.json` in the tmpfs `/run/agent-pool-dash-secrets`. Those
  two directories are the container's only writable mounts. It cannot reach `agentctl`, sbx, Docker,
  the Claude token, the pool's state dir or its lock.
- **A systemd path unit applies it** as `agentpool`, outside the container: `agent-pool-policy.path`
  and `agent-pool-secrets.path` watch the inbox and start the matching service, which runs
  `agentctl models apply-inbox` / `provider apply-inbox`. These move the file out of the inbox first,
  refuse symlinks, non-regular files and oversize bodies, validate the content as data (the same
  regexes and bounds as the CLI), check `base_rev` and the root-config switches, and report the outcome
  in a result file. The policy unit has no network (AF_UNIX only); the secrets unit needs it for the key
  test and says so in its own unit file.
- **The root config is never written** by this path: `/etc/agent-pool/config` is sourced as bash, so any
  write to it would be code execution. Requests can only reorder or narrow what the config allows, never
  widen it, and cannot undo the root pins.
- **CSRF and cross-origin guards** (all must hold, otherwise 403): method `PUT` only (a CORS preflight
  never succeeds), `X-Apdash-Write: 1`, `Sec-Fetch-Site: same-origin`, an `Origin` naming this host,
  `Content-Type: application/json`, a body size cap and a rate limit. The CSP is `script-src 'self'` and
  `frame-ancestors 'none'`; the JS is static and same-origin.
- **Fail-closed login.** `APDASH_OWNER_LOGIN` is matched against the `Tailscale-User-Login` header by two
  nginx `map`s (`deploy/dashboard/templates/apdash.conf.template`): an empty or unrendered login counts
  as "not configured", and the write location requires a configured login **and** a match, so a missing
  variable can never open it. `APDASH_WRITE` is off unless it is exactly `on`.
- **Tests** check that the nginx config has exactly one non-GET location per route, each with the
  guards; that `compose.yml` has exactly the two writable mounts; that the ssh wrapper refuses the
  write subcommands; and that the collector never runs anything that changes state.

## Endpoint requests from the dashboard (opt-in, `APDASH_SECRETS`)

The Models page's **Endpoints** panel (above the target editors) shows the subscription logins
(claude, agy, codex, read-only) and one card per API-key endpoint: preset, wire → harness, base
URL and host (with a `pending`/`approved` badge), key status (`set · …ab12 · test ok` or `no key`;
never more than the last 4 characters), network allowed, live-catalog count and age or `truncated`,
price source, `max N jobs`, and for OpenRouter the key's limit/usage. Its buttons — **Set/rotate
key**, **Test**, **Refresh models**, **Remove key**, **Edit**, **Delete**, **Show models** (scrolls
to that target's editor) and **Add endpoint** — send endpoint requests through their own write
route. Everything is off unless the root config has `APDASH_SECRETS=on`: the cards then show
read-only with a note, and `agentctl provider apply-inbox` refuses every request with the fixed
code `disabled`, however it arrives. Endpoint model and key handling: [PROVIDERS.md](PROVIDERS.md); turning it on: docs/AGENTS.md, "Owner runbook: turning on dashboard endpoint changes".

**How a request travels:**
1. The page sends `PUT api/provider` with `{request_id, base_rev, op, name, provider?, key?,
   force_untested?, confirm?}` where `op` is one of `add|edit|set_key|rm_key|rm|test|refresh|
   approve_host` and `base_rev` is the registry revision the page saw (`providers_rev` in the
   snapshot). The key field is a CSS-masked text input with `autocomplete="new-password"` (a
   password field would invite the browser to offer saving it); the field is cleared right after
   sending and the key is never shown again.
2. nginx checks the same guards as the policy Save (owner login, `X-Apdash-Write`,
   `Sec-Fetch-Site: same-origin`, Origin, JSON content type, `APDASH_WRITE=on` in the stack) plus
   its own rate limit (3/minute, burst 1) and a **4 KB** body cap, and writes the body to the one
   fixed file `/inbox-secrets/request.json` — a separate bind mount of the tmpfs directory
   `/run/agent-pool-dash-secrets` (agentpool:apdash, 2770, from
   `deploy/dashboard/tmpfiles.d/agent-pool-dash-secrets.conf`), so a key at rest is in RAM only.
   The access log never logs the body.
3. The user unit `agent-pool-secrets.path` sees the file and starts `agent-pool-secrets.service`
   (separate from the policy unit because applying a request needs the network for the key test
   and catalog discovery; the policy unit keeps AF_UNIX only). It runs
   `agentctl provider apply-inbox`, which moves the request into a private file under
   `$XDG_RUNTIME_DIR` (tmpfs, 0600), checks regular-file/no-symlink/at-most-4-KB, parses it into
   variables and deletes the file at once — the key then lives only in that process's memory.
   It checks `base_rev` against the registry rev (else `stale`) and `APDASH_SECRETS=on` plus
   `APDASH_WRITE=on` (else `disabled`), then applies the request through the same
   `provider_apply` as the CLI (`by=dashboard`, one audit line per change in `providers.log`:
   time, actor, op, name, host, fixed outcome code, last4 — never key material).
4. The outcome goes to `provider-result.json` (0640, group apdash):
   `{request_id, ok, code, provider}` where `provider` is the endpoint's public view (no
   placeholder, no key) and `code` is a fixed word (`ok`, `auth_failed`, `unreachable`,
   `untested`, `bad_key`, `stale`, `disabled`, `host_not_allowed`, `host_pending`,
   `host_collision`, `wire_not_allowed`, `bad_url`, `bad_request`, `private_address`, …) — never
   a provider response body, which could echo part of a key. The page polls
   `GET api/provider-result.json` for its `request_id` and shows the outcome, e.g. "key stored ·
   auth ok · 312 models". For `untested` (a 401 on a probe-only path) it offers **Store anyway**,
   which asks for the key again with `force_untested`.
5. The snapshot carries the panel's data: `providers` (the public registry view), `providers_rev`,
   `provider_hosts_allowed`, `provider_hosts_dashboard`, `apdash_secrets` and the `codex` block.
   It never calls `sbx secret ls`; the tick reconciles `key.set` against sbx (presence only).

**Host approval:** in the Add-endpoint form the host is checked live against
`provider_hosts_allowed`. Outside it, with `PROVIDER_HOSTS_DASHBOARD=approve` in the root config,
Save stores the endpoint as `pending`; approving it (every sandbox may then reach the host once a
key is set) takes a second confirmation on its card where the host must be typed. With
`PROVIDER_HOSTS_DASHBOARD=off` the form says so and Save stays disabled. **Remove key** and
**Delete** likewise need the endpoint name typed. A deleted endpoint's policy entries stay and
show as orphaned in the editor.

**Threats this route adds** (on top of the model-policy Save's):

| Threat | Mitigation | Residual |
|---|---|---|
| Hijacked owner session swapping in an attacker's key or approving an attacker's host | Off by default (`APDASH_SECRETS=off`), root host allow-list, typed confirmation for new hosts and destructive actions, keys bound to their exact host (a host change unbinds the key), no read-back beyond last4, audit log in `providers.log` | Accepted: the attacker can delete/replace keys on allowed hosts, or approve a host they control and store their own key for it — visible in the log. |
| A key re-pointed at another host | Host-bound invariant: `edit` to a new host drops the key, retires the placeholder and removes the network rule | None known |
| Key leaking through logs, the result file, the snapshot or argv | Key only in memory and on stdin to sbx/curl; fixed outcome codes only; the request file is deleted at once after parsing; the secret-hygiene test (tests/test.sh sections 59/60) sweeps for the sentinel | sbx's own secret store is plaintext on disk under `~agentpool/.config/com.docker.sandboxes`, and swap is unencrypted — do not claim "never on disk" |
| Browser saving or shoulder-surfing the key | Masked text field with `autocomplete="new-password"`, cleared after sending | Browser-dependent |
| Local process forging headers to 127.0.0.1:8090 | The `APDASH_SECRETS` switch and the root-config bounds cap the damage (hosts, wires, endpoint count, max_jobs) | Accepted on a single-owner host, as for the policy Save |

**Enabling it** (full runbook in docs/AGENTS.md): set `APDASH_SECRETS=on` (and `APDASH_WRITE=on`)
in `/etc/agent-pool/config`, rerun `sudo ./install.sh` (it installs the tmpfiles.d entry and
enables `agent-pool-secrets.path` only with the switch on), and make sure the stack has
`APDASH_WRITE=on` and `APDASH_OWNER_LOGIN` set. **Disabling/rollback:** set `APDASH_SECRETS=off`,
wait until the inbox is empty, then `systemctl --user disable --now agent-pool-secrets.path`;
the units, the tmpfiles.d entry and the nginx location go with a revert (`agentctl provider
export-config` prints what a revert to config-only endpoints would orphan). With the switch off, `apply-inbox` refuses every request even before install.sh disables
the path unit.

## Snapshot speed
`agentctl snapshot` is read-only and builds every chain's status from its jobs' files, which costs
a few jq calls per step. With dozens of chains that took 10-15 s per snapshot, so the page lagged
behind. Two things keep it short (about 1 s for 40 chains, most of it the 1 s CPU sample of
`agentpool-vmstat`, which now runs in the background together with `sbx ls`):
- **Chain cache:** the collector sets `AGENTPOOL_SNAPSHOT_CACHE=/var/lib/agent-pool-dash/.chain-cache`.
  A chain whose steps are all final (done, skipped, unfinished, failed, timed out, stopped, cancelled, deleted)
  is stored there with a key made of the inode, size and mtime of every file its line is built
  from: the chain file, its jobs' `meta.json` and `result.N.md`, the root config and `agentctl`
  itself. Any change (a resume, `chain set`, a deleted job, a new result, a config change) misses the
  cache and the chain is computed again. Running chains are never cached. The chain lines hold
  nothing time-relative, so a cached line is exactly what a fresh run would print. Entries of
  deleted chains are removed.
- Without the variable (tests, manual runs) nothing is cached. A cache directory inside the pool's
  state dir is refused, so `agentctl snapshot` still never writes there. To turn the cache off, set
  `AGENTPOOL_SNAPSHOT_CACHE=` (empty) for the collector; deleting the directory is always safe.

## Persistent job stats & history
When an agent deletes finished jobs (`ap delete ID`, `ap chain delete ID`) or `agentctl gc` reaps
expired jobs, `agentctl` archives lightweight sanitized stats into `$STATE_DIR/history.jsonl` before
deleting `$STATE_DIR/jobs/<id>`:
- **Kept fields:** job id, owner, label, repo, branch, `pr_url`, chain id/name/step, profile/size,
  model/provider/effort, status, short error, timestamps (`created_at`, `started_at`,
  `finished_at`, `deleted_at`), per-run duration/usage/memory summaries, total tokens, `$cost_usd`,
  and the single `FINDINGS:` line.
- **Never kept:** briefs, followup messages, setup scripts, `result.md` body, raw logs, session ids,
  runner PIDs, or raw `--run` script commands.
- **Retention & config (`/etc/agent-pool/config`):** `HISTORY_ENABLED=on`, `HISTORY_MAX_DAYS=90`,
  `HISTORY_MAX_ENTRIES=2000`, `DASHBOARD_HISTORY_LIMIT=200`. Old and duplicate entries are pruned on
  `agentctl gc`.
- **CLI query:** `ap history [--limit N] [--status S] [--repo R] [--mine] [--json]`.
- `snapshot.json` reads `history.jsonl` without locking or writing, deduplicates against live jobs,
  and exposes `.history.summary` (`last_24h`, `last_7d`, `all_time`) plus `.history.jobs`.

## What you see
- **Top KPI cards:**
  - **Pool capacity:** CPU cores and RAM used out of the pool budget, running/queued/waiting counts,
    and configured run limits.
  - **Server & storage:** host free RAM, load averages (1/5/15m), headroom floors, free disk space,
    and breakdown between VM disks (stopped ones keep their disk until deleted) and job data.
  - **Job stats & spend:** toggleable `24h`, `7d`, and `All` summary powered by `history.summary`
    (finished + archived count, pass rate, API/estimated spend, compute time, output and cache-read
    tokens).
  - Below the cards: per-profile start readiness pills.
- **Timeline — past, running & planned:** a two-column Gantt chart with a sticky left swimlane
  column and a horizontally scrollable / drag-to-pan time track:
  - **Lane labels:** the flow's or job's name, then its short description (the flow's own, else the
    running step's job's; full text on hover), then repo or size. A description derived from the
    brief because none was given (`description_auto`) is shown dimmer and italic. The run inspector
    starts with a **Description** row; flow cards show the flow's description under its name, and the
    history search matches descriptions too.
  - **Zoom ranges:** `Auto`, `6h`, `12h`, `24h`, `3d`, `7d`, plus `Jump to now`.
  - **Layers:** toggle **Past & deleted** runs (from `history.jobs`, shown dashed) and **Planned
    flow steps** (projected downstream `waiting` jobs and deferred followups).
  - **Running jobs:** solid elapsed fill up to NOW, vertical green p75 likely-finish marker when
    historical runs exist, and hatched bar to the hard run limit.
  - **Queued jobs:** dashed bars at their historical/scheduler ETA (dotted at NOW if waiting on
    host RAM/load); high-priority jobs show a `high` badge.
  - **CPU concurrency strip:** aligned SVG step chart directly under the lanes showing past and
    projected CPU usage against `POOL_CPUS`.
  - Hover any bar for a detailed tooltip, or click any bar to open the **Run Inspector** below.
- **Insights & right-sizing:** profile RAM/CPU right-sizing recommendations (`oversized` /
  `undersized` when `>= 2` runs or any OOM kill are recorded) plus spend, pass rate, and runtime
  breakdowns by model/provider and repository.
- **Sandbox VMs on the server:** per running VM:
  - **used in VM:** what the job uses inside the VM (without the guest's file cache), from the
    runner's 15 s samples; "at limit" when it has been at >= 90 % of its RAM. The figure to size
    profiles by;
  - **host RAM (touched):** the memory its process tree uses on the host, with shared pages counted once
    (PSS), out of its allocation. It includes the VM's own overhead (VM monitor, file sharing),
    so it can be slightly above the allocation; the guest itself can't use more. Resident memory
    (RSS) counts the guest's memory again for every helper process that maps it, so it reads
    higher; the tooltip shows both. It includes every page the guest touched, its file cache too,
    so a job that only reads files can fill it;
  - **CPU:** 0–100 % of the cores the VM was given (the tooltip has "% of one core");
  - **start time;**

  plus the total of all VMs and, if readable, the sbx service's cgroup as a cross-check. A VM keeps
  RAM it has touched until it stops; finished jobs' VMs are stopped. A VM is matched to its job by
  start time ("matched by heuristic"), because sbx doesn't expose a direct link. "Not matched"
  with no running job means an orphan VM, which also shows up as a warning.
- **Chains and jobs:** everything running, queued or waiting.
  - **Chains**, step by step: each step's sandbox, peak RAM (or current use while it runs, and OOM kills), requested model and effort, run limit, state (with the extra turns and the check's result for a repeat-until-done step),
    times, output tokens and findings, and why steps were skipped or cancelled.
  - The number in the Sandbox column counts the chain's sandboxes. A filled number is the step
    that creates the sandbox; a dashed one is a later step that continues in it (`followup_of`).
  - Before a step has run, the model shown is the one requested; afterwards, the one it used.
  - **When:** when the step's run started and ended and how long it ran, plus how long it was
    queued for resources first (shown from 1 minute). A queued step shows since when it waits.
  - Under each chain's name: when it started (and ended), its total time, and how much of it
    some step was running and how much a step was ready but **queued for resources** (pool budget,
    server RAM or load). The rest is waiting between steps. A long queue time explains a slow chain.
    A step is "ready" once everything it waits for has finished; these times are worked out in the
    page from the jobs' run logs.
  - A waiting step shows in **When** what it waits for and its condition ("after review_code,
    only if findings(review_code) > 0"), with step names instead of job ids.
  - **Individual jobs** (started on their own, not in a chain) that are still active are listed
    below the chains in one block that looks like a chain, marked with a dotted line: each row is
    its own job in its own sandbox. Followups waiting on such a job get a row of their own.
  - Chains with steps still running, queued or waiting are listed in full. Once no step can run
    any more, a chain moves to **Finished chains** (latest 20, most recent first) as one line with
    its result, when it finished, its step counts and output tokens; click it for the steps.
    The result is `done` unless a step failed, timed out, stayed unfinished, was stopped or cancelled. A skipped
    step (its condition was false) counts as fine.
- **Finished & history:** unifies finished jobs still on disk with archived deleted runs from
  `history.jsonl`, filterable by source (`All` / `On disk` / `Deleted`), status, time range, and text
  search; click any row to inspect run logs, models, costs, and findings.
- **Models page** (`models.html`, header button **Models**, back with **← Dashboard**): above the
  policy editor, the **Endpoints** panel (subscription cards and one card per API endpoint; with
  `APDASH_SECRETS=on` their key/support buttons work, see
  [Endpoint requests](#endpoint-requests-from-the-dashboard-opt-in-apdash_secrets)); then the
  owner's model policy, one harness or provider at a time.
  - **Left column:** the targets in their target order, each with a short summary ("3 allowed ·
    1 avoid · new: allow") and a dot when it has pending changes. ↑/↓ below it (or Alt+↑/↓ on a
    target) change the target order. On narrow screens it is a tab bar above the editor.
  - **Main area:** the target's default and start flag, then two lists. **Allowed** (right): the
    models agents may use, top first; the first one that is not "avoid" is the default.
    **Available** (left): every other catalog model. A line above the list says what they are under
    the **New models** setting (not allowed, or usable unranked); a row only adds a tag when it
    differs: `blocked` (explicit, shown as the pressed toggle), `blocked by PATTERN`, `allowed, by
    pattern` or `locked` (root config). Taking a model off the allowed list does not block it
    (unless the saved policy already did), so moving it there and back leaves no change; Block (B)
    blocks explicitly. Both lists have a filter ("N of M"), multi-select (click, Shift, Ctrl), double-click or
    Enter to move, ›/» and ‹/« to move the selection or everything the filter shows, ↑/↓ (Alt+↑/↓)
    to reorder, A for avoid, B for an explicit block (on the right list: remove and block, e.g. a `prefix*`), and a field to add a name or `prefix*`.
    Below: **New models** allow | block and the owner note.
  - **Pending changes show where they happen**, compared with the saved policy: `new` (green) on
    newly allowed models, `removed` (red) on models taken off the list, `was N` on the ones whose order
    relative to the others changed, a ringed avoid/block toggle when it changed (`was avoid` /
    `was blocked` when switched off), a green or red edge on models that become usable or
    blocked (for example after switching new models to allow), and `changed` next to the settings.
    Moved models stay selected and scroll into view; if the other list's filter hides them, a note
    offers to clear it. **Reset** discards the shown target's changes.
  - **Footer** (stays at the bottom): the number of pending changes (Show changes lists them),
    checks that would make agentctl refuse the policy, **Discard**, **Copy apply command** and,
    with Save enabled, **Save** (see above). The draft stays in the page while the snapshot updates;
    if the policy changes on the server meanwhile, a banner says so. While a Save is on its way the
    editor is frozen; after it, the saved policy is the new base right away. Leaving the page with
    a draft asks first.

The pages refresh every 5 seconds. A single missed update shows nothing. If no new data has
arrived for 60 seconds, a banner says so and tells you what to check.

The **Theme** button (top right) switches between the system setting, dark and light. The choice
is kept in that browser.

## Local preview
To work on the page without the server, run this in the repo (needs only Node):
```bash
node deploy/dashboard/preview/serve.js            # http://127.0.0.1:8091 (Models: /models.html), made-up jobs and chains
node deploy/dashboard/preview/serve.js --freeze   # data stops updating: the banner shows after 60 s
node deploy/dashboard/preview/serve.js --empty    # an idle pool
node deploy/dashboard/preview/serve.js --snap-lag 0   # the snapshot shows policy changes at once (default: 20 s behind)
node deploy/dashboard/preview/serve.js --no-secrets   # apdash_secrets false (the Endpoints panel is read-only)
```
Save works in the preview (in memory), and so do endpoint requests (`PUT api/provider`): the
preview applies them to its made-up endpoints (`set_key` with a key containing "wrong" answers
`auth_failed`/`untested`), keeps only a last-4, and never stores a key. To try the rebase, open the Models page, make a change,
then open `/api/_preview/server-change?target=claude&what=note` (or `what=order`,
`what=target-order`) in another tab: it changes the policy "on the server" as `agentctl models set`
would. That endpoint exists only in the preview.
It serves `deploy/dashboard/www` with the same Content-Security-Policy as the real nginx config.
The sample data is built in `serve.js`; keep it in step with `agentctl snapshot` when fields change.

## Troubleshooting
- **"Couldn't load the snapshot":** the container can't read the file. Check that `APDASH_GID`
  matches `getent group apdash`, that the file is mode 0640 with group apdash, and that the
  directory is 2750.
- **"No new data" banner:** `sudo journalctl _SYSTEMD_USER_UNIT=agent-pool-dash.service -n 50` (the
  collector's log; it also records why the last snapshot failed in `last_error`).
- **"VM stats unavailable" / no VMs listed while jobs run:** run
  `sudo -u agentpool /opt/agent-pool/bin/agentpool-vmstat | jq` to see what it finds.

## To verify once on the server
These couldn't be checked without the real host. The page still works if any of them turns out
differently, but some numbers may be less precise.
- **VM process to sandbox:** with one sandbox running, compare `sudo -iu agentpool sbx ls --json`
  with the docklet's `/proc/<pid>/cmdline`, `environ` and `~/.sbx/vm-run-*/v-*/.sailor-owner`. If
  one of them names the sandbox, the matching can become exact instead of time-based.
- **Accuracy of RSS:** compare the VM's RSS with `free -m` inside the guest (one manual
  `sbx exec`) and with the host's MemAvailable change.
- **Cgroup:** `systemd-cgls --user-unit sbx-daemon.service`. Are the VM processes inside it?
- **Docker version:** 28 or newer, so `127.0.0.1` ports aren't reachable from the LAN.
- **Resource limits:** do `CPUQuota`/`MemoryMax` apply to agentpool's user units (cgroup delegation)?
- **Job runners as units** (not dashboard-specific, but new in the same change): while a job runs,
  `sudo systemctl --user -M agentpool@ list-units 'agent-pool-run-*'` should list its runner, and
  `agentctl stop <id>` should end it. If anything misbehaves, set `RUNNER_SPAWN=setsid` in
  `/etc/agent-pool/config` to go back to detached runners.
