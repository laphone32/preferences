#!/usr/bin/env bash
# File: network/bin/util.sh
#
# Protocol-agnostic network inspection helpers.
#
# The core idea: a VPN/tunnel interface (WireGuard, OpenVPN tun/tap, Tailscale,
# IPsec, GRE, proxy apps in TUN mode, ...) is never backed by hardware, while
# the real uplink always is -- directly (wlan0, eth0, USB/BT tethering, modem)
# or through stacked devices (bridge, bond, VLAN, macvlan) whose lower devices
# lead to hardware. So we never need to know which VPN is in use.
#
# Usage:
#   source util.sh            # then call net* functions
#   util.sh [command] [args]  # CLI for manual verification, see `util.sh help`
#
# Testing: set PREFERENCES_NET_SYSFS to a fake /sys/class/net tree.

[[ "${_PREFERENCES_NETWORK_UTIL_SOURCED:-}" == "yes" ]] && return 0
_PREFERENCES_NETWORK_UTIL_SOURCED=yes

_NET_SYSFS="${PREFERENCES_NET_SYSFS:-/sys/class/net}"
_NET_PROBE_V4="1.1.1.1"
_NET_PROBE_V6="2606:4700:4700::1111"

# ---------------------------------------------------------------------
# Device classification
# ---------------------------------------------------------------------

# netIsHardwareBacked <dev>
# Returns 0 if <dev> is a hardware device, or a stacked device (bridge, bond,
# VLAN, macvlan, ...) with a hardware device somewhere below it.
function netIsHardwareBacked {
    local dev=$1
    local depth=${2:-0}
    local base="$_NET_SYSFS/$dev"

    [[ -n "$dev" && -e "$base" ]] || return 1
    (( depth > 8 )) && return 1
    [[ -e "$base/device" ]] && return 0

    # lower_<dev>: VLAN, bond, macvlan/ipvlan, team...; brif/<dev>: bridge ports
    local lower name
    for lower in "$base"/lower_* "$base"/brif/*; do
        [[ -e "$lower" || -L "$lower" ]] || continue
        name=${lower##*/}
        name=${name#lower_}
        netIsHardwareBacked "$name" $((depth + 1)) && return 0
    done
    return 1
}

# netIsVirtualDevice <dev>
# Returns 0 if <dev> exists and is NOT backed by hardware (tunnel, veth, ...).
function netIsVirtualDevice {
    local dev=$1
    [[ -n "$dev" && -e "$_NET_SYSFS/$dev" ]] || return 2
    ! netIsHardwareBacked "$dev"
}

# netIsWirelessDevice <dev>
function netIsWirelessDevice {
    [[ -e "$_NET_SYSFS/$1/wireless" || -e "$_NET_SYSFS/$1/phy80211" ]]
}

# ---------------------------------------------------------------------
# Routing
# ---------------------------------------------------------------------

function _netHexToIPv4 {
    local h=$1   # little-endian hex from /proc/net/route
    printf '%d.%d.%d.%d' "0x${h:6:2}" "0x${h:4:2}" "0x${h:2:2}" "0x${h:0:2}"
}

# _netRoutes
# Prints candidate uplink routes, one per line: "<kind> <metric> <dev> <via|->"
# kind 0 = default route (any table), kind 1 = non-default route via a gateway.
function _netRoutes {
    if command -v ip &>/dev/null; then
        local fam
        for fam in -4 -6; do
            ip "$fam" route show table all 2>/dev/null
        done | while read -r -a f; do
            local kind=1 dev="" via="" metric=0 i
            case ${f[0]} in
                default) kind=0 ;;
                unreachable|blackhole|prohibit|throw|local|broadcast|anycast|multicast|nat) continue ;;
            esac
            for (( i = 1; i < ${#f[@]} - 1; i++ )); do
                case ${f[i]} in
                    dev)    dev=${f[i+1]} ;;
                    via)    via=${f[i+1]} ;;
                    metric) metric=${f[i+1]} ;;
                esac
            done
            [[ -n "$dev" ]] || continue
            [[ $kind == 0 || -n "$via" ]] || continue
            echo "$kind $metric $dev ${via:--}"
        done
    elif [[ -r /proc/net/route ]]; then
        # Fallback: IPv4 main table only. Flags 0x2 = RTF_GATEWAY.
        local iface dest gw flags _r _u metric mask _rest
        while read -r iface dest gw flags _r _u metric mask _rest; do
            [[ "$iface" == Iface ]] && continue
            local via="-"
            [[ "$gw" != 00000000 ]] && via=$(_netHexToIPv4 "$gw")
            if [[ "$dest" == 00000000 && "$mask" == 00000000 ]]; then
                echo "0 $metric $iface $via"
            elif (( 0x$flags & 0x2 )); then
                echo "1 $metric $iface $via"
            fi
        done < /proc/net/route
    fi
}

