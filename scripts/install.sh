#!/bin/bash
# =============================================================================
# install.sh - Installs Zabbix FreeSWITCH / FusionPBX monitoring UserParameters
#
# Usage:
#   sudo bash scripts/install.sh
#   sudo bash scripts/install.sh --fs-cli /usr/local/freeswitch/bin/fs_cli
#   sudo bash scripts/install.sh --restart
#
# Environment variables (for Ansible/automation):
#   FS_CLI=/path/to/fs_cli
#   RESTART_AGENT=1
#
# The fs_cli path given by flag/env is written to /etc/zabbix/freeswitch_monitor.conf.
# Otherwise an existing working value is kept, or it is auto-detected.
# Safe to re-run: it is also the upgrade path.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Overridable for testing.
ZABBIX_ETC="${ZABBIX_ETC:-/etc/zabbix}"

MONITOR_CONF="${ZABBIX_ETC}/freeswitch_monitor.conf"
ZABBIX_SCRIPT_DIR="${ZABBIX_ETC}/scripts"
METRIC_SCRIPT="${ZABBIX_SCRIPT_DIR}/freeswitch_metric.sh"

# --- Defaults, overridable via env or flags ---
FS_CLI_REQUESTED="${FS_CLI:-}"
RESTART_AGENT="${RESTART_AGENT:-0}"

usage() {
    echo "Usage: sudo bash scripts/install.sh [--fs-cli PATH] [--restart]"
}

need_value() {
    if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
        echo "ERROR: $1 needs a value"
        usage
        exit 1
    fi
}

# --- Parse flags ---
while [[ $# -gt 0 ]]; do
    case "$1" in
        --fs-cli)
            need_value "$@"
            FS_CLI_REQUESTED="$2"
            shift 2
            ;;
        --restart)
            RESTART_AGENT=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

echo "=== FreeSWITCH / FusionPBX Zabbix Monitor - Installer ==="

# --- Must be root ---
if [[ ${EUID} -ne 0 ]]; then
    echo "ERROR: Run as root, for example:"
    echo "  sudo bash scripts/install.sh"
    exit 1
fi

# --- Validate repo files ---
for f in scripts/freeswitch_metric.sh conf/userparameter_freeswitch.conf conf/freeswitch_monitor.conf.example; do
    if [[ ! -f "${REPO_DIR}/${f}" ]]; then
        echo "ERROR: Missing ${REPO_DIR}/${f}"
        exit 1
    fi
done

# --- Detect Zabbix agent config ---
if [[ -f "${ZABBIX_ETC}/zabbix_agent2.conf" ]]; then
    ZABBIX_MAIN_CONF="${ZABBIX_ETC}/zabbix_agent2.conf"
    AGENT_BIN="zabbix_agent2"
    AGENT_SERVICE="zabbix-agent2"
elif [[ -f "${ZABBIX_ETC}/zabbix_agentd.conf" ]]; then
    ZABBIX_MAIN_CONF="${ZABBIX_ETC}/zabbix_agentd.conf"
    AGENT_BIN="zabbix_agentd"
    AGENT_SERVICE="zabbix-agent"
else
    echo "ERROR: Could not find a Zabbix agent config in ${ZABBIX_ETC}/"
    exit 1
fi

echo "Agent config: ${ZABBIX_MAIN_CONF}"

# --- Detect Include directory from Zabbix config ---
# Use the first uncommented Include= that is not the agent 2 plugins.d include.
# Relative paths are resolved against the agent config's directory.
INCLUDE_RAW=""
while IFS= read -r inc; do
    [[ -z "${inc}" || "${inc}" == *plugins.d* ]] && continue
    INCLUDE_RAW="${inc}"
    break
