# syntax=docker/dockerfile:1
# Adapted from https://github.com/shelajev/agy-sbx-kit (Apache-2.0); modified for agent-pool
# (pinned, checksum-verified agy download instead of the "latest" installer pipe).
#
# Installs the Google Antigravity CLI (`agy`) into ~/.local/bin and packages it as a v3 mixin
# overlay without changing the base workload's USER or ENTRYPOINT.
#
# The release comes from agy.pin (AGY_VERSION, AGY_URL, AGY_SHA512): download that exact tarball,
# check its SHA-512, extract `antigravity` to ~/.local/bin/agy and run `agy install`, which is what
# Google's install.sh does after its own download, then assert `agy --version` is the pinned version.
# COPY agy.pin is a build layer of its own, so a new pin (update-pin.sh) invalidates the cache and
# the next build installs the new release. An unset or malformed pin fails the build.
#
# This is the content recipe of agy-mixin.yaml (referenced there via `dockerfile:`).
# Do not build it on its own: build the kit through the sandbox-kit frontend, e.g.
#   docker buildx build -f agy-mixin.yaml -t agy-mixin:dev .
# or let `sbx` build it by passing this directory to --kit. See README.md.
FROM docker/sandbox-templates:shell-docker@sha256:1560168ac5fb9ce23d413c878349334c5845c07e264cd675d7867f0c78ad1761 AS build
USER agent
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
COPY --chown=1000:1000 agy.pin /tmp/agy.pin
RUN --mount=type=secret,id=proxy_ca,required=false,uid=1000,gid=1000,mode=0444 \
    set -eu; \
    pin() { sed -n "s/^$1=//p" /tmp/agy.pin | head -n1; }; \
    AGY_VERSION=$(pin AGY_VERSION); AGY_URL=$(pin AGY_URL); AGY_SHA512=$(pin AGY_SHA512); \
    [[ "$AGY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
      || { echo "agy.pin: AGY_VERSION is unset or not x.y.z ('$AGY_VERSION'); run update-pin.sh" >&2; exit 1; }; \
    [[ "$AGY_URL" =~ ^https://storage\.googleapis\.com/[A-Za-z0-9._~/+%-]+$ ]] \
      || { echo "agy.pin: AGY_URL is unset or not an https://storage.googleapis.com/ URL ('$AGY_URL')" >&2; exit 1; }; \
    [[ "$AGY_SHA512" =~ ^[0-9a-f]{128}$ ]] \
      || { echo "agy.pin: AGY_SHA512 is unset or not 128 hex characters" >&2; exit 1; }; \
    if [ -s /run/secrets/proxy_ca ]; then \
      cat /etc/ssl/certs/ca-certificates.crt /run/secrets/proxy_ca > /tmp/build-ca.crt; \
      export SSL_CERT_FILE=/tmp/build-ca.crt; \
    fi; \
    stage=$(mktemp -d); \
    curl -fsSL -o "$stage/agy.tar.gz" "$AGY_URL"; \
    echo "$AGY_SHA512  $stage/agy.tar.gz" | sha512sum -c -; \
    tar -xzf "$stage/agy.tar.gz" -C "$stage" antigravity; \
    mkdir -p /home/agent/.local/bin; \
    cp "$stage/antigravity" /home/agent/.local/bin/agy; \
    chmod +x /home/agent/.local/bin/agy; \
    /home/agent/.local/bin/agy install || true; \
    got=$(/home/agent/.local/bin/agy --version </dev/null 2>&1); \
    case "$got" in *"$AGY_VERSION"*) ;; \
      *) echo "agy --version says '$got', agy.pin says $AGY_VERSION" >&2; exit 1;; esac; \
    echo "agy $AGY_VERSION installed"; \
    rm -rf "$stage" /tmp/build-ca.crt /home/agent/.cache/antigravity

USER root
RUN mkdir -p /out/home/agent /out/usr/local/bin \
 && cp -a /home/agent/.local /out/home/agent/.local \
 && chown -R 1000:1000 /out/home/agent \
 && ln -sf /home/agent/.local/bin/agy /out/usr/local/bin/agy

# A mixin overlay must not set USER; the composed workload owns runtime identity.
FROM scratch
COPY --from=build /out /
ENV SSH_CONNECTION="sandbox 0 sandbox 0"
ENV AGY_CLI_DISABLE_AUTO_UPDATE="true"
