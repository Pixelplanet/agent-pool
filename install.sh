#!/usr/bin/env bash
# Server installer for agent-pool. Run as root from the cloned repo:
#   sudo git clone https://github.com/Pixelplanet/agent-pool /opt/agent-pool
#   sudo /opt/agent-pool/install.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
POOL_USER=agentpool
[[ $EUID -eq 0 ]] || { echo "run as root (sudo)"; exit 1; }

step() { echo; echo "==> $*"; }

step "Checking host"
. /etc/os-release
if [[ "${ID:-}" != ubuntu ]] || ! dpkg --compare-versions "${VERSION_ID:-0}" ge 24.04; then
  echo "Docker Sandboxes supports Ubuntu 24.04 or later; this is ${PRETTY_NAME:-unknown}."; exit 1
fi
[[ -e /dev/kvm ]] || { echo "/dev/kvm missing: enable virtualization (VT-x) in BIOS"; exit 1; }
echo "ok: $PRETTY_NAME, KVM present"

step "Installing packages"
apt-get update -qq
apt-get install -y -qq jq git bsdextrautils curl procps >/dev/null
if ! command -v sbx >/dev/null; then
  curl -fsSL https://get.docker.com | REPO_ONLY=1 sh
  apt-get install -y -qq docker-sbx
fi
echo "sbx: $(sbx version 2>/dev/null | head -1 || echo installed)"

step "Creating user $POOL_USER"
id "$POOL_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$POOL_USER"
usermod -aG kvm "$POOL_USER"
loginctl enable-linger "$POOL_USER" || true
install -d -m 700 -o "$POOL_USER" -g "$POOL_USER" "/home/$POOL_USER/.ssh"
touch "/home/$POOL_USER/.ssh/authorized_keys"
chown "$POOL_USER:$POOL_USER" "/home/$POOL_USER/.ssh/authorized_keys"; chmod 600 "/home/$POOL_USER/.ssh/authorized_keys"

step "Config and state"
install -d -m 755 /etc/agent-pool
[[ -f /etc/agent-pool/config ]] || install -m 644 "$ROOT/config/config.example" /etc/agent-pool/config
if [[ ! -f /etc/agent-pool/claude.env ]]; then
  echo "CLAUDE_CODE_OAUTH_TOKEN=" > /etc/agent-pool/claude.env
fi
chown "$POOL_USER:$POOL_USER" /etc/agent-pool/claude.env; chmod 600 /etc/agent-pool/claude.env
install -d -m 700 -o "$POOL_USER" -g "$POOL_USER" /var/lib/agent-pool
chmod 755 "$ROOT/bin/agentctl" "$ROOT/bin/agentctl-ssh" "$ROOT/bin/agentpool-docker-login" "$ROOT/worker/bootstrap.sh"
ln -sf "$ROOT/bin/agentctl" /usr/local/bin/agentctl

step "sbx daemon (systemd user service for $POOL_USER)"
POOL_UID=$(id -u "$POOL_USER")
POOL_HOME=$(getent passwd "$POOL_USER" | cut -d: -f6)
# sbx clients find the daemon via XDG_RUNTIME_DIR; `sudo -iu` shells don't always set it.
grep -q 'XDG_RUNTIME_DIR' "$POOL_HOME/.profile" 2>/dev/null || \
  echo 'export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"' >> "$POOL_HOME/.profile"
chown "$POOL_USER:$POOL_USER" "$POOL_HOME/.profile"
install -d -o "$POOL_USER" -g "$POOL_USER" "$POOL_HOME/.config" "$POOL_HOME/.config/systemd" "$POOL_HOME/.config/systemd/user"
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/sbx-daemon.service" "$POOL_HOME/.config/systemd/user/sbx-daemon.service"
# Linger starts agentpool's user manager at boot (and now).
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -d "/run/user/$POOL_UID" ]] && break; sleep 1; done
systemctl --user -M "$POOL_USER@" daemon-reload
systemctl --user -M "$POOL_USER@" enable --now sbx-daemon.service
sleep 2
systemctl --user -M "$POOL_USER@" is-active --quiet sbx-daemon.service \
  && echo "sbx daemon running" \
  || echo "WARNING: sbx daemon not running: systemctl --user -M $POOL_USER@ status sbx-daemon"

