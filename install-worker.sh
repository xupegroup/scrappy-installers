#!/usr/bin/env bash
#
# install-worker.sh — provision a Scrappy worker on a fresh mini-PC.
#
# What it does (idempotent — re-run is safe):
#   1. Installs Docker + compose plugin if missing
#   2. Prompts for a Scrappy worker token (the only secret you type)
#   3. Calls api.scrappy.hu/v1/internal/bootstrap with that token to learn
#      where to pull the worker image from: the API's own registry proxy
#      (current), or GHCR with a shared PAT (APIs older than the proxy)
#   4. Writes /opt/scrappy/worker.env (mode 600)
#   5. Writes /opt/scrappy/docker-compose.yml (worker + watchtower), with
#      the host's name and /opt/scrappy/host-info (inventory, host disk)
#      mounted read-only into the worker
#   6. docker login to that registry. With the proxy the password is this
#      machine's own worker token: no shared credential on the host, and
#      disabling or deleting the worker in the admin also cuts image pulls.
#   7. docker compose pull && up -d
#   8. Tails the worker log briefly to confirm boot
#
# After the first run, no manual updates are needed: Watchtower polls the
# registry every 5 min and rolls the container when a new image lands.
#
# Re-running on a machine installed before the proxy moves it over: new
# login, `docker logout ghcr.io`, new image reference, old image removed.
#
# Usage:
#   sudo ./install-worker.sh
#
# Only one prompt: the worker token. Everything else is hardcoded — workers
# in the wild always point at api.scrappy.hu, and the worker's display name
# comes from the admin UI (the API returns the canonical name on identity
# confirm, so the local label is irrelevant).
#
# Override defaults via env if you really need to (e.g. dev/staging API):
#   sudo WORKER_TOKEN=wk_live_... API_BASE_URL=https://api.staging.scrappy.hu \
#        WORKER_CONCURRENCY=4 ./install-worker.sh

set -euo pipefail

# ─── paths + defaults ────────────────────────────────────────────────────
SCRAPPY_DIR=/opt/scrappy
WORKER_ENV="${SCRAPPY_DIR}/worker.env"
HOST_INFO_DIR="${SCRAPPY_DIR}/host-info"
COMPOSE_FILE="${SCRAPPY_DIR}/docker-compose.yml"
LEGACY_IMAGE=ghcr.io/xupegroup/scrappy-worker

