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

echo "==> Applying personalwebsiteadminpanel stack..."
"${COMPOSE[@]}" up -d --remove-orphans
echo "==> personalwebsiteadminpanel stack deployment complete."
