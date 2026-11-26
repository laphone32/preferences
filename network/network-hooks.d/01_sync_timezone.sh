#!/usr/bin/env bash
# File: network/network-hooks.d/01_sync_timezone.sh
#
# Sync the system timezone with the *physical* network location.
#
#  1. Identify the real (hardware-backed) uplink and its network id
#     (Wi-Fi BSSID or gateway MAC), ignoring any VPN on top.
#  2. Wait until that id has been stable for TZ_STABLE_SECONDS (network edge /
#     flapping protection). Until then exit 75 so the runner retries later.
#  3. Skip if the physical network is the one we already synced on: VPN
#     toggles change nothing, and a manual timezone change is respected until
#     the physical network changes. Locally administered ids (phone hotspots,
#     which travel with you) are always looked up.
#  4. Look up the timezone over the real uplink only (curl --interface), so a
#     VPN cannot skew the geo-ip result.
#  5. Notify on change; notify (once per network) when it cannot be verified.

set -euo pipefail

HOOK_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
# shellcheck source=../bin/util.sh
source "$HOOK_DIR/../bin/util.sh"

EX_TEMPFAIL=75
TZ_STABLE_SECONDS=${TZ_STABLE_SECONDS:-60}
TZ_LOOKUP_ATTEMPTS=${TZ_LOOKUP_ATTEMPTS:-3}   # real-uplink lookup failures before notifying
ATTEMPT=${PREFERENCES_NETWORK_HOOK_ATTEMPT:-1}

WORKSPACE_DIR=${PREFERENCES_WORKSPACE:-${PREFERENCES_DIR:-$HOME/personal/preferences}/.workspace}
STATE_DIR="$WORKSPACE_DIR/network/timezone"
STATE_FILE="$STATE_DIR/state"
NOTIFY_ID_FILE="$STATE_DIR/notify.id"
mkdir -p "$STATE_DIR"

# ---------------------------------------------------------------------
# State (key=value file)
# ---------------------------------------------------------------------

declare -A STATE=()

state_load() {
    [[ -r "$STATE_FILE" ]] || return 0
    local key value
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^[a-z_]+$ ]] && STATE[$key]=$value
    done < "$STATE_FILE"
}

state_save() {
    local tmp="$STATE_FILE.tmp" key
    for key in "${!STATE[@]}"; do
        printf '%s=%s\n' "$key" "${STATE[$key]}"
    done | sort > "$tmp"
    mv -f "$tmp" "$STATE_FILE"
}

# ---------------------------------------------------------------------
# Timezone lookup
# ---------------------------------------------------------------------

# IANA names may have 1-3 components and contain digits, '-' and '+'
# (e.g. UTC, America/Argentina/Buenos_Aires, America/Port-au-Prince, Etc/GMT+3).
TZ_NAME_RE='[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}'

is_valid_tz() {
    local tz=$1
    [[ -n "$tz" && "$tz" != *..* ]] || return 1
    if command -v timedatectl &>/dev/null; then
        timedatectl list-timezones 2>/dev/null | grep -qFx -- "$tz" && return 0
    fi
    [[ -f "/usr/share/zoneinfo/$tz" ]]
}

