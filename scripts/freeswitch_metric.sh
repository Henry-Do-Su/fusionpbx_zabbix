#!/bin/bash
# =============================================================================
# freeswitch_metric.sh - Collects FreeSWITCH / FusionPBX metrics for Zabbix
# Place in: /etc/zabbix/scripts/freeswitch_metric.sh
#
# The Zabbix template polls a small number of "master" metrics that return
# JSON (status_json, counts_json, gateways_json) and derives every other item
# from them with dependent items. That keeps it to a handful of fs_cli runs
# per poll and means all values in one poll come from the same instant.
#
# Failure handling: if FreeSWITCH cannot be queried, metrics print
# "ZBX_NOTSUPPORTED: <reason>" and exit non-zero, so Zabbix shows the item as
# unsupported with the reason instead of recording a misleading 0.
# The one exception is "ready", which must return 0 so the DOWN trigger fires.
# =============================================================================

set -uo pipefail

CONFIG_FILE="${FREESWITCH_MONITOR_CONF:-/etc/zabbix/freeswitch_monitor.conf}"

if [[ -f "${CONFIG_FILE}" ]]; then
    # shellcheck source=/dev/null
    . "${CONFIG_FILE}"
fi

# --- FreeSWITCH defaults ---
FS_CLI="${FS_CLI:-/usr/bin/fs_cli}"
FS_TIMEOUT="${FS_TIMEOUT:-5}"
# Extra fs_cli arguments, e.g. "-H 127.0.0.1 -P 8021". Put the ESL password in
# /etc/fs_cli.conf rather than here: arguments are visible in `ps`.
FS_CLI_ARGS="${FS_CLI_ARGS:-}"

FS_STATUS_CMD='json {"command":"status","data":""}'

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

unsupported() {
    printf 'ZBX_NOTSUPPORTED: %s\n' "$*"
    exit 1
}

# fs_api CMD - run an API command through fs_cli.
# On success sets FS_OUT and returns 0. On failure sets FS_ERR and returns 1.
FS_OUT=""
FS_ERR=""
fs_api() {
    local -a extra=()
    local rc=0

    FS_OUT=""
    FS_ERR=""

    if [[ ! -x "${FS_CLI}" ]]; then
        FS_ERR="fs_cli not found or not executable at ${FS_CLI} (set FS_CLI in ${CONFIG_FILE})"
        return 1
    fi

    if [[ -n "${FS_CLI_ARGS}" ]]; then
        read -r -a extra <<< "${FS_CLI_ARGS}"
    fi

    FS_OUT=$(timeout "${FS_TIMEOUT}" "${FS_CLI}" "${extra[@]}" -x "$1" 2>&1) || rc=$?

    if [[ ${rc} -eq 124 ]]; then
        FS_ERR="fs_cli timed out after ${FS_TIMEOUT}s running '$1'"
        return 1
    fi

    if [[ ${rc} -ne 0 || -z "${FS_OUT//[[:space:]]/}" || "${FS_OUT}" == *"Error Connecting"* ]]; then
        FS_ERR="fs_cli could not query FreeSWITCH (exit ${rc}); check the event socket and /etc/fs_cli.conf password"
        return 1
    fi

    if [[ "${FS_OUT}" == -ERR* || "${FS_OUT}" == -USAGE* ]]; then
        FS_ERR="FreeSWITCH rejected '$1': $(head -n 1 <<< "${FS_OUT}")"
        return 1
    fi

    return 0
}

# Run fs_api or bail out as unsupported.
fs_api_or_die() {
    fs_api "$1" || unsupported "${FS_ERR}"
}

# Parse the "N total." line that `show ... count` and `show channels like`
# print. Only that line is read, so row data can never be mistaken for it.
total_line() {
    awk '
        /^[0-9]+ total\.$/ { n = $1; found = 1 }
        END { if (found) print n; else exit 1 }
    ' <<< "${1:-}"
}

fs_count() {
    local n
    fs_api_or_die "$1"
    n=$(total_line "${FS_OUT}") || unsupported "unexpected output from '$1'"
    printf '%s\n' "${n}"
}

fs_status_json() {
    fs_api_or_die "${FS_STATUS_CMD}"
    if [[ "${FS_OUT}" != *'"status":"success"'* ]]; then
        unsupported "unexpected reply to json status: $(head -c 200 <<< "${FS_OUT}")"
    fi
}

# Read a numeric field from a named object in the compact status JSON,
# e.g. json_field "count" "active" -> sessions.count.active.
json_field() {
    local obj="$1" field="$2"
    sed -n "s/.*\"${obj}\":{\([^}]*\)}.*/\1/p" <<< "${FS_OUT}" \
        | tr ',' '\n' \
        | sed -n "s/^\"${field}\":\([-0-9.]*\)$/\1/p" \
        | head -n 1
}

