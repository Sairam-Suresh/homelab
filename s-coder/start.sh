#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if podman compose --help &>/dev/null; then
	COMPOSE=(podman compose)
elif command -v podman-compose >/dev/null 2>&1; then
	COMPOSE=(podman-compose)
else
	echo "Error: neither 'podman compose' nor 'podman-compose' found in PATH" >&2
	exit 1
fi

"${COMPOSE[@]}" down --remove-orphans || true
"${COMPOSE[@]}" up -d --build
