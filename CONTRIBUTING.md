# Contributing to agent-pool

Thanks for helping. agent-pool is a set of bash and jq scripts (`bin/agentctl` is the big one), a jq
scheduler (`lib/sched.jq`), a few systemd units, a static dashboard (`deploy/dashboard`) and the docs
that agents read (`docs/AGENTS.md`, `docs/FLOWS.md`, `client/claude/agents/remote-worker.md`). Start with the
[README](README.md) and [docs/AGENTS.md](docs/AGENTS.md).

By contributing you agree that your contribution is licensed under the [Apache License 2.0](LICENSE).
Report security problems privately, see [SECURITY.md](SECURITY.md).

## Ground rules
- **Tests with every change.** New behaviour or a fixed bug gets a check in `tests/test.sh` (the next
  free section number, or the section it belongs to). Keep the existing checks green.
- **Docs in sync.** If agents or admins would act differently, update `docs/AGENTS.md`, `docs/FLOWS.md`,
  `client/claude/agents/remote-worker.md`, `config/config.example` and the `agentctl` help text together.
- **No private details, no secrets.** Fixtures and examples use placeholders (`example-org/webapp`,
  `OWNER/REPO`, `<server>`) and fake keys. Never commit real tokens, hostnames, e-mail addresses or
  captures that contain them. `gitleaks dir . --config .gitleaks.toml` should stay clean.
- **No generated output.** No build artifacts, data sets or large binaries (the repository refuses big files
  on purpose). The agy binary is never committed: see `kits/antigravity-mixin/README.md`.
- **Line endings: LF.** `.gitattributes` enforces it. Some Windows editors write CRLF; fix a file with
  `sed -i 's/\r$//' FILE` before committing. Prefer small, readable edits over scripted multi-line rewrites.
- **Agent policy stays neutral.** Docs and examples say "follow `ap models`" and show concrete model names only
  as a clearly labelled example; the server's policy is the rule, not the docs.

## Running the tests
`tests/test.sh` drives `agentctl`, `agentctl-ssh` and `ap` end to end against fake `sbx`, `claude`, `codex`,
`vibe`, `agy`, `ssh` and `systemctl` (`tests/fake-bin`, `tests/fake-systemd`), with captured real output as fixtures
(`tests/fixtures`). It needs only bash, git, jq, python3, curl, procps and util-linux's `script`: **no Docker, no
network and no real sbx.** It also starts background processes and takes several minutes, so run it in a
container or VM rather than on a workstation you care about.

The reference environment is the Docker image in `tests/Dockerfile` (Ubuntu 24.04 with exactly those tools and an
unprivileged user):
```bash
docker build -t ap-test -f tests/Dockerfile tests
docker run --rm -v "$PWD:/src:ro" ap-test bash -c 'cp -r /src /tmp/repo && cd /tmp/repo && bash tests/test.sh'
```
(Mount the checkout read-only and copy it: the suite writes into its own copy of the tree. On Windows with Git Bash
prefix the `docker run` with `MSYS_NO_PATHCONV=1` and use `$(pwd -W)` for the mount.) Without Docker, run
`bash tests/test.sh` on any Linux machine that has the tools above. The last lines are `passed N, failed M`; a green run
has `failed 0`.

### Running some sections only
The suite is split into numbered sections (`echo "N. title"` lines). While you work, run only yours:
```bash
TEST_ONLY=61 bash tests/test.sh            # one section
TEST_ONLY="54,55" bash tests/test.sh       # several (commas and/or spaces)
```
The common setup still runs; unselected sections are skipped and the end prints how many were. The selector is
validated first: a number that is no section, a non-numeric value or no number at all exits 2 (never a green
"passed 0, failed 0"). A section may rely on state an earlier one created (jobs, config snapshots, shell variables),
so list those together. **Sections that run alone:** 5, 12, 23, 29, 40, 54, 61 (Vibe), 63, 64 (local
sandboxes) and 65 (cloud sandboxes, with a cloud mode in the fake `sbx`). Section 55 needs 54 (it reads `$DC`
set there), so run `TEST_ONLY="54,55"`; section 56 needs earlier state and aborts alone. A section that dies under
`TEST_ONLY` prints which one and the likely cause. Before sending a change, run the **whole** suite once: without `TEST_ONLY`
nothing is skipped.

### Fixtures
- `tests/fixtures/codex`, `vibe`: captures of the real CLIs' output (see each README for how to re-capture:
  `tests/fixtures/vibe/capture.sh`). They are scrubbed: synthetic ids, no real hostnames or request ids. Keep new
  captures scrubbed the same way, and change a test and its fixture together when the test depends on a value.
- `tests/fixtures/providers`: hand-written catalog and key-check responses served by `tests/fake-bin/fake-curl`.
- `tests/fixtures/model-policy.test.json`: the policy the model-policy tests enforce (not a recommendation).
  `config/model-policy.example.json` is the neutral starter that `agentctl models init` installs.

## Updating the pinned Antigravity release
`kits/antigravity-mixin/agy.pin` names the exact `agy` release the kit installs. `kits/antigravity-mixin/update-pin.sh`
refreshes it from Google's updater manifest after validating it (`--check` validates the committed pin offline). Never
edit the checksum by hand to make a build pass.

## Deploying an update to a running server
Generic procedure; the paths are the installer's defaults (`/opt/agent-pool`, pool user `agentpool`,
config `/etc/agent-pool/config`, which `install.sh` never overwrites).
1. **Check that no job is active:** `sudo -iu agentpool agentctl list | grep -E "running|queued|waiting"`. Pulling
   while jobs run is safe for running runners, but wait for scheduler changes.
2. **Update the checkout:** `cd /opt/agent-pool && sudo git pull --ff-only`. Compare `config/config.example` with
   your config when the defaults changed.
3. **Restart the dashboard collector** so it picks up new code (it can keep stale values otherwise):
   `sudo systemctl --user -M agentpool@ restart agent-pool-dash`. Run `sudo ./install.sh` (safe to rerun) only if
   systemd units, the compile cache or `SANDBOX_ALLOW_HOSTS` changed. Changes to `deploy/dashboard/conf/` or
   `templates/` need a restart of the dashboard stack, changes to its `compose.yml` a redeploy
   ([docs/DASHBOARD.md](docs/DASHBOARD.md)).
4. **Verify:** `sudo -iu agentpool agentctl capacity`, and the dashboard snapshot is fresh:
   `sudo -u agentpool jq "now - .generated_at" /var/lib/agent-pool-dash/snapshot.json` (a few seconds).
   For a change to the real integration with `sbx` or a harness CLI, run `tests/smoke.sh OWNER/<scratch-repo>` too.
Test, then deploy; don't deploy while jobs run if the change touches the scheduler, and keep the admin docs
(`docs/AGENTS.md`, `docs/FLOWS.md`) in sync with what you deploy.

## Pull requests
Keep changes focused, say what you ran (the suite line, `TEST_ONLY` sections, a smoke test), and call out
anything you could not verify without a real server or a real login. The fake CLIs replay captured behaviour:
when a vendor CLI changes, re-capture the fixtures and say so.
