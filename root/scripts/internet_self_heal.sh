#!/bin/sh

# Run from root's crontab every five minutes:
# */5 * * * * /root/scripts/internet_self_heal.sh
# Optional debugging run: /root/scripts/internet_self_heal.sh verbose
# Test runs: /root/scripts/internet_self_heal.sh fake up|down [verbose]

# This must remain before lock/state/network handling. It is intentionally
# independent of all later conditions so argument delivery can be diagnosed.
DEBUG=0
for ARG in "$@"; do
    case "$ARG" in
        debug|--debug)
            DEBUG=1
            ;;
    esac
done

if [ "$DEBUG" -eq 1 ] && [ "${INTERNET_SELF_HEAL_LOCK_HELD:-0}" != "1" ]; then
    DEBUG_ARGUMENTS="${*:-<none>}"
    /usr/bin/logger -t internet-self-heal "Debug: parameters: ${DEBUG_ARGUMENTS}"
    printf 'Debug: parameters: %s\n' "$DEBUG_ARGUMENTS"
fi

STATE_FILE="/var/db/internet_self_heal.state"
LOCK_FILE="/var/run/internet_self_heal.lock"
HOST="$(/bin/hostname)"
PUBLIC_IP_PRIMARY="1.1.1.1"
PUBLIC_IP_SECONDARY="8.8.8.8"
DOWN_THRESHOLD_SECONDS=300
DHCP_WAIT_SECONDS=30
MAX_ATTEMPTS=3
ACTION_TIMEOUT_SECONDS=120
ACTION_KILL_AFTER_SECONDS=10

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
export PATH

VERBOSE=0
for ARG in "$@"; do
    case "$ARG" in
        verbose|--verbose)
            VERBOSE=1
            ;;
    esac
done
export VERBOSE

if [ "$VERBOSE" -eq 1 ] && [ "${INTERNET_SELF_HEAL_LOCK_HELD:-0}" != "1" ]; then
    printf '%s\n' 'Verbose mode enabled'
fi

# lockf uses an advisory kernel lock, which is released if this process dies.
# /var/run is root-owned, so an unprivileged user cannot block cron by creating
# a lock path there.
if [ "${INTERNET_SELF_HEAL_LOCK_HELD:-0}" != "1" ]; then
    export INTERNET_SELF_HEAL_LOCK_HELD=1
    /usr/bin/lockf -s -t 0 "$LOCK_FILE" "$0" "$@"
    LOCK_RC=$?
    if [ "$LOCK_RC" -ne 0 ]; then
        if [ "$DEBUG" -eq 1 ]; then
            /usr/bin/logger -t internet-self-heal "Debug: lock not acquired (exit=${LOCK_RC})"
            printf 'Debug: lock not acquired (exit=%s)\n' "$LOCK_RC"
        fi
        exit "$LOCK_RC"
    fi
    if [ "$DEBUG" -eq 1 ]; then
        /usr/bin/logger -t internet-self-heal "Debug: lock acquired"
        printf '%s\n' 'Debug: lock acquired'
    fi
    exit 0
fi

log() {
    /usr/bin/logger -t internet-self-heal "$*"
    if [ "$VERBOSE" -eq 1 ]; then
        printf '%s\n' "$*"
    fi
}

verbose_message() {
    if [ "$VERBOSE" -eq 1 ]; then
        printf '%s\n' "$*"
    fi
}

notify_pfsense() {
    MSG="$1"
    MSG_B64="$(printf "%s" "$MSG" | /usr/bin/base64 | /usr/bin/tr -d '\n')"

    /usr/local/bin/php -q <<EOF
<?php
require_once("/etc/inc/config.inc");
require_once("/etc/inc/notices.inc");
notify_all_remote(base64_decode("${MSG_B64}"));
?>
EOF
}

is_ipv4() {
    /usr/bin/awk -v ip="$1" 'BEGIN {
        n = split(ip, a, ".")
        if (n != 4 || ip == "0.0.0.0") exit 1
        for (i = 1; i <= 4; i++) {
            if (a[i] !~ /^[0-9]+$/ || a[i] < 0 || a[i] > 255) exit 1
        }
        exit 0
    }'
}

is_nonnegative_integer() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

read_state_value() {
    KEY="$1"
    [ -f "$STATE_FILE" ] || return 0

    /usr/bin/awk -F= -v key="$KEY" \
        '$1 == key { print substr($0, index($0, "=") + 1); exit }' \
        "$STATE_FILE"
}

