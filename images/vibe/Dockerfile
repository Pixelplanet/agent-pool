# Mistral Vibe on Docker's shell-docker sandbox template, for `sbx create -t` (agent-pool's
# VIBE_SBX_TEMPLATE). See ../README.md. Build it with an exact release:
#   docker build --build-arg VIBE_VERSION=X.Y.Z -t vibe-image:X.Y.Z images/vibe
#
# - The base is pinned by digest and brings the `agent` user (uid 1000), uv and Python (>= 3.12).
#   Its USER, ENTRYPOINT, CMD, WORKDIR, ENV and com.docker.sandboxes* labels are kept: nothing below may set them.
# - Every package is installed from a lock with SHA-256 hashes (wheels only, no build scripts). The lock is
#   made here from PyPI and stays in the image: /usr/local/share/vibe-image/requirements.lock.
# - The result is a normal `uv tool` install, so `uv tool install --force mistral-vibe==X` (what
#   agentctl runs when VIBE_VERSION differs) upgrades it in place.
#
# To move to a newer base, change the digest in BOTH FROM lines (smoke.sh checks what sbx relies on).

FROM docker/sandbox-templates:shell-docker@sha256:b178ca62ec2e79af2a044e3ec321bdb72188690e1c15d573ea5524b397554d3d AS lock
ARG VIBE_VERSION
RUN set -eu; \
    printf '%s\n' "${VIBE_VERSION:-}" | grep -qxE '[0-9]+\.[0-9]+\.[0-9]+' \
      || { echo "VIBE_VERSION must be a release x.y.z (got '${VIBE_VERSION:-}'): --build-arg VIBE_VERSION=X.Y.Z" >&2; exit 1; }; \
    mkdir /tmp/lock; cd /tmp/lock; \
    printf 'mistral-vibe==%s\n' "$VIBE_VERSION" > requirements.in; \
    uv pip compile --no-cache --no-python-downloads --python /usr/bin/python3 --only-binary :all: \
      --generate-hashes --no-header -o requirements.lock requirements.in >/dev/null; \
    grep -qF "mistral-vibe==$VIBE_VERSION " requirements.lock

FROM docker/sandbox-templates:shell-docker@sha256:b178ca62ec2e79af2a044e3ec321bdb72188690e1c15d573ea5524b397554d3d
ARG VIBE_VERSION
COPY --from=lock --chown=0:0 /tmp/lock/requirements.lock /usr/local/share/vibe-image/requirements.lock
# 1. The hash-checked install, into the place `uv tool` uses.
# 2. `uv tool install` over it, offline (only the wheels just checked are available): it changes no package,
#    it writes uv's receipt and the links in ~/.local/bin, so uv treats this as its own install.
# 3. What is installed must be exactly the lock.
RUN set -eu; \
    lock=/usr/local/share/vibe-image/requirements.lock; tool="$HOME/.local/share/uv/tools/mistral-vibe"; \
    export UV_CACHE_DIR=/tmp/uv-cache UV_PYTHON_DOWNLOADS=never; \
    uv venv --python /usr/bin/python3 "$tool"; \
    uv pip install --python "$tool/bin/python" --require-hashes --only-binary :all: --compile-bytecode -r "$lock"; \
    uv tool install --offline --force --python /usr/bin/python3 "mistral-vibe==$VIBE_VERSION"; \
    uv pip freeze --python "$tool/bin/python" | sort > /tmp/installed; \
    grep -oE '^[A-Za-z0-9._-]+==[^ ;]+' "$lock" | sort > /tmp/locked; \
    diff /tmp/locked /tmp/installed; \
    got=$(VIBE_HOME=/tmp/vibe-home "$HOME/.local/bin/vibe" --version); \
    [ "$got" = "vibe $VIBE_VERSION" ] || { echo "vibe --version says '$got', expected $VIBE_VERSION" >&2; exit 1; }; \
    rm -rf /tmp/uv-cache /tmp/vibe-home /tmp/installed /tmp/locked
# These replace the base's own (Ubuntu's) values.
LABEL org.opencontainers.image.title="vibe-image" \
      org.opencontainers.image.description="Mistral Vibe on Docker's shell-docker sandbox template, for agent-pool (unofficial, not made by Mistral or Docker)" \
      org.opencontainers.image.version="$VIBE_VERSION"