step "Tick timer (resumes waiting chains after a restart)"
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-tick.service" "$POOL_HOME/.config/systemd/user/agent-pool-tick.service"
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-tick.timer" "$POOL_HOME/.config/systemd/user/agent-pool-tick.timer"
systemctl --user -M "$POOL_USER@" daemon-reload
systemctl --user -M "$POOL_USER@" enable --now agent-pool-tick.timer

step "Dashboard snapshot collector (no network port)"
getent group apdash >/dev/null || groupadd -r apdash
APDASH_GID=$(getent group apdash | cut -d: -f3)
install -d -o "$POOL_USER" -g apdash -m 2750 /var/lib/agent-pool-dash
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-dash.service" "$POOL_HOME/.config/systemd/user/agent-pool-dash.service"
chmod 755 "$ROOT/bin/agentpool-vmstat" "$ROOT/bin/agentpool-dash-collect"
systemctl --user -M "$POOL_USER@" daemon-reload
systemctl --user -M "$POOL_USER@" enable agent-pool-dash.service
systemctl --user -M "$POOL_USER@" restart agent-pool-dash.service   # pick up updates (it keeps no state)
echo "snapshot: /var/lib/agent-pool-dash/snapshot.json (group apdash, gid $APDASH_GID)"

step "Dashboard Save inbox (model policy; off unless APDASH_WRITE=on)"
# Always created: the web container mounts it (its only writable mount). nginx (group apdash)
# writes one world-readable file there; agentpool owns the directory, so it can read and move
# that file without joining the apdash group.
install -d -o "$POOL_USER" -g apdash -m 2770 /var/lib/agent-pool-dash-inbox
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-policy.service" "$POOL_HOME/.config/systemd/user/agent-pool-policy.service"
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-policy.path" "$POOL_HOME/.config/systemd/user/agent-pool-policy.path"
systemctl --user -M "$POOL_USER@" daemon-reload
DASH_WRITE=$(bash -c 'source /etc/agent-pool/config 2>/dev/null; echo "${APDASH_WRITE:-off}"')
if [[ "$DASH_WRITE" == on ]]; then
  systemctl --user -M "$POOL_USER@" enable --now agent-pool-policy.path
  echo "Save: on (the stack also needs APDASH_WRITE=on and APDASH_OWNER_LOGIN, see docs/DASHBOARD.md)"
else
  systemctl --user -M "$POOL_USER@" disable --now agent-pool-policy.path >/dev/null 2>&1 || true
  echo "Save: off (read-only dashboard; set APDASH_WRITE=on in /etc/agent-pool/config to enable)"
fi

step "Dashboard endpoint requests (tmpfs secrets inbox; off unless APDASH_SECRETS=on)"
# The tmpfs inbox the dashboard container mounts at /inbox-secrets: nginx (group apdash) writes
# one request file there (it may carry a key, so RAM only); agentpool owns the directory.
install -m 644 "$ROOT/deploy/dashboard/tmpfiles.d/agent-pool-dash-secrets.conf" /etc/tmpfiles.d/agent-pool-dash-secrets.conf
systemd-tmpfiles --create /etc/tmpfiles.d/agent-pool-dash-secrets.conf >/dev/null 2>&1 || true
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-secrets.service" "$POOL_HOME/.config/systemd/user/agent-pool-secrets.service"
install -m 644 -o "$POOL_USER" -g "$POOL_USER" "$ROOT/systemd/agent-pool-secrets.path" "$POOL_HOME/.config/systemd/user/agent-pool-secrets.path"
systemctl --user -M "$POOL_USER@" daemon-reload
DASH_SECRETS=$(bash -c 'source /etc/agent-pool/config 2>/dev/null; echo "${APDASH_SECRETS:-off}"')
if [[ "$DASH_SECRETS" == on ]]; then
  systemctl --user -M "$POOL_USER@" enable --now agent-pool-secrets.path
  echo "Endpoints: on (agentctl provider apply-inbox also needs APDASH_WRITE=on in the root config and in the stack; docs/DASHBOARD.md)"