write_state() {
    STATE_DIR="$(/usr/bin/dirname "$STATE_FILE")"
    STATE_TMP="${STATE_FILE}.$$"

    /bin/mkdir -p "$STATE_DIR" || return 1

    umask 077
    {
        printf 'STATUS=%s\n' "$STATE_STATUS"
        printf 'DOWN_SINCE_EPOCH=%s\n' "$DOWN_SINCE_EPOCH"
        printf 'ATTEMPT_COUNT=%s\n' "$ATTEMPT_COUNT"
        printf 'COOLDOWN_UNTIL_EPOCH=%s\n' "$COOLDOWN_UNTIL_EPOCH"
        printf 'SELF_HEALING_DISABLED=%s\n' "$SELF_HEALING_DISABLED"
    } > "$STATE_TMP" || {
        /bin/rm -f "$STATE_TMP"
        return 1
    }

    /bin/mv "$STATE_TMP" "$STATE_FILE"
}

get_default_route() {
    ROUTE_INFO="$(/sbin/route -n get -inet default 2>/dev/null)"
    WAN_GW_IP="$(printf '%s\n' "$ROUTE_INFO" | /usr/bin/awk '/gateway:/{print $2; exit}')"
    WAN_IF="$(printf '%s\n' "$ROUTE_INFO" | /usr/bin/awk '/interface:/{print $2; exit}')"

    is_ipv4 "$WAN_GW_IP" && [ -n "$WAN_IF" ]
}

check_connectivity() {
    WAN_GW_IP=""
    WAN_IF=""

    get_default_route || return 1

    if /sbin/ping -4 -c 1 -W 2000 "$PUBLIC_IP_PRIMARY" >/dev/null 2>&1; then
        PUBLIC_PRIMARY_PING_FAILED=0
    else
        PUBLIC_PRIMARY_PING_FAILED=1
    fi

    if /sbin/ping -4 -c 1 -W 2000 "$PUBLIC_IP_SECONDARY" >/dev/null 2>&1; then
        PUBLIC_SECONDARY_PING_FAILED=0
    else
        PUBLIC_SECONDARY_PING_FAILED=1
    fi

    if /sbin/ping -4 -c 1 -W 2000 "$WAN_GW_IP" >/dev/null 2>&1; then
        GATEWAY_PING_FAILED=0
    else
        GATEWAY_PING_FAILED=1
    fi

    # Internet is up only when the gateway and at least one independent public
    # target respond. With one packet, a failed ping represents 100% loss.
    if [ "$GATEWAY_PING_FAILED" -eq 1 ] || { [ "$PUBLIC_PRIMARY_PING_FAILED" -eq 1 ] && [ "$PUBLIC_SECONDARY_PING_FAILED" -eq 1 ]; }; then
        verbose_message "Connectivity: gateway=$([ "$GATEWAY_PING_FAILED" -eq 0 ] && echo up || echo down), 1.1.1.1=$([ "$PUBLIC_PRIMARY_PING_FAILED" -eq 0 ] && echo up || echo down), 8.8.8.8=$([ "$PUBLIC_SECONDARY_PING_FAILED" -eq 0 ] && echo up || echo down), result=down"
        return 1
    fi

    verbose_message "Connectivity: gateway=up, 1.1.1.1=$([ "$PUBLIC_PRIMARY_PING_FAILED" -eq 0 ] && echo up || echo down), 8.8.8.8=$([ "$PUBLIC_SECONDARY_PING_FAILED" -eq 0 ] && echo up || echo down), result=up"
    return 0
}

format_duration() {
    TOTAL_SECONDS="$1"

    if ! is_nonnegative_integer "$TOTAL_SECONDS"; then
        echo "unknown"
        return 0
    fi

    DAYS=$((TOTAL_SECONDS / 86400))
    HOURS=$(((TOTAL_SECONDS % 86400) / 3600))
    MINUTES=$(((TOTAL_SECONDS % 3600) / 60))
    SECONDS=$((TOTAL_SECONDS % 60))

    if [ "$DAYS" -gt 0 ]; then
        printf '%dd %02dh %02dm %02ds\n' "$DAYS" "$HOURS" "$MINUTES" "$SECONDS"
    else
        printf '%02dh %02dm %02ds\n' "$HOURS" "$MINUTES" "$SECONDS"
    fi
}

