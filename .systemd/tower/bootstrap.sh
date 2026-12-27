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

SYSTEMD_USER_DIR="${HOME}/.config/systemd/user"
mkdir -p "${SYSTEMD_USER_DIR}"

shopt -s nullglob
UNITS=("${SCRIPT_DIR}"/*.service "${SCRIPT_DIR}"/*.timer)
if [ "${#UNITS[@]}" -eq 0 ]; then
    echo "No .service or .timer files found in ${SCRIPT_DIR}" >&2
    exit 1
fi

for script in "${SCRIPT_DIR}"/*.sh; do
    chmod 0755 "${script}"
done

for unit in "${UNITS[@]}"; do
    name="$(basename "${unit}")"
    echo "==> Installing ${name} -> ${SYSTEMD_USER_DIR}/${name}"
    install -m 0644 "${unit}" "${SYSTEMD_USER_DIR}/${name}"
done

echo "==> Reloading systemd user daemon..."
systemctl --user daemon-reload
echo "==> Systemd user units updated."