# try_fetch_tz <url> <interface>
try_fetch_tz() {
    local url=$1 iface=$2
    local resp tz=""
    resp=$(curl -fsSL --interface "$iface" --connect-timeout 3 --max-time 5 "$url" 2>/dev/null) || return 1
    resp=${resp//$'\r'/}

    # Format A: Key-value formatted response (e.g. worldtimeapi: "timezone: America/New_York")
    if [[ "$resp" =~ (^|$'\n')timezone:[[:space:]]*($TZ_NAME_RE)[[:space:]]*($'\n'|$) ]]; then
        tz=${BASH_REMATCH[2]}
    # Format B: Direct timezone string (e.g. ipapi.co, ip-api.com: "America/New_York")
    elif [[ "$resp" =~ ^[[:space:]]*($TZ_NAME_RE)[[:space:]]*$ ]]; then
        tz=${BASH_REMATCH[1]}
    fi

    is_valid_tz "$tz" || return 1
    echo "$tz"
}

# fetch_timezone <interface>
fetch_timezone() {
    local iface=$1
    local endpoints=(
        "https://ipapi.co/timezone"
        "http://ip-api.com/line?fields=timezone"
        "https://worldtimeapi.org/api/ip.txt"
    )

    local endpoint tz
    for endpoint in "${endpoints[@]}"; do
        if tz=$(try_fetch_tz "$endpoint" "$iface") && [[ -n "$tz" ]]; then
            echo "$tz"
            return 0
        fi
    done
    return 1
}

current_tz() {
    timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || true
}

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

state_load
NOW=$(date +%s)
CURRENT_TZ=$(current_tz)

# 1. Physical network identity
if ! UPLINK=$(netRealUplink); then
    echo "No hardware-backed uplink (offline); nothing to do."
    exit 0
fi
NET_ID=$(netUplinkId "$UPLINK") || NET_ID="dev:$UPLINK"   # e.g. point-to-point modem
EGRESS_VIRTUAL=0
netIsEgressVirtual || EGRESS_VIRTUAL=$?                    # 0 = via tunnel
echo "Uplink: $UPLINK ($NET_ID), egress via tunnel: $([[ $EGRESS_VIRTUAL == 0 ]] && echo yes || echo no)"

# 2. Stability window
if [[ "${STATE[seen_id]:-}" != "$NET_ID" ]]; then
    STATE[seen_id]=$NET_ID
    STATE[seen_since]=$NOW
    state_save
    echo "Network changed; waiting ${TZ_STABLE_SECONDS}s for it to settle."
    exit $EX_TEMPFAIL
fi
STABLE_FOR=$(( NOW - ${STATE[seen_since]:-$NOW} ))
if (( STABLE_FOR < TZ_STABLE_SECONDS )); then
    echo "Network stable for ${STABLE_FOR}s (< ${TZ_STABLE_SECONDS}s); retrying later."
    exit $EX_TEMPFAIL
fi

# 3. Same physical network as last sync -> nothing to do
TRUSTED_ID=yes
netIsLocallyAdministeredMac "$NET_ID" && TRUSTED_ID=no
if [[ "$TRUSTED_ID" == yes && "${STATE[applied_id]:-}" == "$NET_ID" ]]; then
    echo "Physical network unchanged since last sync (${STATE[applied_tz]:-?}); keeping $CURRENT_TZ."
    exit 0
fi

# 4. Lookup over the real uplink
if ! TARGET_TZ=$(fetch_timezone "$UPLINK"); then
    if [[ $EGRESS_VIRTUAL != 0 ]] && (( ATTEMPT < TZ_LOOKUP_ATTEMPTS )); then
        echo "Geo-ip lookup failed via $UPLINK (attempt $ATTEMPT/$TZ_LOOKUP_ATTEMPTS); retrying later." >&2
        exit $EX_TEMPFAIL
    fi
    reason="lookup via $UPLINK failed"
    [[ $EGRESS_VIRTUAL == 0 ]] && reason="VPN active and lookup via $UPLINK failed"
    echo "Cannot verify location: $reason." >&2
    if [[ "${STATE[unverified_id]:-}" != "$NET_ID" ]]; then
        netNotify "Timezone not verified" \
            "New network, $reason. Keeping $CURRENT_TZ." "$NOTIFY_ID_FILE"
        STATE[unverified_id]=$NET_ID
        state_save
    fi
    exit 0
fi

# 5. Apply
if [[ "$CURRENT_TZ" == "$TARGET_TZ" ]]; then
    echo "Timezone already synchronized: $CURRENT_TZ"
else
    echo "Updating timezone: $CURRENT_TZ -> $TARGET_TZ"
    timedatectl set-timezone "$TARGET_TZ"
    netNotify "Timezone changed" "$CURRENT_TZ → $TARGET_TZ" "$NOTIFY_ID_FILE"
fi

STATE[applied_id]=$NET_ID
STATE[applied_tz]=$TARGET_TZ
unset 'STATE[unverified_id]'
state_save