handle_internet_up() {
    NOW_EPOCH="$(/bin/date '+%s')"
    NOW_TIMESTAMP="$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"

    if [ "$STATE_STATUS" = "down" ]; then
        if is_nonnegative_integer "$DOWN_SINCE_EPOCH" && [ "$NOW_EPOCH" -ge "$DOWN_SINCE_EPOCH" ]; then
            DOWNTIME_SECONDS=$((NOW_EPOCH - DOWN_SINCE_EPOCH))
            DOWNTIME_TEXT="$(format_duration "$DOWNTIME_SECONDS")"
            DOWN_SINCE_TIMESTAMP="$(/bin/date -r "$DOWN_SINCE_EPOCH" '+%Y-%m-%d %H:%M:%S %z')"
        else
            DOWNTIME_TEXT="unknown"
            DOWN_SINCE_TIMESTAMP="unknown"
        fi

        MSG="$(printf '%s\n\nstatus=internet up\ndown_since=%s\nup_timestamp=%s\ndowntime=%s' \
            "pfSense ${HOST}: internet up" \
            "$DOWN_SINCE_TIMESTAMP" \
            "$NOW_TIMESTAMP" \
            "$DOWNTIME_TEXT")"

        if ! notify_pfsense "$MSG" >/dev/null 2>&1; then
            log "Internet up notification failed"
        fi

        log "Internet up (downtime=${DOWNTIME_TEXT})"
    fi

    STATE_STATUS="up"
    DOWN_SINCE_EPOCH=""
    ATTEMPT_COUNT=0
    COOLDOWN_UNTIL_EPOCH=0
    SELF_HEALING_DISABLED=0

    if ! write_state; then
        log "Could not persist internet up state"
        return 1
    fi

    return 0
}

release_dhcp_lease() {
    /usr/local/bin/php -q <<'PHP'
<?php
require_once("/etc/inc/guiconfig.inc");
require_once("/etc/inc/interfaces.inc");
require_once("/etc/inc/pfsense-utils.inc");
require_once("/etc/inc/util.inc");

$interface = "wan";
$wan_config = config_get_path("interfaces/wan", []);
if (array_get_path($wan_config, "ipaddr") !== "dhcp") {
    exit(2);
}

$real_interface = get_real_interface($interface);
$leases_db = "/var/db/dhclient.leases." . $real_interface;
$conf_file = "/var/etc/dhclient_wan.conf";
$script_file = "/usr/local/sbin/pfSense-dhclient-script";

if (!file_exists($leases_db) || !file_exists($conf_file) || !file_exists($script_file)) {
    exit(3);
}

$command = "/usr/local/sbin/dhclient -4 -d -r" .
    " -lf " . escapeshellarg($leases_db) .
    " -cf " . escapeshellarg($conf_file) .
    " -sf " . escapeshellarg($script_file);

exit(mwexec($command));
?>
PHP
}

renew_dhcp_lease() {
    /usr/local/bin/php -q <<'PHP'
<?php
require_once("/etc/inc/guiconfig.inc");
require_once("/etc/inc/interfaces.inc");
require_once("/etc/inc/pfsense-utils.inc");
require_once("/etc/inc/util.inc");

$wan_config = config_get_path("interfaces/wan", []);
if (array_get_path($wan_config, "ipaddr") !== "dhcp") {
    exit(2);
}

interface_bring_down("wan");
restart_interface_services("wan");
filter_configure();
system_routing_configure();
send_event("service reload packages");
exit(0);
?>
PHP
}

case "${1:-}" in
    --run-release)
        release_dhcp_lease
        exit $?
        ;;
    --run-renew)
        renew_dhcp_lease
        exit $?
        ;;
esac

FAKE_MODE=""
if [ "${1:-}" = "fake" ]; then
    case "${2:-}" in
        up|down)
            FAKE_MODE="$2"
            shift 2
            ;;
        *)
            log "Unknown fake status: ${2:-<none>}"
            exit 2
            ;;
    esac
fi

for ARG in "$@"; do
    case "$ARG" in
        verbose|--verbose|debug|--debug) ;;
        "") ;;
        *)
            log "Unknown parameter: $ARG"
            exit 2
            ;;
    esac
done

run_action_with_timeout() {
    /usr/bin/timeout -k "${ACTION_KILL_AFTER_SECONDS}s" \
        "${ACTION_TIMEOUT_SECONDS}s" "$0" "$1"
}