# Hardcoded defaults — env-var override stays available for dev/staging.
API_BASE_URL=${API_BASE_URL:-https://api.scrappy.hu}
WORKER_CONCURRENCY=${WORKER_CONCURRENCY:-2}

# ─── pre-flight ──────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
  echo "This script must run as root (sudo $0)." >&2
  exit 1
fi

step()  { printf '\n\033[1;36m▶ %s\033[0m\n' "$*"; }
ok()    { printf '\033[1;32m✓ %s\033[0m\n' "$*"; }
warn()  { printf '\033[1;33m⚠ %s\033[0m\n' "$*"; }
fail()  { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

prompt_secret() {
  local var=$1 desc=$2
  if [[ -z "${!var:-}" ]]; then
    read -srp "  ${desc} (input hidden): " val
    echo
    [[ -n "$val" ]] || fail "${desc} is required"
    printf -v "$var" '%s' "$val"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command missing: $1"
}

# ─── 1. Docker + curl + jq ───────────────────────────────────────────────
step "Checking host prerequisites"
if ! command -v docker >/dev/null 2>&1; then
  step "Installing Docker"
  curl -fsSL https://get.docker.com | sh
  ok "Docker installed"
else
  ok "Docker already present ($(docker --version))"
fi
if ! docker compose version >/dev/null 2>&1; then
  fail "docker compose plugin missing — run 'apt-get install docker-compose-plugin' or upgrade Docker."
fi
require_cmd curl
if ! command -v jq >/dev/null 2>&1; then
  step "Installing jq"
  apt-get update -qq && apt-get install -y -qq jq
fi

# ─── 2. Prompt ───────────────────────────────────────────────────────────
prompt_secret WORKER_TOKEN "Worker token (wk_live_...)"

# ─── 3. Bootstrap call ───────────────────────────────────────────────────
step "Asking ${API_BASE_URL} where to pull the worker image from"
BOOTSTRAP_URL="${API_BASE_URL%/}/v1/internal/bootstrap"
BOOTSTRAP_RESPONSE=$(curl -fsS -X POST \
  -H "X-Worker-Token: ${WORKER_TOKEN}" \
  -H "content-type: application/json" \
  "$BOOTSTRAP_URL" \
  || fail "Bootstrap call failed — is the worker token valid? Is ${BOOTSTRAP_URL} reachable?")

REGISTRY=$(printf '%s' "$BOOTSTRAP_RESPONSE" | jq -r '.registry // empty')
PROXY_IMAGE=$(printf '%s' "$BOOTSTRAP_RESPONSE" | jq -r '.worker_image // empty')
GHCR_USER=$(printf '%s' "$BOOTSTRAP_RESPONSE" | jq -r '.ghcr_user // empty')
GHCR_PAT=$(printf '%s' "$BOOTSTRAP_RESPONSE" | jq -r '.ghcr_pat // empty')
if [[ -n "$REGISTRY" && -n "$PROXY_IMAGE" ]]; then
  WORKER_IMAGE=$PROXY_IMAGE
  ok "Registry proxy: ${WORKER_IMAGE} (login with this worker's token)"
elif [[ -n "$GHCR_USER" && -n "$GHCR_PAT" ]]; then
  REGISTRY=ghcr.io
  WORKER_IMAGE=${LEGACY_IMAGE}:latest
  warn "API without the registry proxy: pulling from GHCR with the shared PAT"
else
  fail "Bootstrap response has neither registry + worker_image nor ghcr_user + ghcr_pat."
fi

# ─── 4. /opt/scrappy ─────────────────────────────────────────────────────
step "Provisioning ${SCRAPPY_DIR}"
mkdir -p "$SCRAPPY_DIR"
chmod 700 "$SCRAPPY_DIR"

# ─── 5. worker.env ───────────────────────────────────────────────────────
step "Writing ${WORKER_ENV}"
umask 077
cat > "$WORKER_ENV" <<EOF
# Generated by install-worker.sh on $(date --iso-8601=seconds)
# Do not commit this file anywhere.

WORKER_TOKEN=${WORKER_TOKEN}
API_BASE_URL=${API_BASE_URL}
WORKER_CONCURRENCY=${WORKER_CONCURRENCY}
NODE_ENV=production
LOG_LEVEL=info
EOF
chmod 600 "$WORKER_ENV"
ok "Wrote ${WORKER_ENV} (mode 600)"

# ─── 5b. host-info (inventory + host disk for the worker's metrics) ─────
# The worker reads inventory.json from here and statfs()es the mount for
# the host disk usage. scrappy-inventory ships with the autoinstall ISO;
# on hand-installed hosts the directory just stays empty.
install -d -m 0755 "$HOST_INFO_DIR"
if command -v scrappy-inventory >/dev/null 2>&1; then
  if scrappy-inventory; then
    ok "Host inventory written to ${HOST_INFO_DIR}"
  else
    warn "scrappy-inventory failed, continuing without inventory"
  fi
fi
WORKER_HOSTNAME=$(hostnamectl --static 2>/dev/null || cat /etc/hostname)

# ─── 6. docker-compose.yml ───────────────────────────────────────────────
step "Writing ${COMPOSE_FILE}"
cat > "$COMPOSE_FILE" <<EOF
# Generated by install-worker.sh — re-run the script to regenerate.

name: scrappy-worker

services:
  worker:
    image: ${WORKER_IMAGE}
    container_name: scrappy-worker
    # The host's name instead of a random container id.
    hostname: ${WORKER_HOSTNAME}
    restart: unless-stopped
    env_file: ${WORKER_ENV}
    mem_limit: 2g
    # tini as PID 1: reaps orphaned Chromium processes and forwards
    # SIGTERM to node, which drains in-flight jobs.
    init: true
    volumes:
      - ${HOST_INFO_DIR}:/host-info:ro
    # The worker drains in-flight jobs for up to 30s on SIGTERM; Docker's
    # default 10s would cut jobs short on host reboots (unattended-upgrades).
    stop_grace_period: 40s
    labels:
      # Watchtower picks up only labeled containers.
      - "com.centurylinklabs.watchtower.enable=true"

  watchtower:
    # nickfedor/watchtower is the maintained fork — the original
    # containrrr/watchtower is archived (2023) and chokes on Docker
    # daemons newer than ~25.x with "client version 1.25 is too old".
    image: nickfedor/watchtower:latest
    container_name: scrappy-watchtower
    restart: unless-stopped
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      # The host's docker login, for pulling from the private registry.
      # The directory, not config.json itself: docker login replaces the
      # file, and a file bind mount would keep showing the old login.
      - /root/.docker:/docker-config:ro
    environment:
      DOCKER_CONFIG: /docker-config
      WATCHTOWER_LABEL_ENABLE: "true"
      # Poll every 5 minutes. New :latest digest from CI rolls out within
      # one cycle. Tune up if you want faster propagation.
      WATCHTOWER_POLL_INTERVAL: "300"
      # Give the worker time to drain in-flight jobs (the worker itself
      # honors SIGTERM with a 30s drain budget).
      WATCHTOWER_TIMEOUT: "45s"
      # Remove the old image after a successful update so disk doesn't grow.
      WATCHTOWER_CLEANUP: "true"
EOF
ok "Wrote ${COMPOSE_FILE}"

# ─── 7. Registry login ───────────────────────────────────────────────────
# Dev / test ISOs talk to an http:// API; Docker only uses a plain-http
# registry when it is listed as insecure (localhost always is). Production
# (https) never gets here.
if [[ "$REGISTRY" != ghcr.io && "$API_BASE_URL" == http://* \
      && "$REGISTRY" != localhost:* && "$REGISTRY" != 127.0.0.1:* ]]; then
  DAEMON_JSON=/etc/docker/daemon.json
  if ! jq -e --arg r "$REGISTRY" '(."insecure-registries" // []) | index($r)' "$DAEMON_JSON" >/dev/null 2>&1; then
    warn "http:// API: allowing ${REGISTRY} as an insecure registry (dev only)"
    current=$( [[ -s "$DAEMON_JSON" ]] && cat "$DAEMON_JSON" || echo '{}')
    printf '%s' "$current" | jq --arg r "$REGISTRY" '."insecure-registries" = ((."insecure-registries" // []) + [$r] | unique)' > "${DAEMON_JSON}.tmp"
    mv "${DAEMON_JSON}.tmp" "$DAEMON_JSON"
    systemctl restart docker
  fi
fi

step "Logging in to ${REGISTRY}"
if [[ "$REGISTRY" == ghcr.io ]]; then
  printf '%s' "$GHCR_PAT" | docker login ghcr.io -u "$GHCR_USER" --password-stdin >/dev/null
else
  printf '%s' "$WORKER_TOKEN" | docker login "$REGISTRY" -u worker --password-stdin >/dev/null
  # A login left over from the shared-PAT era must not linger on the host.
  docker logout ghcr.io >/dev/null 2>&1 || true
fi
ok "docker login ${REGISTRY} OK"

# ─── 8. Pull + start ─────────────────────────────────────────────────────
step "Pulling worker image"
docker compose -f "$COMPOSE_FILE" pull
step "Starting worker + watchtower"
docker compose -f "$COMPOSE_FILE" up -d
ok "docker compose up -d done"

if [[ "$REGISTRY" != ghcr.io ]]; then
  # Moved over from GHCR: the old image (~3.5 GB) is no longer referenced
  # and Watchtower only cleans up images it replaced itself.
  old=$(docker images --format '{{.Repository}}:{{.Tag}}' "$LEGACY_IMAGE")
  if [[ -n "$old" ]]; then
    # shellcheck disable=SC2086
    docker image rm $old >/dev/null 2>&1 || true
    docker image prune -f >/dev/null 2>&1 || true
    ok "Removed the old ${LEGACY_IMAGE} image"
  fi
fi

# ─── 9. Verify ───────────────────────────────────────────────────────────
step "Waiting 6s for boot, then tailing worker log"
sleep 6
docker logs scrappy-worker --tail 30 || true

cat <<'EOM'

──────────────────────────────────────────────────────────────────────
✓ Worker installed and running.

Useful commands:
  docker logs -f scrappy-worker        # live worker log
  docker logs -f scrappy-watchtower    # update daemon log
  docker compose -f /opt/scrappy/docker-compose.yml ps

After rotating the worker token in the admin, re-run this script with the
new token: the image registry login uses the same token.
  sudo install-worker.sh

To uninstall completely:
  docker compose -f /opt/scrappy/docker-compose.yml down
  rm -rf /opt/scrappy
  docker logout api.scrappy.hu
──────────────────────────────────────────────────────────────────────
EOM
