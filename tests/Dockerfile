# Test image for tests/test.sh: everything the suite needs, nothing else (no Docker, no network
# services; sbx, claude, codex, ssh ... are the fakes in tests/fake-bin).
#
#   docker build -t ap-test -f tests/Dockerfile tests
#   docker run --rm -v "$PWD:/src:ro" ap-test bash -c 'cp -r /src /tmp/repo && cd /tmp/repo && bash tests/test.sh'
#
# The suite runs as an unprivileged user (it refuses to run as root-owned state in some checks) and
# takes a few minutes. Select sections with TEST_ONLY, see CONTRIBUTING.md.
FROM ubuntu:26.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash ca-certificates curl git jq procps python3 util-linux bsdextrautils \
 && rm -rf /var/lib/apt/lists/*
# The checkout is copied in by a different user: let git work in it anyway.
RUN git config --system --add safe.directory '*' \
 && useradd --create-home tester
USER tester
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8
WORKDIR /home/tester