# netEgressDevice [target]
# The device traffic to the internet actually leaves through right now,
# honoring policy routing (wg-quick fwmark tables, Tailscale exit nodes...).
# This may well be a VPN device.
function netEgressDevice {
    local targets=("${1:-}")
    [[ -z "${1:-}" ]] && targets=("$_NET_PROBE_V4" "$_NET_PROBE_V6")

    if command -v ip &>/dev/null; then
        local t f i
        for t in "${targets[@]}"; do
            read -r -a f < <(ip route get "$t" 2>/dev/null | head -n1)
            for (( i = 0; i < ${#f[@]} - 1; i++ )); do
                [[ "${f[i]}" == dev ]] && { echo "${f[i+1]}"; return 0; }
            done
        done
        return 1
    fi

    # Fallback without iproute2: lowest-metric default route (no policy routing).
    local kind metric dev via
    while read -r kind metric dev via; do
        [[ $kind == 0 ]] && { echo "$dev"; return 0; }
    done < <(_netRoutes | sort -n -k1,1 -k2,2)
    return 1
}

# netIsEgressVirtual [target]
# Is internet traffic currently going through a virtual (tunnel) device?
# Returns 0 = yes (VPN-like), 1 = no (real uplink), 2 = unknown (offline).
function netIsEgressVirtual {
    local dev
    dev=$(netEgressDevice "$@") || return 2
    netIsHardwareBacked "$dev" && return 1
    return 0
}

# netRealUplink
# The hardware-backed device that carries internet traffic, regardless of
# any VPN on top. Prefers the egress device if it is real, then real default
# routes (lowest metric), then any real device with a gateway route (covers
# VPNs that replace the default route but keep a host route to the server).
function netRealUplink {
    local egress
    if egress=$(netEgressDevice) && netIsHardwareBacked "$egress"; then
        echo "$egress"
        return 0
    fi

    local kind metric dev via
    while read -r kind metric dev via; do
        netIsHardwareBacked "$dev" && { echo "$dev"; return 0; }
    done < <(_netRoutes | sort -n -k1,1 -k2,2)
    return 1
}

# netUplinkGateway [dev]
# The gateway address used by <dev> (default: the real uplink).
function netUplinkGateway {
    local want=${1:-$(netRealUplink)}
    [[ -n "$want" ]] || return 1

    local kind metric dev via
    while read -r kind metric dev via; do
        [[ "$dev" == "$want" && "$via" != "-" ]] && { echo "$via"; return 0; }
    done < <(_netRoutes | sort -n -k1,1 -k2,2)
    return 1
}

# ---------------------------------------------------------------------
# Network identity (BSSID / gateway MAC)
# ---------------------------------------------------------------------

function _netNormalizeMac {
    local mac=${1//\\/}           # nmcli escapes ':' as '\:'
    mac=${mac,,}
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || return 1
    [[ "$mac" == "00:00:00:00:00:00" ]] && return 1
    echo "$mac"
}

# netBssid [dev]
# BSSID (access point MAC) of the Wi-Fi network <dev> is associated with.
function netBssid {
    local dev=${1:-$(netRealUplink)}
    [[ -n "$dev" ]] && netIsWirelessDevice "$dev" || return 1

    local out
    if command -v iw &>/dev/null; then
        out=$(iw dev "$dev" link 2>/dev/null)
        if [[ "$out" =~ Connected\ to\ ([0-9A-Fa-f:]{17}) ]]; then
            _netNormalizeMac "${BASH_REMATCH[1]}" && return 0
        fi
    fi
    if command -v nmcli &>/dev/null; then
        out=$(nmcli -t -f ACTIVE,BSSID dev wifi list ifname "$dev" --rescan no 2>/dev/null \
              | grep -m1 '^yes:')
        [[ -n "$out" ]] && _netNormalizeMac "${out#yes:}" && return 0
    fi
    return 1
}

# netGatewayMac [dev]
# Link-layer address of the gateway on <dev>. Pings the gateway once if the
# neighbour entry is missing.
function netGatewayMac {
    local dev=${1:-$(netRealUplink)}
    [[ -n "$dev" ]] || return 1
    local gw
    gw=$(netUplinkGateway "$dev") || return 1

    local attempt out f i
    for attempt in 1 2; do
        if command -v ip &>/dev/null; then
            out=$(ip neigh show "$gw" dev "$dev" 2>/dev/null | head -n1)
            read -r -a f <<< "$out"
            for (( i = 0; i < ${#f[@]} - 1; i++ )); do
                [[ "${f[i]}" == lladdr ]] && _netNormalizeMac "${f[i+1]}" && return 0
            done
        elif [[ -r /proc/net/arp ]]; then
            out=$(awk -v ip="$gw" -v d="$dev" '$1 == ip && $6 == d { print $4; exit }' /proc/net/arp)
            [[ -n "$out" ]] && _netNormalizeMac "$out" && return 0
        fi
        [[ $attempt == 1 ]] || break
        ping -c1 -W1 -I "$dev" "$gw" &>/dev/null || true
    done
    return 1
}

# netUplinkId [dev]
# Stable identifier of the physical network: "wifi:<bssid>" or "gw:<mac>".
function netUplinkId {
    local dev=${1:-$(netRealUplink)}
    [[ -n "$dev" ]] || return 1
    local mac
    if netIsWirelessDevice "$dev"; then
        mac=$(netBssid "$dev") && { echo "wifi:$mac"; return 0; }
    fi
    mac=$(netGatewayMac "$dev") && { echo "gw:$mac"; return 0; }
    return 1
}

# netIsLocallyAdministeredMac <mac>
# True for randomized / software-assigned MACs (typical of phone hotspots),
# which should not be trusted as a location fingerprint.
function netIsLocallyAdministeredMac {
    local mac=${1#wifi:}          # accept "wifi:<mac>" / "gw:<mac>" too
    mac=${mac#gw:}
    local first=${mac%%:*}
    [[ "$first" =~ ^[0-9a-fA-F]{2}$ ]] || return 2
    (( 0x$first & 0x02 ))
}

# ---------------------------------------------------------------------
# Notification
# ---------------------------------------------------------------------

# netNotify <summary> [body] [id-file]
# Best effort desktop notification; never fails the caller.
# With <id-file>, the notification replaces the previous one sent with the same
# file (notify-send -r/-p, libnotify >= 0.8) instead of stacking up.
function netNotify {
    command -v notify-send &>/dev/null || return 0
    local summary=$1 body=${2:-} idFile=${3:-}
    local args=(-a "Preferences Network" -i network-wireless)

    if [[ -n "$idFile" ]]; then
        local oldId newId
        oldId=$(cat "$idFile" 2>/dev/null || true)
        [[ "$oldId" =~ ^[0-9]+$ ]] && args+=(-r "$oldId")
        if newId=$(notify-send "${args[@]}" -p "$summary" "$body" 2>/dev/null); then
            [[ "$newId" =~ ^[0-9]+$ ]] && echo "$newId" > "$idFile" 2>/dev/null
            return 0
        fi
        args=(-a "Preferences Network" -i network-wireless)   # old libnotify: no -r/-p
    fi
    notify-send "${args[@]}" "$summary" "$body" &>/dev/null || true
}

# ---------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------

function _netStatus {
    local egress uplink gw id virt
    egress=$(netEgressDevice) || egress="(none)"
    netIsEgressVirtual
    case $? in 0) virt=yes ;; 1) virt=no ;; *) virt=unknown ;; esac
    uplink=$(netRealUplink) || uplink="(none)"
    gw=$(netUplinkGateway "$uplink" 2>/dev/null) || gw="(none)"
    id=$(netUplinkId "$uplink" 2>/dev/null) || id="(none)"

    printf '%-16s %s\n' \
        "egress:" "$egress" \
        "egress virtual:" "$virt" \
        "real uplink:" "$uplink" \
        "gateway:" "$gw" \
        "uplink id:" "$id"
    if [[ "$id" != "(none)" ]] && netIsLocallyAdministeredMac "$id"; then
        printf '%-16s %s\n' "note:" "locally administered MAC (hotspot?)"
    fi
}

function _netUsage {
    cat <<EOF
Usage: ${0##*/} [command] [args]
  status            Summary of everything below (default)
  egress [target]   Device internet traffic currently leaves through
  virtual [target]  Whether egress is a virtual/tunnel device (yes/no/unknown)
  uplink            Real (hardware-backed) uplink device
  hw <dev>          Whether <dev> is hardware-backed
  gateway [dev]     Gateway address of the uplink
  bssid [dev]       Wi-Fi BSSID of the uplink
  gwmac [dev]       Gateway MAC of the uplink
  id [dev]          Physical network identifier (wifi:<bssid> | gw:<mac>)
EOF
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    cmd=${1:-status}
    shift || true
    case $cmd in
        status)  _netStatus ;;
        egress)  netEgressDevice "$@" ;;
        virtual)
            netIsEgressVirtual "$@"
            rc=$?
            case $rc in 0) echo yes ;; 1) echo no ;; *) echo unknown ;; esac
            exit $rc ;;
        uplink)  netRealUplink ;;
        hw)
            [[ $# -ge 1 ]] || { _netUsage; exit 2; }
            if netIsHardwareBacked "$1"; then echo yes; else echo no; exit 1; fi ;;
        gateway) netUplinkGateway "$@" ;;
        bssid)   netBssid "$@" ;;
        gwmac)   netGatewayMac "$@" ;;
        id)      netUplinkId "$@" ;;
        help|-h|--help) _netUsage ;;
        *)       _netUsage; exit 2 ;;
    esac
fi
