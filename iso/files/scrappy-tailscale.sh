#!/usr/bin/env bash
#
# scrappy-tailscale — join the worker to the Scrappy tailnet (remote SSH).
#
# Asks the Scrappy API, with the worker's own token, for a single-use
# Tailscale auth key that expires in an hour and is tagged tag:worker, then
# runs `tailscale up` with it. Nothing reusable is stored on the machine: the
# key lives in a root-only file under /run until `tailscale up` returns. The
# tailnet policy lets only the admin reach tag:worker, on port 22.
#
# Idempotent: exits at once when Tailscale is already up. On the ISO it runs
# as scrappy-tailscale.service (every boot, retried every 5 min on failure);
# a worker installed earlier runs it once by hand:
#   curl -fsSL https://raw.githubusercontent.com/xupegroup/scrappy-installers/main/iso/files/scrappy-tailscale.sh | sudo bash
#
# Exit 0 also when the API has no Tailscale set up (HTTP 404): nothing to do.

set -euo pipefail

WORKER_ENV=/opt/scrappy/worker.env
KEYRING=/usr/share/keyrings/tailscale-archive-keyring.gpg
KEY_URL=https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg
KEY_FPR=2596A99EAAB33821893C0A79458CA832957F5868   # Tailscale Inc. package signing key

log() { echo "scrappy-tailscale: $*"; }
die() { log "$*"; exit 1; }

[[ $EUID -eq 0 ]] || die "must run as root"
[[ -r "$WORKER_ENV" ]] || die "${WORKER_ENV} missing: install the worker first"
command -v jq >/dev/null || die "jq missing"

env_value() { sed -n "s/^$1=//p" "$WORKER_ENV" | tail -n1; }
WORKER_TOKEN=$(env_value WORKER_TOKEN)
API_BASE_URL=$(env_value API_BASE_URL)
API_BASE_URL=${API_BASE_URL%/}
[[ "$WORKER_TOKEN" =~ ^wk_live_[A-Za-z0-9]+$ ]] || die "no valid WORKER_TOKEN in ${WORKER_ENV}"
[[ "$API_BASE_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]] || die "invalid API_BASE_URL"

# Remote access is the only way into a worker in the field, so Tailscale
# must keep working on its own: unattended-upgrades (on by default on
# Ubuntu; the ISO adds the nightly run and reboot) updates it with the OS.
# Written before the "already connected" exit so a re-run fixes an older
# install too.
keep_tailscale_updated() {
  local conf=/etc/apt/apt.conf.d/53scrappy-tailscale
  [[ -f "$conf" ]] && return 0
  printf '%s\n' \
    '// Scrappy worker: Tailscale is how the fleet is reached; keep it current.' \
    'Unattended-Upgrade::Origins-Pattern:: "origin=Tailscale";' > "$conf"
  chmod 0644 "$conf"
}

# ─── already in the tailnet? ────────────────────────────────────────────
if command -v tailscale >/dev/null 2>&1 \
   && [[ "$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty')" == Running ]]; then
  keep_tailscale_updated
  log "already connected as $(tailscale ip -4 2>/dev/null | head -n1)"
  exit 0
fi

umask 077
WORK=$(mktemp -d /run/scrappy-tailscale.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

# ─── ask the API for a key first: no install when it's not set up ───────
printf 'X-Worker-Token: %s\n' "$WORKER_TOKEN" > "${WORK}/headers"
code=$(curl -sS --max-time 30 -X POST -H @"${WORK}/headers" -o "${WORK}/response" -w '%{http_code}' \
  "${API_BASE_URL}/v1/internal/tailscale-auth-key" 2>/dev/null) || code=000
case "$code" in
  200) ;;
  404) log "Tailscale is not set up on the API; skipping"; exit 0 ;;
  *) die "auth key request failed (HTTP ${code})" ;;
esac
jq -r '.auth_key // empty' "${WORK}/response" > "${WORK}/authkey"
rm -f "${WORK}/response"
[[ "$(cat "${WORK}/authkey")" =~ ^tskey-[A-Za-z0-9-]+$ ]] || die "the API response had no valid auth key"

# ─── install Tailscale from its apt repo (key fingerprint pinned) ───────
if ! command -v tailscale >/dev/null 2>&1; then
  if [[ ! -s "$KEYRING" ]]; then
    curl -fsSL --max-time 60 -o "${WORK}/key.gpg" "$KEY_URL" || die "could not download the Tailscale apt key"
    install -m 0644 "${WORK}/key.gpg" "$KEYRING"
  fi
  fpr=$(gpg --show-keys --with-colons "$KEYRING" 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')
  [[ "$fpr" == "$KEY_FPR" ]] || { rm -f "$KEYRING"; die "Tailscale apt key fingerprint mismatch (${fpr:-none})"; }
  printf 'deb [signed-by=%s] https://pkgs.tailscale.com/stable/ubuntu noble main\n' "$KEYRING" \
    > /etc/apt/sources.list.d/tailscale.list
  chmod 0644 /etc/apt/sources.list.d/tailscale.list
  apt-get update -q
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q tailscale
  systemctl enable --now tailscaled
fi
keep_tailscale_updated

# ─── join ───────────────────────────────────────────────────────────────
# The key is read from the file, never put on the command line. DNS stays
# the machine's own (no MagicDNS rewrite of resolv.conf on a worker).
tailscale up --auth-key="file:${WORK}/authkey" --hostname="$(hostnamectl --static 2>/dev/null || hostname)" \
  --accept-dns=false --timeout=120s
log "connected as $(tailscale ip -4 2>/dev/null | head -n1)"