done < <(awk -F= '
    /^[[:space:]]*Include[[:space:]]*=/ {
        v = substr($0, index($0, "=") + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
        print v
    }
' "${ZABBIX_MAIN_CONF}")

if [[ -z "${INCLUDE_RAW}" ]]; then
    echo "ERROR: Could not find an uncommented Include= line in ${ZABBIX_MAIN_CONF}"
    exit 1
fi

if [[ "${INCLUDE_RAW}" != /* ]]; then
    INCLUDE_RAW="$(dirname "${ZABBIX_MAIN_CONF}")/${INCLUDE_RAW#./}"
fi

case "${INCLUDE_RAW}" in
    *\**|*.conf) ZABBIX_CONF_DIR="$(dirname "${INCLUDE_RAW}")" ;;
    *)           ZABBIX_CONF_DIR="${INCLUDE_RAW%/}" ;;
esac

if [[ ! -d "${ZABBIX_CONF_DIR}" ]]; then
    echo "ERROR: Include directory does not exist: ${ZABBIX_CONF_DIR}"
    exit 1
fi

echo "Include dir:  ${ZABBIX_CONF_DIR}"

# --- Detect Zabbix agent runtime user ---
ZABBIX_USER=""
if command -v systemctl >/dev/null 2>&1; then
    ZABBIX_USER="$(systemctl show -p User --value "${AGENT_SERVICE}" 2>/dev/null || true)"
fi
ZABBIX_USER="${ZABBIX_USER:-zabbix}"

if ! id "${ZABBIX_USER}" >/dev/null 2>&1; then
    echo "ERROR: Zabbix agent user '${ZABBIX_USER}' does not exist"
    exit 1
fi
ZABBIX_GROUP="$(id -gn "${ZABBIX_USER}")"
echo "Agent user:   ${ZABBIX_USER} (group ${ZABBIX_GROUP})"

run_as_agent() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "${ZABBIX_USER}" -- "$@"
    else
        sudo -n -u "${ZABBIX_USER}" -- "$@"
    fi
}

# --- Config helpers ---
# Read KEY from the existing monitor config (empty if absent).
conf_get() {
    [[ -f "${MONITOR_CONF}" ]] || return 0
    # shellcheck disable=SC1090
    ( . "${MONITOR_CONF}" >/dev/null 2>&1; printf '%s' "${!1-}" )
}

conf_has() {
    [[ -f "${MONITOR_CONF}" ]] && grep -q "^[[:space:]]*$1=" "${MONITOR_CONF}"
}

# Set KEY="VALUE" in the monitor config, replacing an existing line.
conf_set() {
    local key="$1" value="$2" tmp
    tmp="$(mktemp)"
    awk -v key="${key}" -v line="${key}=\"${value}\"" '
        $0 ~ "^[[:space:]]*" key "=" {
            if (!done) print line
            done = 1
            next
        }
        { print }
        END { if (!done) print line }
    ' "${MONITOR_CONF}" > "${tmp}"
    cat "${tmp}" > "${MONITOR_CONF}"
    rm -f "${tmp}"
}

conf_default() {
    conf_has "$1" || printf '%s=%s\n' "$1" "$2" >> "${MONITOR_CONF}"
}

# resolve_path NAME REQUESTED CURRENT CANDIDATES...
# Explicit request wins; else keep a working current value; else first
# executable candidate (command names are looked up in PATH).
resolve_path() {
    local name="$1" requested="$2" current="$3" c p fallback=""
    shift 3

    if [[ -n "${requested}" ]]; then
        printf '%s' "${requested}"
        return
    fi
    if [[ -n "${current}" && -x "${current}" ]]; then
        printf '%s' "${current}"
        return
    fi
    for c in "$@"; do
        if [[ "${c}" == /* ]]; then
            p="${c}"
            fallback="${fallback:-${c}}"
        else
            p="$(command -v "${c}" 2>/dev/null || true)"
        fi
        if [[ -n "${p}" && -x "${p}" ]]; then
            printf '%s' "${p}"
            return
        fi
    done
    # Nothing found: keep what we had, or the first standard location.
    printf '%s' "${current:-${fallback}}"
    echo "WARNING: could not find ${name}; set it in ${MONITOR_CONF}" >&2
}

# --- Install metric script ---
echo ""
echo "Installing metric script to ${ZABBIX_SCRIPT_DIR}/..."
mkdir -p "${ZABBIX_SCRIPT_DIR}"
chown root:root "${ZABBIX_SCRIPT_DIR}"
chmod 755 "${ZABBIX_SCRIPT_DIR}"

install -o root -g "${ZABBIX_GROUP}" -m 750 "${REPO_DIR}/scripts/freeswitch_metric.sh" "${METRIC_SCRIPT}"

# --- Install / update monitor config ---
if [[ ! -f "${MONITOR_CONF}" ]]; then
    echo "Creating ${MONITOR_CONF}..."
    cp "${REPO_DIR}/conf/freeswitch_monitor.conf.example" "${MONITOR_CONF}"
    # The example's paths are placeholders: detect real ones below.
    CURRENT_FS_CLI=""
else
    echo "Updating existing ${MONITOR_CONF} (your settings are kept)..."
    CURRENT_FS_CLI="$(conf_get FS_CLI)"
fi

FS_CLI="$(resolve_path fs_cli "${FS_CLI_REQUESTED}" "${CURRENT_FS_CLI}" \
    fs_cli /usr/bin/fs_cli /usr/local/freeswitch/bin/fs_cli)"

conf_set FS_CLI "${FS_CLI}"

# Add settings introduced in newer versions without touching existing ones.
conf_default FS_TIMEOUT 5
conf_default FS_CLI_ARGS '""'

chown root:"${ZABBIX_GROUP}" "${MONITOR_CONF}"
chmod 640 "${MONITOR_CONF}"

if [[ -x "${FS_CLI}" ]]; then
    echo "fs_cli:       ${FS_CLI}"
else
    echo "WARNING: fs_cli not found or not executable at: ${FS_CLI}"
    echo "         Re-run with --fs-cli PATH or edit ${MONITOR_CONF}"
fi

# --- Install UserParameter config ---
echo "Installing UserParameter config to ${ZABBIX_CONF_DIR}/..."
install -o root -g root -m 644 "${REPO_DIR}/conf/userparameter_freeswitch.conf" \
    "${ZABBIX_CONF_DIR}/userparameter_freeswitch.conf"

# --- Smoke tests as the agent user ---
echo ""
echo "Running metric smoke tests as ${ZABBIX_USER}..."

FAILED=0
check() {
    local metric="$1" pattern="$2" result
    result="$(run_as_agent "${METRIC_SCRIPT}" "${metric}" 2>&1 || true)"
    if [[ "${result}" =~ ${pattern} ]]; then
        printf '  %-34s OK   %s\n' "${metric}" "$(head -c 70 <<< "${result}")"
    else
        printf '  %-34s FAIL %s\n' "${metric}" "$(head -c 160 <<< "${result}")"
        FAILED=$((FAILED + 1))
    fi
}

check ready             '^1$'
check status_json       '"status":"success"'
check counts_json       '^\{"calls":[0-9]+'
check gateways_json     '^\{"total":[0-9]+'
check uptime            '^[0-9]+$'

if [[ ${FAILED} -gt 0 ]]; then
    echo ""
    echo "WARNING: ${FAILED} check(s) failed. Common causes:"
    echo "  - Wrong fs_cli path: re-run with --fs-cli PATH"
    echo "  - Event socket password changed from the default: create /etc/fs_cli.conf"
    echo "    readable by ${ZABBIX_USER} (see README, 'Event socket password')"
    echo "  - FreeSWITCH not running"
fi

# --- Restart agent ---
echo ""
if [[ "${RESTART_AGENT}" == "1" ]]; then
    echo "Restarting ${AGENT_SERVICE}..."
    systemctl restart "${AGENT_SERVICE}"
    echo "Agent restarted."
else
    echo "Skipping agent restart. Restart manually with:"
    echo "  systemctl restart ${AGENT_SERVICE}"
fi

echo ""
echo "=== Installation complete ==="
echo ""
echo "Next steps:"
echo "  1. Import/update templates/freeswitch_template.yaml in Zabbix (7.0 or newer)"
echo "  2. Link it to your FreeSWITCH/FusionPBX hosts"
echo "  3. Restart the Zabbix agent if not already restarted"
echo ""
if command -v "${AGENT_BIN}" >/dev/null 2>&1; then
    echo "Useful tests:"
    echo "  ${AGENT_BIN} -t freeswitch.status.ready"
    echo "  ${AGENT_BIN} -t freeswitch.status.json"
    echo "  ${AGENT_BIN} -t freeswitch.gateways.json"
fi
