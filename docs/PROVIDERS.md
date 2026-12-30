# Providers, endpoints and harnesses: how they work

Reference for how agent-pool talks to model providers and what each worker CLI ("harness") needs.
Day-to-day use is in [AGENTS.md](AGENTS.md) (for agents) and `config/config.example` (for the admin).
Facts marked *(observed)* were checked against the real tool; everything else follows the code in
`bin/agentctl`.

## Harnesses and endpoints
A **harness** is the worker CLI that runs in the VM:

| Harness | CLI | Login | Selected with |
|---|---|---|---|
| `claude` (default) | Claude Code | Claude OAuth token (`claude.env`) or an Anthropic key kept in the sbx proxy | no flag |
| `agy` | Google Antigravity | Gemini API key or a host-proxied subscription OAuth session | `--harness agy` |
| `codex` | OpenAI Codex CLI | ChatGPT subscription login kept in the sbx proxy (never an API key) | `--harness codex` |
| `vibe` | Mistral Vibe | Vibe API key kept in the sbx proxy | `--harness vibe` |

An **endpoint** is one wire API with a base URL, a key, a harness and a model catalog. There are two kinds:
- **Subscription endpoints** (fixed): `claude`, `agy`, `codex`, `vibe`. They are targets of the
  [model policy](AGENTS.md#model-and-effort) and have caps like `AGY_MAX_JOBS`.
- **API-key endpoints**: `provider:NAME`, run by Claude Code against an Anthropic-compatible
  base URL (`--provider NAME`). They are defined in the provider **registry** (below), or, as a
  legacy path, by `PROVIDER_<n>_*` lines in `/etc/agent-pool/config`.

The word "provider" stays in the CLI: `--provider NAME`, `ap providers`, `agentctl provider ...`.

## The registry
`$STATE_DIR/providers.json` (0640, written atomically, with a `rev` checked on every write) holds every
API-key endpoint. The root config holds only the caps the registry can never exceed:
`PROVIDER_HOSTS_ALLOWED` (exact hostnames), `PROVIDER_HOSTS_DASHBOARD` (`off` or `approve`),
`PROVIDER_WIRES_ALLOWED`, `PROVIDER_MAX`, `PROVIDER_MAX_JOBS_CAP`, `PROVIDER_REFRESH_H`, and the
switches `APDASH_WRITE` / `APDASH_SECRETS`. A `PROVIDER_<n>_URL` in the config is only read for a name the
registry lacks (`provider migrate` moves such names into the registry). An unreadable registry fails
closed: no provider is offered until it is fixed.

```json
{"schema":1,"rev":7,"updated_by":"cli|dashboard|tick|migrate","providers":{
  "openrouter":{"enabled":true,"preset":"openrouter","wire":"anthropic","harness":"claude",
    "base_url":"https://openrouter.ai/api","host":"openrouter.ai","host_state":"allowed",
    "default":"...","small":"...","prices":"auto","max_jobs":2,
    "discovery":{"mode":"public","url":"...","shape":"openrouter"},
    "key":{"set":true,"placeholder":"agentpool-provider-openrouter-<16 hex>","last4":"ab12",
           "test":"ok","limit_usd":50,"usage_usd":3.2},
    "net":{"allowed":true,"rule_id":"..."}}},
  "retired":[{"name":"...","placeholder":"...","host":"...","reason":"host_change|rm_key|rm"}]}
```
- Names are `[a-z0-9_]{1,32}`. `wire` is `anthropic` (Claude Code); `harness` follows from it.
- `host_state` is computed, not trusted: `allowed` while the host is in `PROVIDER_HOSTS_ALLOWED`,
  `approved` only while `PROVIDER_HOSTS_DASHBOARD=approve` (turning approvals off revokes them), else
  `pending`. Jobs run only on `allowed`/`approved` hosts.
- Registry entries have no `env` field: arbitrary environment words stay config-only
  (`PROVIDER_<n>_ENV`), because they come close to code execution.
- `max_jobs` is the concurrent-job cap of the endpoint (default 2, at most `PROVIDER_MAX_JOBS_CAP`,
  default 4). Queue reason: `harness limit (provider:NAME: max N concurrent)`. agent-pool has **no spend
  caps**: set a limit on the key at the provider.
- Presets (`openrouter`, `deepseek`, `moonshot`, `zai`, `minimax`, `qwen`) carry the base URL, the
  catalog mode and URL, the key-check URL and the default `max_jobs`. A preset applies only while the
  endpoint's host is the preset's host; otherwise the endpoint behaves as `custom`.

CLI (admin only, refused over ssh): `provider list [--json]`, `add`, `edit`, `set-key`, `test`,
`refresh`, `approve-host`, `rm-key`, `rm`, `migrate [--dry-run]`, `export-config`, `apply-inbox`. The CLI
and the dashboard use one internal function (`provider_apply`), so they behave alike and share tests.
Every change appends one line to `$STATE_DIR/providers.log`: time, actor, operation, name, host, fixed
outcome code and the key's last four characters, never key material.

## Secrets flow
A key never enters a VM. A VM only sees a **placeholder**, and the sbx proxy swaps it for the real key on
requests to the endpoint's exact host.
1. **Validate** the key: printable ASCII, no space/CR/LF, 8-512 characters.
2. **Gates:** the host is `allowed` or `approved`, the wire is allowed, no collision (below).
3. **Test** it (next section) with the key on stdin. A definite failure stops the request and the stored
   key, if any, stays.
4. **Store** with `sbx secret set-custom --host HOST --placeholder PH --value-stdin`, an exact host and
   never a wildcard. `set-custom` creates or updates, so **rotation replaces only the value**: running jobs
   keep their placeholder and send the new key on their next request (no restart) *(observed)*.
5. **Allow the network** for the host (`sbx policy allow network HOST`); the rule id is recorded. Endpoints
   on one host share one rule; a rule agent-pool did not create is never removed.
6. **Discover models** while the key is in memory, then write the registry and the audit line.

**An endpoint on `api.anthropic.com` (Claude API key) differs in steps 4 and 5.** The Claude login of all other
jobs goes to the same host, and with a custom secret for it sbx's `claude` kit drops *every* login on that host,
in all sandboxes: subscription jobs end with "Not logged in" *(observed, sbx 0.57,
[docker/sbx-releases#601](https://github.com/docker/sbx-releases/issues/601))*. So its key is kept in
`$STATE_DIR/provider-keys/NAME` (0600, like `claude.env`), and at the start of each run the job's own sandbox gets
it with `sbx secret set anthropic --sandbox SB`; it is taken back when the run ends or is stopped (after a crash: by the
tick), before a script step, and on `rm-key`; sbx also deletes it with the sandbox. Other sandboxes keep their login *(observed)*, and the VM still sees only the placeholder. A new key
counts from a job's next run. No network rule is added (the kit allows the host). A *global* `anthropic` service
secret is still a collision. Never store such a key with `sbx secret set-custom` by hand.

Placeholders: `agentpool-provider-NAME` for endpoints migrated from the config, otherwise
`agentpool-provider-NAME-` plus 16 random hex characters, generated once. A placeholder never changes
except on a host change.

Invariants (each has a test, see the secret-hygiene tests in `tests/test.sh`):
- The key only travels through stdin or pipes: never argv, `jq --arg`, `set -x`, `curl -v`, a URL or a query.
- No read-back: nothing shows more than the last four characters.
- The key is **bound to its host.** Editing the URL to another host drops the key, retires the placeholder
  and removes the network rule; a new key must be entered. A retired placeholder's secret is deleted by the
  tick only when no starting or running job uses it, so a placeholder in use never stops resolving.
- Only fixed outcome codes are shown (`ok auth_failed unreachable untested bad_url bad_key host_not_allowed
  host_pending host_collision wire_not_allowed private_address stale disabled too_many ...`), never a
  provider's response body, which could echo part of a key.
- Collisions are refused (`host_collision`): a host of a built-in sbx service secret (e.g. a stored
  `openrouter` service secret would give the key to every sandbox and shadow the placeholder), or an OpenAI
  login host while `CODEX_ENABLED=on`. Two custom endpoints on one host are fine (placeholders do not
  corrupt each other, even when one is a prefix of another) *(observed)*. Placeholders are substituted in
  headers only, not in URLs.
- Caveat: sbx's own secret store under `~agentpool/.config/com.docker.sandboxes` is plaintext on disk, and
  swap is unencrypted. Do not claim "never on disk".

## Key checks and outbound calls
agentctl's own HTTP calls (key test, catalog fetch) follow fixed rules: `https://` only, no userinfo, port
443, no IP literals, the host `allowed` or `approved`; the host is resolved and refused if any address is
private, loopback, link-local, CGNAT or multicast (then the checked address is pinned with
`curl --resolve`); `--proto =https --max-redirs 0 --connect-timeout 5 --max-time 15 --max-filesize 4M`; the
auth header goes to curl's stdin (`-H @-`). Tests replace curl and the resolver with `PROVIDER_HTTP_CMD` and
`PROVIDER_RESOLVE_CMD`.

The test never makes a paid completion, and sends exactly the header the harness will send
(`Authorization: Bearer`):

| Check | Call | Result |
|---|---|---|
| Presets with a *definite* key check (OpenRouter `GET /api/v1/key`, DeepSeek `/user/balance`, Moonshot, Z.ai, MiniMax and Qwen model lists) | the preset's URL | 401/403 -> `auth_failed` (stop). Other non-2xx answers (404, 429, 5xx) -> `untested`, stored. |
| Custom endpoints | `GET {base}/v1/models?limit=1` with `anthropic-version` | 2xx -> `ok`. 401/403 -> `untested` (a *probe-only* path: some vendors guard `/models` differently from `/messages`); stored only with `--force-untested` (dashboard: "Store anyway"). |
| Timeout or DNS failure | | `unreachable`: the key is stored and the card flagged |

A 2xx answer whose JSON body says `code`/`error.code`/`status` 401 or 403 counts as 401: some vendors
(Z.ai) answer HTTP 200 with an error body. A host that resolves to a private address is refused outright
(`private_address`).

## Model catalogs and prices
Cache: `$STATE_DIR/provider-NAME-models.json` = `{fetched_at, source_url, shape, filter,
models:[{name, ctx, prices:{in,out,cw,cr}?, tiered?, free?}]}`, prices in USD per 1M tokens. A catalog is
refreshed by `agentctl provider refresh NAME`, on `set-key`/`test`, and by the tick when older than
`PROVIDER_REFRESH_H` (default 24 h), never by read paths or the policy unit. Hitting the 600-model cap is
recorded as `discovery.error = "truncated"` and shown, never silent.

| Discovery mode | When fetched |
|---|---|
| `public` (OpenRouter) | at key set, by the tick, by hand; no key is sent |
| `key` | only while the key is in memory (`set-key`, `test`); refreshing means entering the key again |
| `none` | no live list: the catalog is the configured models, default, small and policy names |

Each preset pins the response **shape** its parser expects; a custom endpoint stores the shape its first
successful probe used (`--models-url`, `--models-shape`, `--discovery` override):

| Shape | Request | Paging | Parse |
|---|---|---|---|
| `openrouter` | the endpoint's `discovery.url`, **never** with `anthropic-version` | none | `.data[]`: id, `context_length`, `pricing`, `endpoints`, `supported_parameters` |
| `anthropic` | `{base}/v1/models?limit=1000` with `anthropic-version: 2023-06-01` and the harness's auth header | follow `has_more` with `after_id=<last_id>`, up to the cap | `.data[].id` |
| `openai` | `{base}/models` (Bearer) | none | `.data[].id` |

OpenRouter returns the OpenRouter shape (with `pricing`) without extra headers, but the Anthropic shape
(20 per page, no pricing) when `anthropic-version` is sent *(observed)*. Probe order for a custom endpoint
without a shape: its `discovery.url` (shape `openrouter` if the body has `.data[0].pricing`, else
`openai`), then `anthropic`, then `openai`. OpenRouter filter: keep models whose `endpoints` (if present)
contain `/api/v1/messages` and whose `supported_parameters` contain `tools`; drop ids ending in `:batch`;
keep `:free` ids, labelled; keep names matching the model-name pattern (so `~...-latest` aliases stay out).

**Prices.** `PROVIDER_x_PRICES=auto` takes `pricing.{prompt, completion, input_cache_write,
input_cache_read}` (per-token strings) times 1e6; negative sentinel prices (`"-1"`) count as no price.
Entries with tiers or per-request items are `tiered`. Cost is priced **per model** from Claude Code's
`modelUsage` breakdown, since turns on the small model (background work, subagents) have another rate; the
top-level `usage` counts the main model only, so tokens are summed from `modelUsage` as well. Keys of
`modelUsage` are the model names as requested, a `[1m]` suffix included. Priority per model: explicit
`PROVIDER_x_PRICES` entry, then the registry `prices`, then the cached catalog. A model without a price
makes the cost unknown, never 0. `cost_basis` is `exact`, `estimate` (tiered, or no `modelUsage`, shown as
`≈`) or `partial` (`$X+ (incomplete)`).

If the root config sets `PROVIDER_x_MODELS`, it stays the upper bound: live names outside it are shown
locked and cannot be enabled.

## Codex harness facts
Admin runbook and the agent-facing rules are in [AGENTS.md](AGENTS.md#codex-harness-chatgpt-subscription).
- **Auth.** `sbx secret set openai --oauth` stores the ChatGPT login on the host (browser callback on
  localhost, tunnel it with `ssh -L` on a headless server). The VM only holds sentinels; the proxy replaces
  the Authorization header on `chatgpt.com` and `api.openai.com`, and only in sandboxes of the `codex`
  agent: claude and shell worker VMs get no OpenAI credential *(observed)*. One `openai` secret slot holds
  either OAuth or an API key, and an API key wins, so **never store an OpenAI API key**: codex jobs would
  bill the API account. `agentctl codex status` reads the type (`oauth`, `apikey`, `none`) and warns.
- **Health check.** `codex login status` says "API key configured" and exits 0 even with a dead token
  (sbx configures codex as an API-key provider), so it proves nothing. `agentctl codex status --smoke`
  runs one real `codex exec` in a scratch VM. An expired login surfaces as `401 token_expired` on every
  request.
- **Command line:** `codex exec --json --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check
  -C REPO -c check_for_update_on_startup=false [-m MODEL] [-c model_reasoning_effort=E] -o FILE [resume ID] -`
  with the prompt on stdin. `-C` must come **before** `resume`; every other flag works on either side.
  The VM is the isolation boundary, so codex's own sandbox is off (it would block network and push).
  Codex accepts any string as `model_reasoning_effort`, so agentctl's `CODEX_EFFORTS` and the model's own
  effort list are the only check.
- **Events** (JSONL): `thread.started{thread_id}`, `turn.started`, `item.*{item}`,
  `turn.completed{usage:{input_tokens, cached_input_tokens, cache_write_input_tokens, output_tokens,
  reasoning_output_tokens}}`, `turn.failed{error.message}`, `error{message}`. Transient retries arrive as
  top-level `error` events ("Reconnecting... n/5") before the final `error` + `turn.failed`, so only
  `turn.failed` (or an `error` that does not start with `Reconnecting...`) fails the run. Warnings arrive as
  `item.completed` with `item.type == "error"`. No event names the model: it comes from the rollout file
  (`~/.codex/sessions/YYYY/MM/DD/rollout-*-<thread_id>.jsonl`, `turn_context.payload.model`).
- **Usage.** `turn.completed.usage` is the *thread's running total*, so agentctl subtracts the thread's
  previous total; `cached_input_tokens` is treated as a subset of `input_tokens`. Replayable captures:
  `tests/fixtures/codex/`.
- **Models.** `codex debug models` prints `{"models":[...]}` with `slug`, `display_name`,
  `visibility` (`list`/`hide`), `priority`, `default_reasoning_level` and
  `supported_reasoning_levels[].effort`. agentctl drops hidden models, orders by priority and caches the
  list for `CODEX_MODELS_CACHE_HOURS` in `$STATE_DIR/codex-models.json`. A failed remote refresh is silent:
  the command still exits 0 with the bundled catalog.
- **Errors and holds.** `codex_login_required` (401/403), `codex_rate_limited` (429, "usage limit") and
  `codex_failed`. After the first two the scheduler holds new codex starts (30 minutes, or until the reset
  time codex names, capped by `CODEX_HOLD_MAX_SECS`) so queued work does not provision VMs that fail in
  seconds; `agentctl codex hold clear` or a passing `--smoke` lifts the hold.
- Codex checks for updates at start-up; `-c check_for_update_on_startup=false` turns that off. The image's
  version only changes when sbx ships a new one.

## Vibe harness facts
Runbook and error codes: [AGENTS.md](AGENTS.md#mistral-vibe-harness-vibe-api-key). Verified against Vibe 3.x
(`tests/fixtures/vibe/` holds captures of real runs against a local fake server; see its README).
- **Auth.** The Vibe API key from <https://chat.mistral.ai/code/extensions> (Advanced) is stored in the sbx
  proxy as the global service secret `mistral`; the VM sees `MISTRAL_API_KEY=proxy-managed`. With that
  variable set, programmatic mode uses API-key mode and ignores any OIDC sign-in.
- **Provisioning.** The VM comes from Docker's (discontinued) `vibe-image` template plus the Vibe kit, which
  supplies the credential wiring and the network rule for `api.mistral.ai` (without it that host is 403).
  `VIBE_VERSION` is installed over the image's Vibe with `uv tool install` at provision and at the start of
  every run, so the version is under the admin's control.
- **Stream and session.** `vibe -p --output streaming` prints one JSON line per completed entry, with
  `sessionId` and no usage. `--resume SESSION_ID` needs an explicit id and prints only that turn's entries.
  `--model` and `--thinking` are refused on a resume (exit 1); a resumed session keeps its model, and
  `followup --fresh` starts a new one.
- **Usage.** `--output-dir DIR` makes Vibe write `export.json` on every exit it handles (errors, limits,
  deadline, SIGTERM; not SIGKILL): `outcome`, `stop_reason`, `error{message,code}`, `session_id`, `usage`
  (this run only; `input_tokens` includes the cached ones), `steps`, `vibe_version`. After a SIGKILL the
  session's running totals in `$VIBE_HOME/logs/session/unified/<id>/meta.json` are the fallback. Cost is
  always computed on the host from `VIBE_PRICES`; Vibe's own figure is information only (a repository's
  `.vibe/config.toml` could change it).
- **Exit codes.** 0 finished; 1 usage/config error (unknown session, `--model` on resume, missing or invalid
  key: code `invalid_api_key`); 2 the model API failed after retries (429 `rate_limit`, 500
  `backend_error`; Vibe retries a 429 for up to 5 minutes, `VIBE_API_RETRY_MAX_ELAPSED_TIME` shortens
  that); 3 stopped without finishing (turn/token/price limit, `--time-limit` deadline, refusal); 4 aborted.
- **Instructions.** Vibe has no system-prompt flag: the job instructions are written to
  `$VIBE_HOME/AGENTS.md` before every run. Nothing is written into the repository.
- **Not verifiable without a real key:** that the key works against `api.mistral.ai` through the proxy's
  injection, the real 429 body, and the accepted model names and `--thinking` words. `agentctl vibe status
  --smoke` is the first place any of these shows.

## See also
[AGENTS.md](AGENTS.md) (choosing harnesses, runbooks) · [DASHBOARD.md](DASHBOARD.md) (endpoint requests from the
dashboard, write-path security) · `config/config.example` (all `PROVIDER_*`, `CODEX_*`, `VIBE_*`, `AGY_*`
settings) · [CONTRIBUTING.md](../CONTRIBUTING.md) (tests, fixtures).
