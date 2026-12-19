#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin:${PATH:-}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

if podman compose --help &>/dev/null; then
    COMPOSE=(podman compose)
elif command -v podman-compose &>/dev/null; then
    COMPOSE=(podman-compose)
else
    echo "Error: neither 'podman compose' nor 'podman-compose' found in PATH" >&2
    exit 1
fi

if ! podman network exists proxy-net 2>/dev/null; then
    echo "==> Creating shared proxy-net network..."
    podman network create proxy-net
fi

N8N_DATA_DIR="/var/lib/homelab/n8n"
if [ ! -d "${N8N_DATA_DIR}" ]; then
    echo "==> Creating persistent data directory ${N8N_DATA_DIR}..."
    mkdir -p "${N8N_DATA_DIR}"
fi

# Ensure container UID/GID 1000 ('node' user inside n8n) owns the data directory in rootless Podman
if [ "$(podman unshare stat -c '%u:%g' "${N8N_DATA_DIR}")" != "1000:1000" ]; then
    echo "==> Setting rootless Podman ownership (1000:1000) on ${N8N_DATA_DIR}..."
    podman unshare chown -R 1000:1000 "${N8N_DATA_DIR}"
fi

echo "==> Applying n8n stack..."
"${COMPOSE[@]}" up -d --remove-orphans
echo "==> n8n stack deployment complete."
