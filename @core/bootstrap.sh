#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# Setup rootless systemd user environment if missing in non-interactive SSH
USER_ID="$(id -u)"
if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/${USER_ID}" ]; then
    export XDG_RUNTIME_DIR="/run/user/${USER_ID}"
fi
if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "${XDG_RUNTIME_DIR}/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"
fi
export PATH="/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin:${PATH:-}"

chmod +x "${SCRIPT_DIR}/apply.sh"

# Run apply.sh inside a transient systemd --user unit so mid-deploy disconnects
# (e.g. Caddy or Tailscale restarting) cannot terminate the deployment partway through.
systemd-run --user --wait --pipe --collect \
    --property=KillMode=process \
    --unit="homelab-deploy-core-$(date +%s)" \
    /usr/bin/flock -n /tmp/homelab-deploy-core.lock \
    "${SCRIPT_DIR}/apply.sh"
