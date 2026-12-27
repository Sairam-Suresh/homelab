#!/usr/bin/env bash
set -euo pipefail

# Sync active Antigravity CLI workspace markers on tower to SparkPlug TTL hold leases.
# Workspaces are firewalled from the LAN and write local marker files under AGY_MARKER_DIR;
# this host-side script inspects running workspace containers via Podman and manages
# per-workspace leases on SparkPlug (POST /hold/{host_id} and DELETE /hold/{host_id}/{lease_id}).

SPARKPLUG_URL="${SPARKPLUG_URL:-}"
SPARKPLUG_HOST_ID="${SPARKPLUG_HOST_ID:-coder}"
SPARKPLUG_HOLD_TTL_SECONDS="${SPARKPLUG_HOLD_TTL_SECONDS:-300}"
SPARKPLUG_KEEP_ALIVE_USER="${SPARKPLUG_KEEP_ALIVE_USER:-}"
SPARKPLUG_CA_CERT="${SPARKPLUG_CA_CERT:-}"
SPARKPLUG_LEASE_PREFIX="${SPARKPLUG_LEASE_PREFIX:-agy-}"
WORKSPACE_PODMAN_SOCK="${WORKSPACE_PODMAN_SOCK:-unix:///run/ss-podman-workspaces/podman.sock}"
WORKSPACE_NAME_PREFIX="${WORKSPACE_NAME_PREFIX:-coder-}"
AGY_MARKER_DIR="${AGY_MARKER_DIR:-/tmp/agy-active}"
AGY_MARKER_MAX_AGE_MINUTES="${AGY_MARKER_MAX_AGE_MINUTES:-30}"

log() {
    printf '[sparkplug-agy-hold] %s\n' "$*"
}

warn() {
    printf '[sparkplug-agy-hold] WARN: %s\n' "$*" >&2
}

if [ -z "${SPARKPLUG_URL}" ]; then
    warn "SPARKPLUG_URL is not set; skipping hold lease sync."
    exit 0
fi

# Strip trailing slash from SPARKPLUG_URL
SPARKPLUG_URL="${SPARKPLUG_URL%/}"

