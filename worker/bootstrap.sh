#!/usr/bin/env bash
# Runs INSIDE a fresh sandbox before the agent starts.
# Env: JOB_ID REPO BASE BRANCH (set by agentctl via `sbx exec -e`); optional APT_PACKAGES, GIT_EMAIL
# (config WORKER_GIT_EMAIL, the e-mail of the agent's commits).
set -euo pipefail

SB_HOME="${SB_HOME:-/home/agent}"
JOB=$SB_HOME/job
WS=$SB_HOME/workspace
mkdir -p "$WS"
cd "$WS"

# --- Base packages + resilient apt ------------------------------------------
# apt mirrors sometimes serve a file mid-sync ("size mismatch" / "Hash Sum mismatch");
# a retry fixes it. Make every apt call in this VM retry (setup scripts and the agent too).
APT_CONF_D="${APT_CONF_D:-/etc/apt/apt.conf.d}"
printf 'Acquire::Retries "5";\n' | sudo tee "$APT_CONF_D/80-agent-pool-retries" >/dev/null \
  || echo "warn: could not configure apt retries" >&2
apt_install() {   # install packages that aren't there yet, retrying whole runs
  local missing=() p try
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || missing+=("$p")
  done
  ((${#missing[@]})) || return 0
  echo "== installing ${missing[*]}"
  for try in 1 2 3; do
    if sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"; then
      return 0
    fi
    echo "warn: apt attempt $try failed; retrying" >&2; sleep $((try * 5))
  done
  return 1
}
# Not fatal: the agent can still install things itself if this fails.
read -r -a pkgs <<<"${APT_PACKAGES:-}"
if ((${#pkgs[@]})); then apt_install "${pkgs[@]}" || echo "warn: could not install ${pkgs[*]}; continuing" >&2; fi

git config --global user.name  "agent-pool"
git config --global user.email "${GIT_EMAIL:-agent-pool@localhost}"
git config --global init.defaultBranch main
git config --global push.autoSetupRemote true
# Guard against committing generated data (see git-guard.sh); the repo's own hooks still run.
if [[ -f "$JOB/git-guard.sh" ]]; then
  mkdir -p "$SB_HOME/.agent-pool-hooks"
  cp "$JOB/git-guard.sh" "$SB_HOME/.agent-pool-hooks/git-guard"
  chmod 755 "$SB_HOME/.agent-pool-hooks/git-guard"
  ln -sf git-guard "$SB_HOME/.agent-pool-hooks/pre-commit"
  ln -sf git-guard "$SB_HOME/.agent-pool-hooks/pre-push"
  git config --global core.hooksPath "$SB_HOME/.agent-pool-hooks"
fi

if [[ -f "$JOB/repo.bundle" ]]; then
  # Exact local state sent by the requester (may include uncommitted work).
  ref=$(git bundle list-heads "$JOB/repo.bundle" | awk 'NR==1{print $2}')
  [[ -n "$ref" ]] || { echo "bundle has no refs" >&2; exit 1; }
  git init --quiet repo
  cd repo
  git remote add origin "https://github.com/$REPO.git"
  git fetch --quiet "$JOB/repo.bundle" "+$ref:refs/agent-pool/base"
  git checkout --quiet -B "$BRANCH" refs/agent-pool/base
  # Make the remote's branches visible to the agent (best effort).
  git fetch --quiet origin || echo "warn: could not fetch origin" >&2
else
  git clone --quiet --branch "$BASE" "https://github.com/$REPO.git" repo
  cd repo
  git checkout --quiet -b "$BRANCH"
fi

# Compile cache client (sccache), when the pool enables it: a pinned, checksummed release.
# Not fatal: builds then simply run without the cache.
if [[ -n "${SCCACHE_URL:-}" ]] && ! command -v sccache >/dev/null 2>&1; then
  if ( set -e; curl -fsSL --retry 3 -o /tmp/sccache.tgz "$SCCACHE_URL"
       echo "$SCCACHE_SHA256  /tmp/sccache.tgz" | sha256sum -c --quiet -
       tar xzf /tmp/sccache.tgz -C /tmp
       sudo install /tmp/sccache-*/sccache /usr/local/bin/sccache ); then
    echo "== sccache installed (compile cache)"
  else
    echo "warn: could not install sccache; builds run without the compile cache" >&2
  fi
fi

# Project-defined setup (committed in the project repo).
if [[ -f .agent-pool/setup.sh ]]; then
  echo "== running .agent-pool/setup.sh"
  bash .agent-pool/setup.sh
fi

# Job-specific setup sent with this job.
if [[ -f "$JOB/setup.sh" ]]; then
  echo "== running job setup.sh"
  bash "$JOB/setup.sh"
fi

echo "== bootstrap ok: $(git rev-parse --short HEAD) on $BRANCH"
