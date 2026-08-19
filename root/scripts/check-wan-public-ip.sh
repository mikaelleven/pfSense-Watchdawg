#!/bin/sh

STATE_FILE="/var/db/wan-public-ip.state"
PUBLIC_IP_URLS="https://api.ipify.org https://ifconfig.me/ip"
LOCK_DIR="/tmp/wan-public-ip.lock"
FORCE=0

[ "${1:-}" = "--force" ] && FORCE=1

PATH="/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin"
export PATH

log() {
    /usr/bin/logger -t wan-ip-watch "$*"
}

is_ipv4() {
    /usr/bin/awk -v ip="$1" 'BEGIN {
        n = split(ip, a, ".")
        if (n != 4) exit 1
        for (i = 1; i <= 4; i++) {
            if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) exit 1
        }
        exit 0
    }'
}

http_get() {
    if [ -x /usr/local/bin/curl ]; then
        /usr/local/bin/curl -fsS --max-time 10 "$1" 2>/dev/null
    elif [ -x /usr/bin/fetch ]; then
        /usr/bin/fetch -T 10 -qo - "$1" 2>/dev/null
    else
        return 1
    fi
}

get_public_ip() {
    for url in $PUBLIC_IP_URLS; do
        ip="$(http_get "$url" | /usr/bin/tr -d '[:space:]')"
        if is_ipv4 "$ip"; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

read_state_value() {
    key="$1"
    [ -f "$STATE_FILE" ] || return 0
    /usr/bin/awk -F= -v key="$key" '$1 == key { print substr($0, index($0, "=") + 1); exit }' "$STATE_FILE"
}

write_state() {
    dir="$(/usr/bin/dirname "$STATE_FILE")"
    /bin/mkdir -p "$dir"
    tmp="${STATE_FILE}.$$"

    umask 077
    {
        echo "WAN_IF=$WAN_IF"
        echo "WAN_IP=$WAN_IP"
        echo "WAN_GW_IP=$WAN_GW_IP"
        echo "PUBLIC_IP=$PUBLIC_IP"
        echo "UPDATED=$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"
    } > "$tmp" && /bin/mv "$tmp" "$STATE_FILE"
}

notify_pfsense() {
    MESSAGE="$1" /usr/local/bin/php -q <<'PHP'
<?php
require_once("/etc/inc/notices.inc");
$message = getenv("MESSAGE");
if ($message !== false && $message !== "") {
    notify_all_remote($message);
}
?>
PHP
}

add_change() {
    label="$1"
    old="$2"
    new="$3"
    CHANGES="${CHANGES}
- ${label}: ${old} -> ${new}"
}

if ! /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    exit 0
fi
trap '/bin/rmdir "$LOCK_DIR" 2>/dev/null' EXIT INT TERM

ROUTE_INFO="$(/sbin/route -n get -inet default 2>/dev/null)"
WAN_GW_IP="$(printf '%s\n' "$ROUTE_INFO" | /usr/bin/awk '/gateway:/{print $2; exit}')"
WAN_IF="$(printf '%s\n' "$ROUTE_INFO" | /usr/bin/awk '/interface:/{print $2; exit}')"

if [ -z "$WAN_IF" ]; then
    log "Could not determine WAN interface from default route"
    exit 1
fi

if ! is_ipv4 "$WAN_GW_IP"; then
    log "Could not determine WAN gateway IPv4 from default route"
    exit 1
fi

WAN_IP="$(/sbin/ifconfig "$WAN_IF" 2>/dev/null | /usr/bin/awk '/inet / && $2 !~ /^127\./ {print $2; exit}')"
if ! is_ipv4 "$WAN_IP"; then
    log "Could not determine WAN interface IPv4 for $WAN_IF"
    exit 1
fi

PUBLIC_IP="$(get_public_ip)"
if ! is_ipv4 "$PUBLIC_IP"; then
    log "Could not determine public IPv4"
    exit 1
fi

if [ ! -f "$STATE_FILE" ]; then
    write_state
    log "Initial state saved: WAN_IF=$WAN_IF WAN_IP=$WAN_IP WAN_GW_IP=$WAN_GW_IP PUBLIC_IP=$PUBLIC_IP"
    exit 0
fi

OLD_WAN_IP="$(read_state_value WAN_IP)"
OLD_WAN_GW_IP="$(read_state_value WAN_GW_IP)"
OLD_PUBLIC_IP="$(read_state_value PUBLIC_IP)"
CHANGES=""

if [ "$WAN_IP" != "$OLD_WAN_IP" ]; then
    add_change "WAN IP ($WAN_IF)" "${OLD_WAN_IP:-unknown}" "$WAN_IP"
fi

if [ "$WAN_GW_IP" != "$OLD_WAN_GW_IP" ]; then
    add_change "WAN gateway" "${OLD_WAN_GW_IP:-unknown}" "$WAN_GW_IP"
fi

if [ "$PUBLIC_IP" != "$OLD_PUBLIC_IP" ]; then
    add_change "Publik IP" "${OLD_PUBLIC_IP:-unknown}" "$PUBLIC_IP"
fi

if [ "$FORCE" -eq 1 ] && [ -z "$CHANGES" ]; then
    CHANGES="
- Ingen ändring (force-test)"
fi

if [ -n "$CHANGES" ]; then
    MSG="pfSense IP-status/ändring på $(/bin/hostname)
$CHANGES

Aktuellt:
- WAN interface: $WAN_IF
- WAN IP: $WAN_IP
- WAN gateway: $WAN_GW_IP
- Publik IP: $PUBLIC_IP"

    notify_pfsense "$MSG"
    log "Notification sent: WAN_IF=$WAN_IF WAN_IP=$WAN_IP WAN_GW_IP=$WAN_GW_IP PUBLIC_IP=$PUBLIC_IP"
fi

write_state
exit 0