else
  systemctl --user -M "$POOL_USER@" disable --now agent-pool-secrets.path >/dev/null 2>&1 || true
  echo "Endpoints: off (set APDASH_SECRETS=on in /etc/agent-pool/config to enable; docs/DASHBOARD.md)"
fi

step "Compile cache (sccache, Redis in RAM) & package cache"
read -r SC_ON CC_ON SC_MEM SC_ADDR SC_NET PKG_ON PKG_ADDR PKG_GB < <(bash -c 'source /etc/agent-pool/config 2>/dev/null; echo "${WORKER_SCCACHE:-off} ${WORKER_CCACHE:-off} ${SCCACHE_MEM_GB:-4} ${SCCACHE_ADDR:-198.18.77.2:6379} ${SCCACHE_SUBNET:-198.18.77.0/29} ${WORKER_PKG_CACHE:-off} ${PKG_CACHE_ADDR:-198.18.77.3:3128} ${PKG_CACHE_MAX_GB:-10}"')
if [[ "$SC_ON" == on || "$CC_ON" == on ]]; then
  if command -v docker >/dev/null; then
    SC_ENV=/etc/agent-pool/sccache.env
    [[ -s "$SC_ENV" ]] || ( umask 077; echo "SCCACHE_REDIS_PASSWORD=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" > "$SC_ENV" )
    chown "$POOL_USER:$POOL_USER" "$SC_ENV"; chmod 600 "$SC_ENV"
    SCCACHE_MEM_GB=$SC_MEM SCCACHE_IP=${SC_ADDR%:*} SCCACHE_PORT=${SC_ADDR##*:} SCCACHE_SUBNET=$SC_NET SCCACHE_MEM_LIMIT=$((SC_MEM * 1024 + 512))m \
      docker compose --env-file "$SC_ENV" -f "$ROOT/deploy/cache/compose.yml" up -d --quiet-pull
    sudo -iu "$POOL_USER" sbx policy allow network "$SC_ADDR" >/dev/null 2>&1 || true
    sudo -iu "$POOL_USER" sbx policy check network "$SC_ADDR" 2>/dev/null | grep -q Allowed \
      && echo "compile cache: Redis at $SC_ADDR, ${SC_MEM} GB, allowed for sandboxes" \
      || echo "WARNING: $SC_ADDR is not allowed in the sandbox network policy: sudo -iu $POOL_USER sbx policy allow network $SC_ADDR"
  else
    echo "WARNING: WORKER_SCCACHE/WORKER_CCACHE=on but docker is not installed; no compile cache"
  fi
else
  echo "compile cache: off (set WORKER_SCCACHE=on or WORKER_CCACHE=on in /etc/agent-pool/config)"
fi
if [[ "$PKG_ON" == on ]]; then
  if command -v docker >/dev/null; then
    docker network inspect agent-pool-cache_cache >/dev/null 2>&1 || docker network create --subnet "$SC_NET" agent-pool-cache_cache >/dev/null
    [[ "$PKG_GB" =~ ^[0-9]+$ ]] || PKG_GB=10
    mkdir -p /var/lib/agent-pool-pkg-cache   # rendered conf, world-readable for nginx (uid 101)
    sed "s/max_size=[0-9]*g/max_size=${PKG_GB}g/" "$ROOT/deploy/cache/nginx-pkg.conf" > /var/lib/agent-pool-pkg-cache/nginx-pkg.conf
    chmod 644 /var/lib/agent-pool-pkg-cache/nginx-pkg.conf
    PKG_CACHE_IP=${PKG_ADDR%:*} PKG_CACHE_CONF=/var/lib/agent-pool-pkg-cache/nginx-pkg.conf docker compose -f "$ROOT/deploy/cache/pkg-cache.yml" up -d --quiet-pull
    sudo -iu "$POOL_USER" sbx policy allow network "$PKG_ADDR" >/dev/null 2>&1 || true
    sudo -iu "$POOL_USER" sbx policy check network "$PKG_ADDR" 2>/dev/null | grep -q Allowed \
      && echo "package cache: nginx proxy at $PKG_ADDR, allowed for sandboxes" \
      || echo "WARNING: $PKG_ADDR is not allowed in the sandbox network policy: sudo -iu $POOL_USER sbx policy allow network $PKG_ADDR"
  else
    echo "WARNING: WORKER_PKG_CACHE=on but docker is not installed; no package cache"
  fi
else
  echo "package cache: off (set WORKER_PKG_CACHE=on in /etc/agent-pool/config)"
fi

step "Extra hosts sandboxes may reach (SANDBOX_ALLOW_HOSTS)"
SB_HOSTS=$(bash -c 'source /etc/agent-pool/config 2>/dev/null; echo "${SANDBOX_ALLOW_HOSTS:-}"')
if [[ -n "${SB_HOSTS// /}" ]]; then
  for h in $SB_HOSTS; do
    sudo -iu "$POOL_USER" sbx policy allow network "$h" >/dev/null 2>&1 || true
    if sudo -iu "$POOL_USER" sbx policy check network "$h:443" 2>/dev/null | grep -q Allowed; then echo "allowed: $h"
    else echo "WARNING: $h is not allowed (sudo -iu $POOL_USER sbx policy allow network $h)"; fi
  done
else
  echo "none configured"
fi

step "Daily cleanup timer"
cat > /etc/systemd/system/agent-pool-gc.service <<EOF
[Unit]
Description=agent-pool: delete finished jobs older than JOB_TTL_DAYS
[Service]
Type=oneshot
User=$POOL_USER
ExecStart=$ROOT/bin/agentctl gc
# gc can resume waiting jobs; their runners must survive this unit finishing.
KillMode=process
EOF
cat > /etc/systemd/system/agent-pool-gc.timer <<'EOF'
[Unit]
Description=agent-pool daily cleanup
[Timer]
OnCalendar=daily
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now agent-pool-gc.timer >/dev/null

cat <<EOF

Installed. Finish setup (details in $ROOT/README.md, "Server setup"):
  1. Claude token:  put CLAUDE_CODE_OAUTH_TOKEN=... (from 'claude setup-token') in /etc/agent-pool/claude.env
  2. Docker login:  sudo -iu $POOL_USER sbx login            (device code: open the URL it shows)
                    or with an access token:
                    sudo -iu $POOL_USER $ROOT/bin/agentpool-docker-login <docker-id>
                    then check: sudo -iu $POOL_USER sbx ls   (must succeed)
  3. Network:       sudo -iu $POOL_USER sbx policy init balanced
  4. GitHub token:  sudo -iu $POOL_USER sbx secret set github
  5. SSH keys:      add your machines' keys to /home/$POOL_USER/.ssh/authorized_keys with
                    command="$ROOT/bin/agentctl-ssh <owner-name>",restrict
  6. Smoke test:    sudo -iu $POOL_USER $ROOT/tests/smoke.sh OWNER/REPO
  7. Dashboard:     Portainer > Stacks > Add stack > Repository:
                    URL https://github.com/Pixelplanet/agent-pool, reference refs/heads/main,
                    compose path deploy/dashboard/compose.yml, env APDASH_GID=$APDASH_GID,
                    (no authentication for the public repo; only a private fork needs a read-only token)
                    (or Web editor: paste $ROOT/deploy/dashboard/compose.yml + the same env)
                    (or: cd $ROOT/deploy/dashboard && APDASH_GID=$APDASH_GID docker compose up -d)
                    then, once:  tailscale serve --bg --https=8443 http://127.0.0.1:8090
                    and open the https://...:8443 address tailscale prints  (docs/DASHBOARD.md)
                    optional: stack env APDASH_OWNER_LOGIN=<your Tailscale login> limits the page
                    to you; one-click Save of the model policy also needs APDASH_WRITE=on in the
                    stack and in /etc/agent-pool/config (docs/DASHBOARD.md, "Saving the model policy")
EOF
