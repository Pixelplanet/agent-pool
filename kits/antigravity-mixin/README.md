# Antigravity (`agy`) mixin for agent-pool

This v3 Docker Sandboxes mixin (adapted from [shelajev/agy-sbx-kit](https://github.com/shelajev/agy-sbx-kit),
Apache-2.0, modified for agent-pool; see [LICENSE](LICENSE) and [NOTICE](NOTICE)) layers the Google
Antigravity CLI (`agy`) onto a base `sbx` workload (such as `shell` or `claude`) without replacing its
entrypoint, so `agentctl` can run `bootstrap.sh`, git, builds, and `agy -p` inside the microVM.

**You build it yourself.** The kit directory contains a *recipe* that downloads Google's own release
of `agy` while the kit is built on your machine. This project publishes no image, no kit artifact
and no copy of `agy`. [Why](#why-there-is-no-prebuilt-image) and [how](#building-the-kit-two-routes) are below.

## What this gives you
It supports two authentication modes:
1. **Subscription OAuth (`AGY_AUTH=login`, default):** declares a `com.docker.sandbox/credential@1`
   OAuth capability for `service: antigravity`. The host `sbx` proxy intercepts the
   `oauth2.googleapis.com/token` exchange, keeps the real access and refresh tokens on the host,
   and writes proxy sentinels into `~/.gemini/antigravity-cli/antigravity-oauth-token`. New job
   VMs reuse the stored session.
2. **Gemini API key (`AGY_AUTH=apikey`):** binds `service: google` (`GEMINI_API_KEY` injected into
   `x-goog-api-key` for `generativelanguage.googleapis.com`) and `agentctl` passes
   `--settings '{"modelProvider":"gemini"}'`.

| File | What it is |
|---|---|
| `agy-mixin.yaml` | the v3 kit descriptor (network allow-list, credential bindings, lifecycle hooks) |
| `agy-mixin.dockerfile` | its content recipe: installs the pinned `agy` release |
| `agy.pin` | the pinned release: `AGY_VERSION`, `AGY_URL`, `AGY_SHA512` |
| `update-pin.sh` | refreshes `agy.pin` from Google's updater manifest, after validating it |
| `ci/` | scripts of the optional GitHub Actions build (route 2b) and their offline tests (`bash ci/test-ci.sh`) |
| `LICENSE`, `NOTICE` | Apache-2.0 text and credit for the upstream kit this is adapted from |

## Why there is no prebuilt image
Google's terms for the Antigravity CLI give each user a personal, non-transferable licence: you may not
copy, modify or distribute the CLI. A public image or a kit artifact that contains the `agy` binary would
be exactly that, so agent-pool does not publish one and you should not either. Each user (or
organisation) builds their own kit from Google's own distribution, on their own machine (or in their own
GitHub Actions run, route 2b), and keeps the result private. (This is a reading of the terms, not legal advice: read
<https://antigravity.google/terms> yourself, and use a Google account you are entitled to use this way.)

Two things follow from the same terms, and shape how agent-pool uses `agy`:
- **Allowed:** running the official, unmodified `agy` in headless mode (`agy -p ...`) with your own login.
  That is all agent-pool does: the worker is the real `agy` binary, one owner, a few parallel jobs.
- **Not allowed, and not done here:** extracting the subscription's OAuth token and using it in another
  client or tool, using `agy` as a raw model proxy for another agent loop, or sharing/pooling one
  subscription across several people. The host-side proxy that keeps the real tokens out of the VM is
  there so the *unmodified* `agy` makes its own requests with sentinel values; do not read the tokens out
  of it for anything else. Unusual traffic can trigger automated flags, so start with one or two
  parallel Antigravity jobs (`AGY_MAX_JOBS`) and watch `agy usage`.

## How `agy` gets into the VM
`agy-mixin.yaml` is the v3 descriptor; `agy-mixin.dockerfile` is its content recipe (the descriptor
names it with `dockerfile: agy-mixin.dockerfile`, the SPEC-v3 "companion pair" naming convention).
The sandbox-kit build frontend (`# syntax=docker/sandbox-kit:3`) builds that recipe into the mixin's
overlay layer whenever the kit is built. Nothing downloads executables at sandbox creation.

The recipe is **pinned**. Google's `install.sh` always installs the newest release and, being a
`curl | bash`, gives BuildKit a constant cache key, so a kit built from it would never update. Instead:
1. `COPY agy.pin` (a layer of its own: a new pin invalidates the build cache from here on);
2. read `AGY_VERSION`, `AGY_URL`, `AGY_SHA512` and refuse the build if any is unset or malformed
   (an `x.y.z` version, an `https://storage.googleapis.com/...` URL, 128 hex characters);
3. download `AGY_URL`, `sha512sum -c` it, extract `antigravity` to `~/.local/bin/agy`, run `agy install`
   (the same steps `install.sh` performs after its download);
4. assert that `agy --version` contains `AGY_VERSION`.

The overlay sets `AGY_CLI_DISABLE_AUTO_UPDATE=true`, so a running VM never updates itself: the version
is whatever the pin says.

**Update to the newest release** (needs `jq` and `curl`; it fetches Google's updater manifest
`.../manifests/linux_amd64.json`, validates it and rewrites `agy.pin`; `--check` validates the committed pin offline):
```bash
kits/antigravity-mixin/update-pin.sh            # prints "agy.pin: 1.6.1 -> 1.7.0"
git diff kits/antigravity-mixin/agy.pin         # review it; commit it if you track your own fork
```
Then rebuild the kit (route 1: the next `sbx create` does it; route 2: build and push again, see below).
Already running or kept job VMs keep the `agy` they were made with.

The kit is **linux/amd64** only (the pin follows the `linux_amd64` manifest).

## Building the kit: two routes
The kit must always be consumed in a form that gets *built*. Do not pass the bare file
`agy-mixin.yaml` to `--kit`: only directories, ZIPs, OCI references and Git URLs are documented, and a
bare descriptor skips the recipe (the mixin's first install hook then fails sandbox creation with a
pointer to this README rather than starting a VM without `agy`).

### Route 1 (simplest): let sbx build the kit directory on the server
Point agent-pool at the directory in the checkout:
```bash
# /etc/agent-pool/config
AGY_SBX_KIT=/opt/agent-pool/kits/antigravity-mixin   # the directory, not agy-mixin.yaml
SBX_KIT_BUILDER=sandbox                              # when the pool user has no Docker access
```
- `sbx` builds a local kit directory when it creates the sandbox. With `SBX_KIT_BUILDER=host` (or when the
  pool user can run Docker) it uses host Docker Buildx; with `sandbox` it uses a dedicated builder
  sandbox, **`sbx-kit-builder`**, created on first use. Empty lets sbx decide. The builder's Docker store is
  also the build cache (inspect it with `sbx kit builder status` / `history`).
- The first build downloads the base image and `agy` (about 130 MB); later builds with an unchanged pin hit
  the cache. The builder sandbox's network policy must allow the download hosts. The recipe needs only
  `storage.googleapis.com` for `agy` (plus the usual Docker Hub hosts for the base image): if the build
  stops with a blocked-host message, allow that host (`sudo -iu agentpool sbx policy allow network
  storage.googleapis.com`) and retry. In a TLS-inspecting network, pass the CA bundle as
  `--secret id=proxy_ca,src=/path/to/ca.crt` (the recipe mounts it for the download step only).
- **Rebuilding for a new `agy` version:** update the pin (`update-pin.sh`, or `git pull` when you track a
  fork that updates it), then create a new sandbox: the changed `COPY agy.pin` layer rebuilds from there.
  To throw the whole cache away (e.g. a corrupted layer), run `sudo -iu agentpool sbx kit builder rm`; the
  next build recreates the builder. Old job VMs keep their old `agy`; `agentctl delete` them or let
  them expire.

### Route 2: build with Docker Buildx and push to your own private Docker Hub repository
Use this when the server cannot (or should not) build, or you want one build for several servers.
**Keep the repository private**: the image contains `agy` (see above).
1. On a machine with Docker Buildx, signed in to Docker Hub (`docker login`), build the *kit* and push it
   to **your** private repository (create it first; a free account has one private repository):
   ```bash
   docker buildx build kits/antigravity-mixin -f kits/antigravity-mixin/agy-mixin.yaml \
     --platform linux/amd64 --provenance=false --sbom=false \
     -t docker.io/<you>/agent-pool-agy-mixin:<tag> --push
   docker buildx imagetools inspect docker.io/<you>/agent-pool-agy-mixin:<tag>   # note the Digest: sha256:...
   ```
   The `-f agy-mixin.yaml` makes BuildKit use the sandbox-kit frontend (`# syntax=docker/sandbox-kit:3`),
   which runs the recipe and writes a kit artifact instead of an ordinary image. Without attestations the
   digest names the kit manifest itself, not an index around it. Do create the repository first: a push to a
   missing one creates it with your namespace's *default privacy* (Docker Hub, Settings), which may be public.
2. **Why Docker Hub:** sbx only pulls kits from allowed sources, `docker.io/` and `dhi.io/` by default
   (setting `kit.allowedSources`, see `sbx settings ls`), so GHCR or a self-hosted registry needs that
   setting changed first. Docker Hub works out of the box.
3. **Let the server pull it.** Create a read-only Docker Hub access token (Account settings, Personal access
   tokens, access permissions *Read-only*: that includes your private repositories). As the pool user store
   it as a registry credential:
   ```bash
   sudo -iu agentpool bash -c 'read -rsp "Docker Hub token: " T; echo; printf %s "$T" |
     sbx secret set --registry docker.io --username <you> --password-stdin; unset T'
   ```
   From `sbx secret set --help` (check it on your sbx version): `--registry` stores *pull credentials* for a
   registry, `--username` is the Hub user, `--password-stdin` reads the token from stdin (`--token` and
   `--oauth` are not supported with `--registry`; `-f` overwrites an existing credential). Registry
   credentials are **host-only by default**: used for template and kit pulls on the host and never injected into
   a sandbox (do not add `--all-sandboxes` or `--sandbox`; the VMs do not need them).
4. Pin the exact build you tested, by digest, in `/etc/agent-pool/config`:
   ```bash
   AGY_SBX_KIT=docker.io/<you>/agent-pool-agy-mixin@sha256:<digest>
   ```
   (A tag works too, but a digest cannot change under you.) With this route `SBX_KIT_BUILDER` does not matter
   for agy and the `sbx-kit-builder` VM is not needed.
5. **New `agy` version:** `update-pin.sh`, build and push again with a new `<tag>`, put the new digest in
   `AGY_SBX_KIT`.

### Route 2b: let GitHub Actions build it
`.github/workflows/agy-kit.yml` does route 2 for you: once a day it looks for a new `agy` release, builds
the kit and pushes it to **your own private** Docker Hub repository. Use it in your fork, or in your own
repository with a copy of this project. It does nothing (a green run with a note) until you configure it.
1. **Create the repository on Docker Hub first, and make it private**, e.g. `<you>/agent-pool-agy-mixin`. The
   workflow never creates it: before it signs in to push, it asks the Docker Hub API and stops unless the
   repository exists and is private. Do not make it public later, it contains `agy`.
2. **Create a personal access token** (Account settings, Personal access tokens) with *Read & Write*
   permission. Docker Hub cannot limit such a token to one repository: it can push to every repository
   your account manages, so set an expiry date and use it for nothing else. This is **not** the server's token:
   the server keeps its own *Read-only* one (route 2, step 3).
3. In your GitHub repository, under Settings, Secrets and variables, Actions:

   | Kind | Name | Value |
   |---|---|---|
   | Secret | `DOCKERHUB_TOKEN` | the Read & Write token |
   | Variable | `DOCKERHUB_USERNAME` | your Docker Hub user name, in lower case |
   | Variable, optional | `AGY_KIT_REPO` | `<namespace>/<name>`, if not `<you>/agent-pool-agy-mixin` |
4. **Run it:** Actions, *agy kit (private)*, *Run workflow*. In a fork, enable workflows on the Actions tab
   first; scheduled ones may need enabling separately. GitHub also pauses schedules in public repositories
   after 60 days without activity.
5. **Copy the line `AGY_SBX_KIT=docker.io/...@sha256:...`** from the run's summary to `/etc/agent-pool/config`. Servers
   stay on the digest you set until you change it; a new build does not touch them. The server needs its
   read-only credential as in route 2, step 3.

Good to know:
- The tag is `<agy version>-kit<kit version>`, and an existing tag is skipped. After changing the recipe,
  raise `version:` in `agy-mixin.yaml`, or run the workflow with *force* (it moves the tag to a new digest).
- The newest pin is used for that build only. The workflow commits nothing, so `agy.pin` in the repository can be
  older than your kit.
- **Logs and summaries of a public repository are public.** They show the Docker Hub repository name, the tag and
  the digest. None of them gives access to a private repository; if you do not want the name shown, set
  `AGY_KIT_REPO` to a neutral one or run the workflow in a private repository.
- The binary goes to your private repository only: the workflow uploads no artifact and uses no Actions cache.
  Keep it that way if you change it.

## Server setup (once)
Requires an `sbx` version that supports v3 kits (`schemaVersion: "3"`) and, for route 1, local kit builds
(host Docker Buildx or the builder sandbox).

### Option A: Subscription login (`AGY_AUTH=login`)
1. Allow the Google/Antigravity hosts in the `agentpool` sandbox policy:
   ```bash
   sudo -iu agentpool agentctl agy allow-hosts
   ```
2. **Sign in** once, interactively, in a scratch sandbox (use a **dedicated** Google account with an
   AI Pro/Ultra subscription; Workspace accounts get no Antigravity plan). It must run in a terminal
   (`ssh -t`). sbx first asks to authorize the kit's `antigravity` credential binding (saved in the pool
   user's global `~/.config/sbx/credentials.yaml`, which job sandboxes then use without asking), then `agy`
   prints the login URL. Route 1 shown; for route 2 use the `docker.io/...@sha256:...` reference as `--kit`:
   ```bash
   sudo -iu agentpool env SBX_KIT_BUILDER=sandbox sbx run --name agy-auth-init \
     -e AGY_CLI_DISABLE_AUTO_UPDATE=true -e "SSH_CONNECTION=sandbox 0 sandbox 0" \
     --kit /opt/agent-pool/kits/antigravity-mixin shell -- agy
   ```
   Open the `accounts.google.com` URL in a browser, approve, paste the `localhost:36742` callback
   URL/code back into the terminal, verify `sbx secret ls` shows `antigravity`, then remove the scratch
   sandbox: `sudo -iu agentpool sbx rm agy-auth-init`. The session lives in the host sbx proxy; VMs only
   hold sentinels. Sign in again if agy jobs start failing with auth errors.
3. Enable in `/etc/agent-pool/config`:
   ```bash
   SBX_KIT_BUILDER=sandbox                              # route 1 without Docker access for the pool user
   AGY_ENABLED=on
   AGY_AUTH=login
   AGY_SBX_AGENT=shell
   AGY_SBX_KIT=/opt/agent-pool/kits/antigravity-mixin   # or the docker.io/<you>/...@sha256:... of route 2
   AGY_MAX_JOBS=2
   ```

### Option B: Gemini API key (`AGY_AUTH=apikey`)
1. Store the key and allow `generativelanguage.googleapis.com`:
   ```bash
   sudo -iu agentpool agentctl agy set-key
   ```
2. Enable in `/etc/agent-pool/config`:
   ```bash
   AGY_ENABLED=on
   AGY_AUTH=apikey
   AGY_API_KEY_MODE=service
   AGY_SBX_AGENT=sbx/antigravity:latest   # Docker's own agent image, no kit of yours needed;
                                          # or shell + AGY_SBX_KIT=<your build of this kit>
   ```
   The Gemini API is pay per token and is not the subscription. The key stays in the sbx proxy.

### Verify end to end
```bash
sudo -iu agentpool sbx exec NAME -- sh -lc 'agy --version < /dev/null'   # on any sandbox made from the kit: the pinned version
sudo -iu agentpool /opt/agent-pool/tests/smoke.sh --harness agy OWNER/SCRATCH-REPO
```
Check status at any time with `ap agy` (or `agentctl agy status`).

## Troubleshooting
| Symptom | Cause and fix |
|---|---|
| `agy-mixin: agy binary missing; the kit was used without its content recipe` when a sandbox starts | The kit was passed as the bare `agy-mixin.yaml`, or as an artifact built without the recipe. Use the directory (route 1) or an image built with `-f agy-mixin.yaml` (route 2). |
| Build fails with `agy.pin: AGY_VERSION is unset or not x.y.z` (or `AGY_URL`/`AGY_SHA512`) | The pin is a placeholder or was edited wrongly. Run `kits/antigravity-mixin/update-pin.sh`. |
| `sha512sum: ... FAILED` | The download is not the release the pin names (a proxy rewrote it, or the pin is stale/wrong). Retry; if it persists, run `update-pin.sh` again and compare with the manifest. Never edit the hash to make it pass. |
| `agy --version says '...', agy.pin says ...` | The tarball unpacked to a different version than the pin claims: re-run `update-pin.sh`. |
| The build stops on a blocked host (`storage.googleapis.com`, Docker Hub, `deb.debian.org`) | Allow it: `sudo -iu agentpool sbx policy allow network <host>`; the builder sandbox follows the global policy. |
| `permission denied` on the Docker socket, or "builder" errors when using a kit directory | The pool user has no Docker access: set `SBX_KIT_BUILDER=sandbox` (route 1) or use route 2. |
| `sbx` refuses the kit source (`allowedSources`) | The reference is not on `docker.io/` or `dhi.io/` (or not given as a digest/tag of one). Use Docker Hub, or change `kit.allowedSources`. |
| `unauthorized` / `denied` / not found when pulling your private image (route 2) | The pool user has no registry credential, the token is read-only for another account, or the repository name is wrong. Redo `sbx secret set --registry docker.io --username <you> --password-stdin -f` as the pool user. If it persists on Docker Hub, try storing the credential with `--registry-auth-endpoint https://auth.docker.io/token` (documented by sbx for registries whose token host differs; untested here). |
| agy jobs fail with auth errors | The session expired or was revoked: repeat the sign-in (Option A step 2). `agentctl agy status` shows the auth type. |
| Jobs use an old `agy` after you updated the pin | Kept job VMs keep their `agy`; new jobs get the new build only after the kit was rebuilt (route 1: a new sandbox rebuilds; route 2: new digest in `AGY_SBX_KIT`). Clear the cache with `sbx kit builder rm` if sbx reuses a stale one. |
| Quota drains fast | Parallel jobs share one subscription: lower `AGY_MAX_JOBS`, prefer smaller models, check `agy usage`. |

## What was verified
- The route-2b scripts are tested offline with a fake `curl` and `docker` (`bash ci/test-ci.sh`: public, missing and private
  repository, API errors, malformed answers), and `bash ci/agy-kit.sh smoke` was run for real. **Not verified:** a real
  sign-in to the Docker Hub API with a token, and a real push (no account was used).
- The integration in `agentctl` is tested against `tests/fake-bin/agy` and `tests/fake-bin/sbx` (`tests/test.sh`).
- The recipe was built with plain `docker build` and through the real sandbox-kit frontend
  (`docker buildx build kits/antigravity-mixin -f kits/antigravity-mixin/agy-mixin.yaml --platform linux/amd64 --provenance=false --sbom=false -o type=oci,dest=kit.tar`,
  the route-2 command with a local output instead of `--push`). The build checks the SHA-512, installs `agy` 1.6.1 and
  `agy --version` reports it. It fails on an unset pin, a wrong checksum and a version mismatch, and changing
  anything in `agy.pin` re-runs the download (the layer cache is invalidated).
- **Not verified here** (no `sbx` and no Antigravity login in the environment this was written in): the `sbx` side,
  i.e. `sbx create --kit <dir>` building through the builder sandbox, pulling a private Docker Hub kit with a stored
  registry credential, and the OAuth sign-in. The flags used for the registry credential come from the `sbx secret set`
  reference; check them against `sbx secret set --help` on your version. Real `agy --output-format stream-json` field
  names and concurrent OAuth refresh are worth a smoke test on your own server (`tests/smoke.sh`).
