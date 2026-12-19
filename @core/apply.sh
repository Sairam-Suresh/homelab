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

# Ensure shared external proxy network exists before starting stacks
if ! podman network exists proxy-net 2>/dev/null; then
    echo "==> Creating shared proxy-net network..."
    podman network create proxy-net
fi

CADDY_CONTAINER="homelab-caddy"
CADDY_RUNNING=false
if [ "$(podman container inspect -f '{{.State.Running}}' "${CADDY_CONTAINER}" 2>/dev/null || true)" = "true" ]; then
    CADDY_RUNNING=true
fi

# 1. Validate Caddyfile before touching live ingress
if [ "${CADDY_RUNNING}" = "true" ]; then
    echo "==> Validating Caddyfile inside ${CADDY_CONTAINER}..."
    podman exec "${CADDY_CONTAINER}" caddy validate --config /etc/caddy/Caddyfile
fi

# 2. Apply Compose changes (no-op for unchanged containers)
echo "==> Applying core stack..."
"${COMPOSE[@]}" up -d --remove-orphans

# 3. Zero-downtime Caddy reload (CoreDNS reloads automatically via plugin)
if [ "$(podman container inspect -f '{{.State.Running}}' "${CADDY_CONTAINER}" 2>/dev/null || true)" = "true" ]; then
    echo "==> Reloading Caddy configuration..."
    podman exec "${CADDY_CONTAINER}" caddy reload --config /etc/caddy/Caddyfile
fi

# 4. Reclaim SD card space by removing old unused images after version bumps
echo "==> Pruning unused container images..."
podman image prune -a -f || true

echo "==> Core stack deployment complete."