if [[ "${WORKSPACE_PODMAN_SOCK}" == unix://* ]]; then
    sock_path="${WORKSPACE_PODMAN_SOCK#unix://}"
    if [ ! -S "${sock_path}" ]; then
        warn "Workspace Podman socket not found at ${sock_path}; skipping."
        exit 0
    fi
fi

if ! command -v curl >/dev/null 2>&1; then
    warn "curl not found in PATH; skipping."
    exit 1
fi

if ! command -v podman >/dev/null 2>&1; then
    warn "podman not found in PATH; skipping."
    exit 1
fi

JSON_TOOL=""
if command -v jq >/dev/null 2>&1; then
    JSON_TOOL="jq"
elif command -v python3 >/dev/null 2>&1; then
    JSON_TOOL="python3"
else
    warn "Neither jq nor python3 found in PATH; cannot parse SparkPlug JSON responses."
    exit 1
fi

CURL_COMMON_ARGS=(--silent --show-error --fail --connect-timeout 5 --max-time 10)
if [ -n "${SPARKPLUG_CA_CERT}" ]; then
    CURL_COMMON_ARGS+=(--cacert "${SPARKPLUG_CA_CERT}")
fi

url_encode() {
    local value="$1"
    if [ "${JSON_TOOL}" = "jq" ]; then
        jq -rn --arg v "${value}" '$v | @uri'
    else
        python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${value}"
    fi
}

build_hold_payload() {
    local lease_id="$1"
    local ttl="$2"
    local reason="$3"
    if [ "${JSON_TOOL}" = "jq" ]; then
        jq -cn \
            --arg lease_id "${lease_id}" \
            --argjson duration_seconds "${ttl}" \
            --arg reason "${reason}" \
            '{lease_id: $lease_id, duration_seconds: $duration_seconds, reason: $reason, wake: false}'
    else
        python3 -c 'import json, sys; print(json.dumps({"lease_id": sys.argv[1], "duration_seconds": float(sys.argv[2]), "reason": sys.argv[3], "wake": False}))' \
            "${lease_id}" "${ttl}" "${reason}"
    fi
}

extract_prefixed_leases() {
    local prefix="$1"
    if [ "${JSON_TOOL}" = "jq" ]; then
        jq -r --arg prefix "${prefix}" '.leases[]?.lease_id // empty | select(startswith($prefix))'
    else
        python3 -c '
import json, sys
prefix = sys.argv[1]
data = json.load(sys.stdin)
for lease in data.get("leases", []):
    lid = lease.get("lease_id", "")
    if isinstance(lid, str) and lid.startswith(prefix):
        print(lid)
' "${prefix}"
    fi
}

USER_QUERY=""
if [ -n "${SPARKPLUG_KEEP_ALIVE_USER}" ]; then
    USER_QUERY="?user=$(url_encode "${SPARKPLUG_KEEP_ALIVE_USER}")"
fi

# 1. Discover running Coder workspace containers.
# If podman ps fails, exit without releasing existing leases so TTLs remain intact.
if ! CONTAINERS="$(CONTAINER_HOST="${WORKSPACE_PODMAN_SOCK}" podman ps \
    --filter "name=^${WORKSPACE_NAME_PREFIX}" \
    --format '{{.Names}}' 2>&1)"; then
    warn "Failed to list workspace containers via ${WORKSPACE_PODMAN_SOCK}: ${CONTAINERS}"
    exit 0
fi

declare -A ACTIVE_LEASES=()
PODMAN_EXEC_ERRORS=0

while IFS= read -r container; do
    [ -z "${container}" ] && continue

    # Check for any regular marker file modified within AGY_MARKER_MAX_AGE_MINUTES
    rc=0
    CONTAINER_HOST="${WORKSPACE_PODMAN_SOCK}" podman exec "${container}" \
        sh -c 'test -d "$1" && find "$1" -maxdepth 1 -type f -mmin "-$2" 2>/dev/null | grep -q .' \
        _ "${AGY_MARKER_DIR}" "${AGY_MARKER_MAX_AGE_MINUTES}" >/dev/null 2>&1 || rc=$?

    if [ "${rc}" -eq 0 ]; then
        lease_id="${SPARKPLUG_LEASE_PREFIX}${container}"
        lease_id="${lease_id:0:128}"
        ACTIVE_LEASES["${lease_id}"]=1

        payload="$(build_hold_payload \
            "${lease_id}" \
            "${SPARKPLUG_HOLD_TTL_SECONDS}" \
            "Antigravity CLI agent active in ${container}")"

        if curl "${CURL_COMMON_ARGS[@]}" \
            -X POST "${SPARKPLUG_URL}/hold/${SPARKPLUG_HOST_ID}${USER_QUERY}" \
            -H "Content-Type: application/json" \
            -d "${payload}" >/dev/null; then
            log "Held lease '${lease_id}' (${SPARKPLUG_HOLD_TTL_SECONDS}s) for active workspace '${container}'."
        else
            warn "Failed to acquire/renew hold lease '${lease_id}' on ${SPARKPLUG_URL}."
        fi
    elif [ "${rc}" -ne 1 ]; then
        # rc=1 simply means directory missing or no fresh marker files;
        # other non-zero exit codes indicate a podman exec error.
        PODMAN_EXEC_ERRORS=$((PODMAN_EXEC_ERRORS + 1))
        warn "podman exec failed for container '${container}' (exit ${rc}); preserving existing leases."
    fi
done <<< "${CONTAINERS}"

# If any container inspection errored unexpectedly, skip releasing leases this cycle
# to avoid prematurely releasing a lease for a workspace we couldn't inspect.
if [ "${PODMAN_EXEC_ERRORS}" -gt 0 ]; then
    exit 0
fi

# 2. Release any existing leases with our prefix that are no longer active.
if ! HOLD_RESPONSE="$(curl "${CURL_COMMON_ARGS[@]}" \
    -X GET "${SPARKPLUG_URL}/hold/${SPARKPLUG_HOST_ID}")"; then
    warn "Failed to query active holds from ${SPARKPLUG_URL}/hold/${SPARKPLUG_HOST_ID}."
    exit 0
fi

EXISTING_LEASES="$(printf '%s' "${HOLD_RESPONSE}" | extract_prefixed_leases "${SPARKPLUG_LEASE_PREFIX}" || true)"

while IFS= read -r lease_id; do
    [ -z "${lease_id}" ] && continue
    if [ -z "${ACTIVE_LEASES["${lease_id}"]+x}" ]; then
        encoded_lease_id="$(url_encode "${lease_id}")"
        if curl "${CURL_COMMON_ARGS[@]}" \
            -X DELETE "${SPARKPLUG_URL}/hold/${SPARKPLUG_HOST_ID}/${encoded_lease_id}${USER_QUERY}" >/dev/null; then
            log "Released inactive lease '${lease_id}'."
        else
            warn "Failed to release lease '${lease_id}' on ${SPARKPLUG_URL}."
        fi
    fi
done <<< "${EXISTING_LEASES}"
