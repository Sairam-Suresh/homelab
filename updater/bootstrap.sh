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

UNIT_NAME="homelab-deploy-updater-$(date +%s)"

# Detached (no --wait) so homelab-updater can return HTTP 200 cleanly to GitHub Actions
# before systemd-run recreates the updater container.
systemd-run --user --collect \
    --property=KillMode=process \
    --unit="${UNIT_NAME}" \
    /usr/bin/flock -n /tmp/homelab-deploy-updater.lock \
    "${SCRIPT_DIR}/apply.sh"

echo "==> Scheduled detached updater deployment unit: ${UNIT_NAME}"
echo "==> Inspect logs with: journalctl --user -u ${UNIT_NAME}"
