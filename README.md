# scrappy-installers

Public bootstrap scripts for the [Scrappy](https://scrappy.hu) infrastructure. The application code itself lives in a separate private repo — these scripts only handle initial host setup and pull pre-built images from a private container registry.

## Available scripts

### `install-worker.sh`

Provisions a Scrappy worker on a fresh mini-PC. Sets up Docker, writes the env file, generates a docker-compose with the worker container + Watchtower for auto-updates, logs in to the worker image registry with the machine's own worker token, and starts everything.

Prerequisites:
- A Linux host (Ubuntu 22.04 / 24.04 tested). Root access.
- A worker token issued from the admin UI (`wk_live_…`). **This is the only secret the operator types.**

That's it. The GitHub registry credential, S3 screenshot upload (handled by the API), and any other infrastructure secrets stay on the control plane — the mini-PC never sees them. The worker process talks to one network counterparty: `api.scrappy.hu`.

Usage:

```bash
# On the mini-PC, as root:
curl -fsSL https://raw.githubusercontent.com/xupegroup/scrappy-installers/main/install-worker.sh -o install-worker.sh
chmod +x install-worker.sh
sudo ./install-worker.sh
```

The script prompts for **only one thing**: the worker token. The API URL, worker name (defaults to `hostname`), and concurrency are hardcoded — they're either the same for every prod worker, or get overwritten by the API on identity confirm. After first install, Watchtower keeps the worker on the latest image automatically — polls every 5 minutes.

To re-run with new config (e.g. after rotating the worker token in the admin), just run the script again with the worker token. Re-running it on a machine installed before the registry proxy moves it over to the proxy.

For unusual setups (dev/staging API, custom concurrency), env vars override the defaults:

```bash
sudo WORKER_TOKEN=wk_live_... API_BASE_URL=https://api.staging.scrappy.hu \
     WORKER_CONCURRENCY=4 ./install-worker.sh
```

### Worker ISO (`iso/`)

An Ubuntu 24.04.5 autoinstall ISO that turns a mini-PC into a Scrappy worker with no installer questions: full-disk LVM, YubiKey-only SSH, unattended upgrades, Docker on first boot. The worker token is still entered once over SSH (`ssh -t kevin@<ip> sudo install-worker.sh`). Build with `make iso` (Docker, works on WSL2). Full guide, in Hungarian: [`docs/iso.md`](docs/iso.md).

### `install-runner.sh`

Provisions a self-hosted GitHub Actions runner on the production CT. See the [private repo's `docs/RUNNER_SETUP.md`](https://github.com/xupegroup/scrappy/blob/main/docs/RUNNER_SETUP.md) for the full operator playbook.

## Why a separate public repo

Mini-PCs over residential ISPs need to fetch the install script over plain HTTPS, no auth. Keeping the script here (public) while the application code stays in the private `xupegroup/scrappy` repo means:

- The bootstrap step requires zero git credentials on the new host.
- The actual worker bytes are in a private GHCR image. The script bakes no credential: the machine pulls through the API's registry proxy (`api.scrappy.hu/scrappy/worker`) with its own worker token, and the GitHub credential stays on the server.
- Operational scripts can be reviewed by anyone considering the project; no compliance concern.

## Secrets architecture

A mini-PC holds exactly one secret, its own worker token:

| Secret | Source | Purpose |
|---|---|---|
| `WORKER_TOKEN` | typed by the operator, or claimed by the zero-touch ISO's self-registration | Authenticates the worker to the API (poll / heartbeat / result / screenshot upload) **and** to the image registry proxy (`docker login api.scrappy.hu`, used by Watchtower for updates) |
| (no registry credential) | — | `/v1/internal/bootstrap` tells the installer where to pull from (`registry`, `worker_image`). The GitHub registry credential lives only on the API server. |
| (none for S3) | — | Workers don't talk to S3. Screenshot bytes go to the API which uploads. |

Disabling or deleting a worker in the admin also stops its image pulls. After rotating a worker's token, re-run `install-worker.sh` on that machine with the new token.

APIs older than the registry proxy still answer bootstrap with a shared GHCR PAT (`ghcr_user` / `ghcr_pat`); the script falls back to `docker login ghcr.io` with it.

## Updating

Push to `main` here and the next mini-PC install will pick up the new script. Existing installs are independent — they run a copy at `/opt/scrappy/...` and only touch this repo when the operator explicitly re-runs the script.
