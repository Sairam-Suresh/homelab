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
- `coder/`: Coder development environment and PostgreSQL database targeting `tower` (`/home/ss_services/homelab/coder`).
- `.systemd/`: Host-level `systemd --user` template units grouped by host (`.systemd/pi/` → `/opt/homelab/.systemd`, `.systemd/tower/` → `/home/ss_services/homelab/.systemd`), auto-installed into `~/.config/systemd/user/` and daemon-reloaded via `homelab-update-service` without restarting stacks.
- `migrate-host.sh`: One-time Pi host helper script to create `proxy-net`, migrate existing Podman named volumes to `/var/lib/homelab/*`, and copy `/opt/serve/.*` secrets to `/opt/homelab/.secrets/*`.

## Pi Host Setup

### Enable Memory Stats for Rootless Podman (Cgroups v2)

Raspberry Pi OS disables the kernel `memory` cgroup controller by default, which causes `podman stats` and Cockpit to report `0 B / 0%` memory usage.

1. Edit `/boot/firmware/cmdline.txt` (`sudo nano /boot/firmware/cmdline.txt`) and append the following to the **end of the existing single line** (space-separated, no newline):
   ```text
   cgroup_enable=cpuset cgroup_enable=memory cgroup_memory=1
   ```
2. Delegate cgroup controllers to rootless Podman user sessions:
   ```bash
   sudo mkdir -p /etc/systemd/system/user@.service.d
   sudo tee /etc/systemd/system/user@.service.d/delegate.conf << 'EOF'
   [Service]
   Delegate=cpu cpuset io memory pids
   EOF
   ```
3. Reboot (`sudo reboot`) and verify `memory` is listed:
   ```bash
   cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/cgroup.controllers
   ```

### Auto-Start Homelab Stacks on Boot (`systemd --user`)

Template units live under `.systemd/` grouped by host ([.systemd/pi/homelab@.service](.systemd/pi/homelab@.service) and [.systemd/tower/homelab@.service](.systemd/tower/homelab@.service)). Each host folder has its own `deploy.yaml` and `bootstrap.sh`, so pushes install updated `.service` files into `~/.config/systemd/user/` and run `systemctl --user daemon-reload` without restarting any container stacks.

Enable lingering and the unit instances once per host:

```bash
# On the Pi:
sudo loginctl enable-linger "$USER"
systemctl --user enable homelab@core homelab@updater homelab@personalwebsiteadminpanel homelab@n8n
```

```bash
# On tower as ss_services:
sudo loginctl enable-linger ss_services
systemctl --user enable homelab@coder
systemctl --user enable --now sparkplug-agy-hold.timer
```

- `loginctl enable-linger "$USER"` allows your rootless user systemd manager (and Podman stacks) to start at boot without an interactive login.
- Use `enable --now` instead of `enable` if the stacks aren't already running, or `sudo reboot` to test full boot startup.
- Check status after reboot with `systemctl --user status homelab@core homelab@updater homelab@personalwebsiteadminpanel homelab@n8n`.

### SparkPlug Hold Leases (`tower`)

[.systemd/tower/sparkplug-agy-hold.timer](.systemd/tower/sparkplug-agy-hold.timer) periodically runs [.systemd/tower/sparkplug-agy-hold.sh](.systemd/tower/sparkplug-agy-hold.sh) to manage SparkPlug hold leases for active Coder workspaces. Set `SPARKPLUG_URL` (and any optional overrides referenced in the script) in `tower`'s environment file, and ensure `tower` is permitted by SparkPlug's keep-alive policy.

### Fix Rootless Podman External DNS (`aardvark-dns` + IPv6 Link-Local)

If NetworkManager adds a link-local IPv6 DNS server with an interface scope (e.g. `fe80::...%eth0`) to the host's `/etc/resolv.conf`, rootless Podman's `aardvark-dns` can hang and time out on external DNS lookups across containers (since `%eth0` does not exist inside the rootless network namespace).

1. Disable automatic IPv6 DNS injection on the active NetworkManager connection so `/etc/resolv.conf` contains clean IPv4 nameservers only:
   ```bash
   nmcli -t -f NAME,DEVICE con show --active
   sudo nmcli con mod "<CONNECTION_NAME>" ipv6.ignore-auto-dns yes
   sudo nmcli con up "<CONNECTION_NAME>"
   cat /etc/resolv.conf # confirm fe80::...%eth0 is removed
   ```
2. Reload `aardvark-dns` and verify container external DNS resolution:
   ```bash
   kill -HUP "$(pgrep -u "$USER" aardvark-dns)" 2>/dev/null || true
   podman exec homelab-caddy nslookup github.com 172.28.0.1
   podman exec homelab-updater getent hosts github.com
   ```

> **Note:** Do **not** set `[containers] dns_servers` globally in `~/.config/containers/containers.conf`. Podman prepends global `dns_servers` *before* per-container `dns:` entries (`172.28.0.52` on `homelab-stepca` and `homelab-socks-proxy`), causing `aardvark-dns` to hit external DNS first, get `NXDOMAIN` for `*.lab.internal`, and never fall through to AdGuard Home. Leaving `dns_servers` unset lets containers without `dns:` inherit the clean IPv4 `/etc/resolv.conf` while keeping `172.28.0.52` exclusive for `stepca` and `socks-proxy`.