perform_self_healing() {
    RELEASE_RC=0
    RENEW_RC=0

    log "Starting DHCP self-healing attempt ${ATTEMPT_COUNT}"

    run_action_with_timeout --run-release >/dev/null 2>&1 || RELEASE_RC=$?

    if [ "$RELEASE_RC" -ne 0 ]; then
        log "DHCP release failed (exit=${RELEASE_RC})"
    fi

    /bin/sleep "$DHCP_WAIT_SECONDS"

    run_action_with_timeout --run-renew >/dev/null 2>&1 || RENEW_RC=$?

    if [ "$RENEW_RC" -ne 0 ]; then
        log "DHCP renew failed (exit=${RENEW_RC})"
    fi

    [ "$RELEASE_RC" -eq 0 ] && [ "$RENEW_RC" -eq 0 ]
}

handle_fake_down() {
    NOW_EPOCH="$(/bin/date '+%s')"
    NOW_TIMESTAMP="$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"

    if [ "$STATE_STATUS" != "down" ]; then
        STATE_STATUS="down"
        DOWN_SINCE_EPOCH="$NOW_EPOCH"
        ATTEMPT_COUNT=0
        COOLDOWN_UNTIL_EPOCH=0
        SELF_HEALING_DISABLED=0
        log "Fake internet down (timestamp=${NOW_TIMESTAMP})"
    fi

    if ! is_nonnegative_integer "$DOWN_SINCE_EPOCH" || [ "$DOWN_SINCE_EPOCH" -gt "$NOW_EPOCH" ]; then
        DOWN_SINCE_EPOCH="$NOW_EPOCH"
    fi

    if ! write_state; then
        log "Could not persist fake internet down state"
        return 1
    fi

    if [ "$SELF_HEALING_DISABLED" -eq 1 ]; then
        log "Fake self-healing is disabled after ${ATTEMPT_COUNT} failed attempts"
        return 0
    fi

    if [ "$ATTEMPT_COUNT" -ge "$MAX_ATTEMPTS" ]; then
        SELF_HEALING_DISABLED=1
        if ! write_state; then
            log "Could not persist disabled fake self-healing state"
            return 1
        fi
        log "Fake self-healing disabled after ${ATTEMPT_COUNT} failed attempts"
        return 0
    fi

    if [ "$COOLDOWN_UNTIL_EPOCH" -gt "$NOW_EPOCH" ]; then
        COOLDOWN_REMAINING=$((COOLDOWN_UNTIL_EPOCH - NOW_EPOCH))
        COOLDOWN_REMAINING_MINUTES=$(((COOLDOWN_REMAINING + 59) / 60))
        log "Fake cooldown hit (remaining=${COOLDOWN_REMAINING_MINUTES} minutes, attempts=${ATTEMPT_COUNT})"
        return 0
    fi

    ATTEMPT_COUNT=$((ATTEMPT_COUNT + 1))
    case "$ATTEMPT_COUNT" in
        1) COOLDOWN_SECONDS=300 ;;
        2) COOLDOWN_SECONDS=600 ;;
        3) COOLDOWN_SECONDS=900 ;;
        *) COOLDOWN_SECONDS=1200 ;;
    esac

    # Fake mode must exercise attempt/cooldown state without touching the WAN.
    COOLDOWN_UNTIL_EPOCH=$((NOW_EPOCH + COOLDOWN_SECONDS))
    log "Fake self-healing attempt ${ATTEMPT_COUNT}; no DHCP action performed (cooldown=${COOLDOWN_SECONDS}s)"
    if ! write_state; then
        log "Could not persist fake self-healing state"
        return 1
    fi

    return 0
}

STATE_STATUS="$(read_state_value STATUS)"
DOWN_SINCE_EPOCH="$(read_state_value DOWN_SINCE_EPOCH)"
ATTEMPT_COUNT="$(read_state_value ATTEMPT_COUNT)"
COOLDOWN_UNTIL_EPOCH="$(read_state_value COOLDOWN_UNTIL_EPOCH)"
SELF_HEALING_DISABLED="$(read_state_value SELF_HEALING_DISABLED)"

is_nonnegative_integer "$ATTEMPT_COUNT" || ATTEMPT_COUNT=0
is_nonnegative_integer "$COOLDOWN_UNTIL_EPOCH" || COOLDOWN_UNTIL_EPOCH=0
case "$SELF_HEALING_DISABLED" in
    0|1) ;;
    *) SELF_HEALING_DISABLED=0 ;;
esac

verbose_message "State: status=${STATE_STATUS:-unset}, down_since=${DOWN_SINCE_EPOCH:-unset}, attempts=${ATTEMPT_COUNT}, cooldown_until=${COOLDOWN_UNTIL_EPOCH}, self_healing_disabled=${SELF_HEALING_DISABLED}"

if [ "$FAKE_MODE" = "up" ]; then
    handle_internet_up
    exit $?