# Convert `sofia xmlstatus gateway` into
# {"total":N,"failed":N,"data":[{"name":...,"ok":1,...},...]}
gateways_to_json() {
    awk '
        function esc(s) {
            gsub(/\\/, "\\\\", s)
            gsub(/"/, "\\\"", s)
            gsub(/\t/, " ", s)
            return s
        }
        function num(s) { return (s ~ /^-?[0-9]+(\.[0-9]+)?$/) ? s : 0 }
        function tag(line, t,    v) {
            v = line
            sub("^[[:space:]]*<" t ">", "", v)
            sub("</" t ">.*$", "", v)
            return v
        }
        /<gateway>/ {
            in_gw = 1
            delete g
            next
        }
        in_gw && /<\/gateway>/ {
            in_gw = 0
            state = g["state"]
            status = g["status"]
            # "sip:host:port;transport=tcp" -> "host:port" for item names.
            proxy = g["proxy"]
            sub(/^sips?:/, "", proxy)
            sub(/;.*$/, "", proxy)
            # status is DOWN when registration fails, or when OPTIONS pings
            # fail on a non-registering (IP-auth) trunk.
            ok = (status == "UP" && state !~ /^(FAILED|FAIL_WAIT|TIMEOUT|EXPIRED|DOWN|UNREGED)$/) ? 1 : 0
            failed += (ok ? 0 : 1)
            total++
            out = out (total > 1 ? "," : "") sprintf( \
                "{\"name\":\"%s\",\"profile\":\"%s\",\"proxy\":\"%s\",\"realm\":\"%s\"," \
                "\"ping\":%d,\"state\":\"%s\",\"status\":\"%s\",\"ok\":%d," \
                "\"pingtime\":%s,\"uptime\":%d,\"calls_in\":%s,\"calls_out\":%s," \
                "\"failed_calls_in\":%s,\"failed_calls_out\":%s}", \
                esc(g["name"]), esc(g["profile"]), esc(proxy), esc(g["realm"]), \
                (g["ping"] + 0 > 0) ? 1 : 0, \
                esc(state), esc(status), ok, \
                num(g["pingtime"]), int(num(g["uptime-usec"]) / 1000000), \
                num(g["calls-in"]), num(g["calls-out"]), \
                num(g["failed-calls-in"]), num(g["failed-calls-out"]))
            next
        }
        in_gw && /^[[:space:]]*<[a-z-]+>.*<\/[a-z-]+>/ {
            t = $0
            sub(/^[[:space:]]*</, "", t)
            sub(/>.*$/, "", t)
            g[t] = tag($0, t)
        }
        END {
            printf "{\"total\":%d,\"failed\":%d,\"data\":[%s]}\n", total, failed, out
        }
    ' <<< "${1:-}"
}

# -----------------------------------------------------------------------------
# Metrics
# -----------------------------------------------------------------------------

METRIC="${1:-}"

case "${METRIC}" in

    # --- Master items used by the template ---------------------------------

    status_json)
        # Full `json status` reply: sessions, CPS, idle CPU, uptime, version.
        fs_status_json
        printf '%s\n' "${FS_OUT}"
        ;;

    counts_json)
        CALLS=$(fs_count "show calls count") || { echo "${CALLS}"; exit 1; }
        CHANNELS=$(fs_count "show channels count") || { echo "${CHANNELS}"; exit 1; }
        REGS=$(fs_count "show registrations count") || { echo "${REGS}"; exit 1; }
        # Channels to/from a FreeSWITCH gateway (sofia/gateway/...): trunk legs.
        # Inbound calls from IP-authenticated carriers arrive on the profile
        # (sofia/external/...), so this mainly counts outbound trunk legs.
        GW_CHANNELS=$(fs_count "show channels like sofia/gateway/%") || { echo "${GW_CHANNELS}"; exit 1; }
        printf '{"calls":%s,"channels":%s,"registrations":%s,"gateway_channels":%s}\n' \
            "${CALLS}" "${CHANNELS}" "${REGS}" "${GW_CHANNELS}"
        ;;

    gateways_json)
        fs_api_or_die "sofia xmlstatus gateway"
        if [[ "${FS_OUT}" != *"<gateways>"* ]]; then
            unsupported "unexpected reply to 'sofia xmlstatus gateway' (is mod_sofia loaded?)"
        fi
        gateways_to_json "${FS_OUT}"
        ;;

    ready)
        # Deliberately never unsupported: 0 means down OR unreachable via ESL.
        if fs_api "${FS_STATUS_CMD}" && [[ "${FS_OUT}" == *'"systemStatus":"ready"'* ]]; then
            echo 1
        else
            echo 0
        fi
        ;;

    uptime)
        fs_api_or_die "uptime"
        UPTIME=$(awk '/^[0-9]+$/ { print; exit }' <<< "${FS_OUT}")
        [[ -n "${UPTIME}" ]] || unsupported "unexpected output from 'uptime'"
        echo "${UPTIME}"
        ;;

    # --- Single-value metrics (kept for compatibility with older templates) --

    calls_total)
        fs_count "show calls count"
        ;;

    calls_inbound|calls_outbound)
        # Deprecated: FreeSWITCH ignores the inbound/outbound argument, so these
        # always equalled calls_total. Removed from the template.
        fs_count "show calls count"
        ;;

    channels_count)
        fs_count "show channels count"
        ;;

    gateway_channels)
        fs_count "show channels like sofia/gateway/%"
        ;;

    registrations)
        fs_count "show registrations count"
        ;;

    sessions_current|sessions_peak|sessions_peak_5min|sessions_max|sessions_per_sec_current|sessions_per_sec_max)
        fs_status_json
        case "${METRIC}" in
            sessions_current)         VALUE=$(json_field count active) ;;
            sessions_peak)            VALUE=$(json_field count peak) ;;
            sessions_peak_5min)       VALUE=$(json_field count peak5Min) ;;
            sessions_max)             VALUE=$(json_field count limit) ;;
            sessions_per_sec_current) VALUE=$(json_field rate current) ;;
            sessions_per_sec_max)     VALUE=$(json_field rate max) ;;
        esac
        [[ -n "${VALUE}" ]] || unsupported "field missing from json status reply"
        echo "${VALUE}"
        ;;

    gateways_failed)
        fs_api_or_die "sofia xmlstatus gateway"
        gateways_to_json "${FS_OUT}" | sed -n 's/^{"total":[0-9]*,"failed":\([0-9]*\),.*/\1/p'
        ;;

    *)
        unsupported "unknown metric '${METRIC}'"
        ;;
esac
