# Images

| Image | Source | What it is |
|---|---|---|
| `ghcr.io/pixelplanet/vibe-image` | [`vibe/`](vibe) | Mistral's coding agent `vibe` on Docker's `shell-docker` sandbox template, for `--harness vibe` (`VIBE_SBX_TEMPLATE`). linux/amd64. |

**There is no Antigravity (`agy`) image**, here or in any registry of this project: Google's terms do not allow
redistributing the `agy` binary. Build that kit yourself, for your own use:
[kits/antigravity-mixin/README.md](../kits/antigravity-mixin/README.md).

The Vibe image is unofficial (not made or endorsed by Mistral or Docker). `mistral-vibe` is Apache-2.0; the base image
and the other packages in it have their own licences.

## What is in the Vibe image
- The base, pinned by digest in [`vibe/Dockerfile`](vibe/Dockerfile), with its user (`agent`), entrypoint, command, working
  directory and `com.docker.sandboxes*` labels unchanged. It contains no key and no Vibe configuration.
- `mistral-vibe` and all its dependencies, installed from wheels only and checked against a lock with SHA-256 hashes. The lock is
  made from PyPI during the build (it pins what that build installed; it does not vet PyPI) and stays in the image:
  ```bash
  docker run --rm ghcr.io/pixelplanet/vibe-image:X.Y.Z cat /usr/local/share/vibe-image/requirements.lock
  ```
- A normal `uv tool` install: when a server's `VIBE_VERSION` differs from the image, `agentctl` installs that
  release over it in each VM, as with any other template.

## Use it on a server (pin and bump)
Published versions never reach a server on their own. An admin pins one by digest; the run that published it shows these two
lines in its summary (Actions → vibe-image):
```bash
# /etc/agent-pool/config
VIBE_SBX_TEMPLATE=ghcr.io/pixelplanet/vibe-image@sha256:<digest>
VIBE_VERSION=X.Y.Z
```
The digest of a tag can also be looked up: `docker buildx imagetools inspect ghcr.io/pixelplanet/vibe-image:X.Y.Z`.
Then check it in a throwaway VM: `sudo -iu agentpool agentctl vibe status --smoke`. To bump, change both lines the same way;
to go back, restore the old ones. Setting only `VIBE_VERSION` works too, but then every new VM installs that release itself.
`VIBE_SBX_KIT` stays as it is: the kit supplies the key wiring and the network policy, which the image does not have.
More: [docs/AGENTS.md](../docs/AGENTS.md), "Mistral Vibe harness".

## How it is published
[`.github/workflows/vibe-image.yml`](../.github/workflows/vibe-image.yml) builds, runs [`vibe/smoke.sh`](vibe/smoke.sh) and only then
pushes `:X.Y.Z` and `:latest`, from `main` only (a manual run on another branch stops after the smoke test).

| Trigger | What it builds |
|---|---|
| daily | the newest stable release on PyPI (not yanked, with a Linux x86_64 wheel); nothing if its tag exists |
| push to `main` that changes `images/vibe/**` | the newest stable release, **also when its tag exists** |
| by hand | `version` (empty = newest); an existing tag only with `force` |

- **A rebuild changes the digest.** The `X.Y.Z` tag then points at a new image. Servers pinned to the old digest keep using it,
  so do not delete old, untagged versions of the package while a server may still pin them.
- `:latest` never moves to a version older than one already published. This and "does the tag exist" are checked again right
  before the push, so re-running an old failed run cannot undo a newer one. (Re-running an old *push* or *force* run does
  repeat its rebuild, with the files of that commit.) If a release is yanked after it was published, `:latest`
  stays on it: pin another version.
- If the registry cannot be read, the run fails instead of guessing.

### Once, by the owner
1. **First publish.** The push that brings `images/vibe` to `main` should start it. If it did not, run the workflow by hand with `force`
   (ghcr.io answers "denied" for a package that does not exist yet, so a run without it stops). While the package cannot be read, only the newest release becomes `:latest`.
2. **Make the package public.** GitHub creates it private: package page → *Package settings* → *Change visibility* → *Public*. This
   cannot be undone. Until then the run's summary warns that servers cannot pull it.

### Keep in mind
- **GitHub disables scheduled workflows after 60 days without repository activity** in a public repository. Turn it on again under
  Actions → vibe-image → *Enable workflow*. A missing new version is the symptom.
- **Forks** publish to their own `ghcr.io/<owner>/vibe-image`. There only a manual run does anything; set the
  repository variable `VIBE_IMAGE_AUTO=true` to get the schedule and push builds too.
- No secret is needed: the workflow uses the run's own `GITHUB_TOKEN`.

## Build and test locally
Needs bash and Docker (`latest-version.sh`, `published-tags.sh` and `plan.sh` also need curl and jq). Nothing here pushes.
```bash
v=$(bash images/vibe/latest-version.sh)
bash images/vibe/build.sh vibe-image:$v $v
bash images/vibe/smoke.sh vibe-image:$v $v --upgrade $v     # --upgrade needs the network
OWNER=example-org REBUILD=true bash images/vibe/plan.sh     # what the workflow would do
```
To move to a newer base image, change the digest in both `FROM` lines of the Dockerfile, then build and run the smoke test.
