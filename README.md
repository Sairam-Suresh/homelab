# My Homelab

This repository contains configurations and deployment files for services hosted across my homelab nodes using rootless Podman and segmented container networks.

## Architecture Overview

- **Segmented Networks (Raspberry Pi 4B):**
  - `core-internal` (`172.28.0.0/24`): Isolated core infrastructure (`tailscale`, `caddy`, `adguardhome`, `coredns`, `stepca`, `voidauth`, `external_service_proxy`). Tailscale advertises `172.28.0.0/24` as a subnet router so Tailscale clients reach AdGuard Home (`172.28.0.52`), Caddy (`172.28.0.10`), and SOCKS5 (`172.28.0.20`) without privileged host ports.
  - `proxy-net` (`external: true`): Shared ingress bridge connecting **only `caddy`** from `core` to the web-facing container of `updater` and each app stack.
  - `<app>-internal`: Private per-app bridge networks (`arkeep-internal`, `www-admin-internal`, `n8n-internal`).
  - `sparkplug` remains on host networking so Wake-on-LAN broadcasts reach the LAN.
- **Path Separation (Pi Host):**
  - Git-synced service directories: `/opt/homelab/<service>`
  - Runtime secrets & host-managed configs: `/opt/homelab/.secrets/<service>/`
  - Persistent container state/data: `/var/lib/homelab/<service>/`

## Deployment Architecture

Automated continuous deployment is handled by the **Homelab Updater Service** (`ghcr.io/sairam-suresh/homelab-update-service:latest`), running in its own isolated `updater/` stack on `proxy-net`.

When changes are pushed to `main`, GitHub Actions:
1. Connects to the homelab Tailscale network.
2. Dynamically detects changed top-level service directories containing a `deploy.yaml` (ordering app stacks first, `core` second, and `updater` last).
3. Dispatches `POST /api/v1/deploy` to `updater.lab.internal` with the repository URL, commit SHA, and service folder.
4. `homelab-update-service` verifies the commit signature against `/etc/homelab-updater/allowed_signers`, syncs files via `rsync` over SSH to `target_dir`, and invokes `bootstrap.sh`.
5. Each Pi stack's `bootstrap.sh` delegates `apply.sh` to a transient `systemd-run --user` unit guarded by `flock` so mid-deploy restarts never interrupt an update.

## Directory Structure

- `@core/`: Core infrastructure stack targeting `/opt/homelab/core` (`tailscale`, `caddy`, `coredns`, `adguardhome`, `stepca`, `voidauth`, `sparkplug`, `external_service_proxy`).
- `updater/`: Isolated `homelab-update-service` stack targeting `/opt/homelab/updater`.
- `arkeep/`: ARKeep backup server stack (paused/ignored by CI while `deploy.yaml` is renamed to `deploy.yaml.disabled`; targets `/opt/homelab/arkeep`).
- `personalwebsiteadminpanel/`: Personal website admin panel stack targeting `/opt/homelab/personalwebsiteadminpanel`.
- `n8n/`: n8n workflow automation stack targeting `/opt/homelab/n8n` (exposed at `https://n8n.lab.internal`).
- `coder/`: Coder development environment and PostgreSQL database targeting `tower` (`/home/administrator/homelab/`).
- `migrate-host.sh`: One-time Pi host helper script to create `proxy-net`, migrate existing Podman named volumes to `/var/lib/homelab/*`, and copy `/opt/serve/.*` secrets to `/opt/homelab/.secrets/*`.
