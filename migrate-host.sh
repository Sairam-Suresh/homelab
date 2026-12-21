#!/usr/bin/env bash
# One-time migration helper to run on the Raspberry Pi host.
# Migrates Podman named volumes -> /var/lib/homelab/*
# Copies /opt/serve/.* secrets  -> /opt/homelab/.secrets/*
# Creates /opt/homelab/<svc> directories and the shared proxy-net Podman network.
#
# Usage:
#   ./migrate-host.sh [--dry-run] [--volume-prefix=<prefix>]
#
# Example:
#   ./migrate-host.sh --dry-run
#   ./migrate-host.sh --volume-prefix=homelab_

set -euo pipefail

DRY_RUN=false
VOLUME_PREFIX=""

for arg in "$@"; do
    case "$arg" in
        --dry-run)
            DRY_RUN=true
            ;;
        --volume-prefix=*)
            VOLUME_PREFIX="${arg#*=}"
            ;;
        -h|--help)
            sed -n '2,14p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

run() {
    if [ "${DRY_RUN}" = "true" ]; then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

echo "==> Starting homelab host migration (dry-run=${DRY_RUN})"

# 1. Warn if legacy containers are still running (avoid copying live SQLite DBs)
if [ "${DRY_RUN}" = "false" ]; then
    RUNNING="$(podman ps --format '{{.Names}}' | grep -E 'voidauth|arkeep|stepca|adguard' || true)"
    if [ -n "${RUNNING}" ]; then
        echo "WARNING: The following stateful containers are currently running:"
        echo "${RUNNING}"
        echo "Stop the legacy stack first (e.g. 'cd /opt/serve/homelab && podman-compose down') to avoid SQLite DB corruption."
        read -r -p "Continue anyway? [y/N] " REPLY
        if [[ ! "${REPLY}" =~ ^[Yy]$ ]]; then
            echo "Aborted."
            exit 1
        fi
    fi
fi

# 2. Ensure systemd user lingering is enabled for detached deployments
echo "==> Ensuring systemd user lingering is enabled for ${USER}..."
if ! loginctl show-user "${USER}" -p Linger 2>/dev/null | grep -q 'Linger=yes'; then
    run sudo loginctl enable-linger "${USER}"
else
    echo "    Linger already enabled."
fi

# 3. Create shared external proxy-net
echo "==> Ensuring Podman network 'proxy-net' exists..."
if ! podman network exists proxy-net 2>/dev/null; then
    run podman network create proxy-net
else
    echo "    Network 'proxy-net' already exists."
fi

# 4. Create host directory structure
DATA_DIRS=(
    /var/lib/homelab/tailscale/state
    /var/lib/homelab/tailscale/run
    /var/lib/homelab/caddy/data
    /var/lib/homelab/caddy/config
    /var/lib/homelab/caddy/run
    /var/lib/homelab/stepca/certs
    /var/lib/homelab/adguardhome/work
    /var/lib/homelab/adguardhome/conf
    /var/lib/homelab/voidauth/db
    /var/lib/homelab/arkeep/data
    /var/lib/homelab/n8n
)

APP_DIRS=(
    /opt/homelab/core
    /opt/homelab/updater
    /opt/homelab/arkeep
    /opt/homelab/personalwebsiteadminpanel
    /opt/homelab/n8n
    /opt/homelab/.secrets/homelab
    /opt/homelab/.secrets/sparkplug
    /opt/homelab/.secrets/updater
    /opt/homelab/.secrets/arkeep
)

echo "==> Creating /var/lib/homelab and /opt/homelab directories..."
for base in /var/lib/homelab /opt/homelab; do
    if [ ! -d "${base}" ]; then
        run sudo mkdir -p "${base}"
        run sudo chown "${USER}:${USER}" "${base}"
    fi
done

for dir in "${DATA_DIRS[@]}" "${APP_DIRS[@]}"; do
    run mkdir -p "${dir}"
done

# 5. Export Podman named volumes into /var/lib/homelab/* preserving container UIDs/GIDs
declare -a VOLUME_MAP=(
    "tailscale_data:/var/lib/homelab/tailscale/state"
    "caddy_data:/var/lib/homelab/caddy/data"
    "caddy_config:/var/lib/homelab/caddy/config"
    "step_data:/var/lib/homelab/stepca"
    "adguard_work:/var/lib/homelab/adguardhome/work"
    "adguard_conf:/var/lib/homelab/adguardhome/conf"
    "voidauth_db:/var/lib/homelab/voidauth/db"
    "arkeep_data:/var/lib/homelab/arkeep/data"
)

resolve_volume_name() {
    local suffix="$1"
    if [ -n "${VOLUME_PREFIX}" ]; then
        if podman volume exists "${VOLUME_PREFIX}${suffix}" 2>/dev/null; then
            echo "${VOLUME_PREFIX}${suffix}"
            return 0
        fi
        return 1
    fi

    # Auto-detect matching volume by common prefixes or suffix match
    for candidate in "homelab_${suffix}" "control-plane_${suffix}" "clean_homelab_${suffix}" "${suffix}"; do
        if podman volume exists "${candidate}" 2>/dev/null; then
            echo "${candidate}"
            return 0
        fi
    done

    local match
    match="$(podman volume ls --format '{{.Name}}' | grep -E "(^|_)${suffix}$" | head -n 1 || true)"
    if [ -n "${match}" ]; then
        echo "${match}"
        return 0
    fi
    return 1
}

echo "==> Migrating Podman named volumes to /var/lib/homelab/*..."
for entry in "${VOLUME_MAP[@]}"; do
    suffix="${entry%%:*}"
    dest="${entry#*:}"

    if vol_name="$(resolve_volume_name "${suffix}")"; then
        echo "    Migrating volume '${vol_name}' -> '${dest}'"
        if [ "${DRY_RUN}" = "true" ]; then
            echo "    [dry-run] podman volume export ${vol_name} | podman unshare tar -xf - -C ${dest}"
        else
            podman volume export "${vol_name}" | podman unshare tar -xf - -C "${dest}"
        fi
    else
        echo "    Skipping '${suffix}': no matching Podman volume found."
    fi
done

# 6. Copy legacy secrets from /opt/serve/.* -> /opt/homelab/.secrets/* (non-destructive)
declare -a SECRET_MAP=(
    "/opt/serve/.homelab:/opt/homelab/.secrets/homelab"
    "/opt/serve/.sparkplug:/opt/homelab/.secrets/sparkplug"
    "/opt/serve/.homelab_updater:/opt/homelab/.secrets/updater"
    "/opt/serve/.arkeep:/opt/homelab/.secrets/arkeep"
)

echo "==> Copying secrets from /opt/serve/.* to /opt/homelab/.secrets/*..."
for entry in "${SECRET_MAP[@]}"; do
    src="${entry%%:*}"
    dest="${entry#*:}"
    if [ -d "${src}" ]; then
        echo "    Copying '${src}/.' -> '${dest}/'"
        run cp -a "${src}/." "${dest}/"
    else
        echo "    Skipping '${src}': directory not found."
    fi
done

echo ""
echo "========================================================================"
echo "Host data migration complete! Next manual steps:"
echo "========================================================================"
echo "1. Harden /opt/homelab/.secrets/updater/devices.yaml:"
echo "   - Point 'local' host to the Pi's static LAN IP (not 172.17.0.1 or Tailscale IP)."
echo "   - Populate /opt/homelab/.secrets/updater/known_hosts and enable strict host key checking."
echo "   - Restrict allowed target_dir paths to /opt/homelab/."
echo "2. Sync and start stacks (core -> updater -> arkeep -> personalwebsiteadminpanel):"
echo "   - Initial bootstrap can be run via each stack's /opt/homelab/<svc>/bootstrap.sh"
echo "3. In Tailscale Admin Console:"
echo "   - Approve subnet route 172.28.0.0/24 advertised by 'homelab'."
echo "   - Set Global Nameserver to 172.28.0.52 (AdGuard Home on core-internal)."
echo "4. In AdGuard Home (https://dns.lab.internal):"
echo "   - Add upstream DNS rules: [/lab.internal/]172.28.0.53:53 and [/n8n.sairamsuresh.is-a.dev/]172.28.0.53:53"
echo "   - Remove old *.service.internal / *.lan rewrites now managed by CoreDNS under .lab.internal."
echo "5. Update existing Step-CA & OIDC references for the .lab.internal domain:"
echo "   - Add \"stepca.lab.internal\" to dnsNames in /var/lib/homelab/stepca/config/ca.json (then restart homelab-stepca)."
echo "   - Update GitHub Actions secret HOMELAB_UPDATER_URL to https://updater.lab.internal/api/v1/deploy."
echo "   - Update VoidAuth OIDC client redirect URIs (e.g. coder.lab.internal, arkeep.lab.internal) and SparkPlug config if referencing older domains."
echo "6. Install ~/.config/systemd/user/homelab@.service from /opt/homelab/core/systemd/"
echo "   and enable: systemctl --user enable homelab@core homelab@updater homelab@arkeep homelab@personalwebsiteadminpanel"
echo "========================================================================"