fi

if [ "$FAKE_MODE" = "down" ]; then
    handle_fake_down
    exit $?
fi

if check_connectivity; then
    handle_internet_up
    exit $?
fi

NOW_EPOCH="$(/bin/date '+%s')"
NOW_TIMESTAMP="$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"

if [ "$STATE_STATUS" != "down" ]; then
    STATE_STATUS="down"
    DOWN_SINCE_EPOCH="$NOW_EPOCH"
    ATTEMPT_COUNT=0
    COOLDOWN_UNTIL_EPOCH=0
    SELF_HEALING_DISABLED=0
    log "Internet down (gateway=${WAN_GW_IP:-unknown}, interface=${WAN_IF:-unknown}, timestamp=${NOW_TIMESTAMP})"
fi

if ! is_nonnegative_integer "$DOWN_SINCE_EPOCH" || [ "$DOWN_SINCE_EPOCH" -gt "$NOW_EPOCH" ]; then
    DOWN_SINCE_EPOCH="$NOW_EPOCH"
fi

if ! write_state; then
    log "Could not persist internet down state"
    exit 1
fi

DOWN_AGE_SECONDS=$((NOW_EPOCH - DOWN_SINCE_EPOCH))
if [ "$DOWN_AGE_SECONDS" -lt "$DOWN_THRESHOLD_SECONDS" ]; then
    verbose_message "Internet down for ${DOWN_AGE_SECONDS}s; threshold is ${DOWN_THRESHOLD_SECONDS}s; no self-healing yet"
    exit 0
fi

if [ "$SELF_HEALING_DISABLED" -eq 1 ]; then
    verbose_message "Self-healing is disabled after ${ATTEMPT_COUNT} failed attempts"
    exit 0
fi

if [ "$ATTEMPT_COUNT" -ge "$MAX_ATTEMPTS" ]; then
    SELF_HEALING_DISABLED=1
    if ! write_state; then
        log "Could not persist disabled self-healing state"
        exit 1
    fi
    log "Self-healing disabled after ${ATTEMPT_COUNT} failed attempts"
    exit 0
fi

if [ "$COOLDOWN_UNTIL_EPOCH" -gt "$NOW_EPOCH" ]; then
    COOLDOWN_REMAINING=$((COOLDOWN_UNTIL_EPOCH - NOW_EPOCH))
    COOLDOWN_REMAINING_MINUTES=$(((COOLDOWN_REMAINING + 59) / 60))
    log "Cooldown hit (remaining=${COOLDOWN_REMAINING_MINUTES} minutes, attempts=${ATTEMPT_COUNT})"
    exit 0
fi

ATTEMPT_COUNT=$((ATTEMPT_COUNT + 1))
case "$ATTEMPT_COUNT" in
    1) COOLDOWN_SECONDS=300 ;;
    2) COOLDOWN_SECONDS=600 ;;
    3) COOLDOWN_SECONDS=900 ;;
    *) COOLDOWN_SECONDS=1200 ;;
esac

# Persist both the attempt and its cooldown before changing the WAN. A killed
# action therefore cannot trigger an immediate new attempt on the next cron run.
COOLDOWN_UNTIL_EPOCH=$((NOW_EPOCH + COOLDOWN_SECONDS))
verbose_message "Starting self-healing attempt ${ATTEMPT_COUNT}; cooldown=${COOLDOWN_SECONDS}s"
if ! write_state; then
    log "Could not persist self-healing attempt state"
    exit 1
fi

perform_self_healing
ACTION_RC=$?
verbose_message "Self-healing actions completed with exit=${ACTION_RC}"

# Verify the result immediately. This also refreshes the gateway after DHCP renew.
NOW_EPOCH="$(/bin/date '+%s')"
if check_connectivity; then
    handle_internet_up
    exit $?
fi

COOLDOWN_UNTIL_EPOCH=$((NOW_EPOCH + COOLDOWN_SECONDS))
if [ "$ACTION_RC" -eq 0 ]; then
    log "Self-healing attempt failed: internet still down (attempt=${ATTEMPT_COUNT})"
else
    log "Self-healing attempt failed (attempt=${ATTEMPT_COUNT})"
fi

if [ "$ATTEMPT_COUNT" -ge "$MAX_ATTEMPTS" ]; then
    SELF_HEALING_DISABLED=1
    log "Self-healing disabled after ${ATTEMPT_COUNT} failed attempts"
fi

if ! write_state; then
    log "Could not persist cooldown state"
    exit 1
fi

exit 0
