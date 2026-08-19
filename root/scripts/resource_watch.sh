#!/bin/sh

# === Thresholds, percent ===
MEM_WARN_PCT=80
SWAP_WARN_PCT=80
TMP_WARN_PCT=80
VAR_WARN_PCT=80

# Reset/clear when value is below this percent of the warning threshold.
# Example: 80 * 80 / 100 = 64
CLEAR_FACTOR_PCT=80

STATE_DIR="/tmp/pfsense_resource_watch"
HOST="$(/bin/hostname)"

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin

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

calc_clear_pct() {
    WARN="$1"
    echo $((WARN * CLEAR_FACTOR_PCT / 100))
}

get_sysctl_num() {
    /sbin/sysctl -n "$1" 2>/dev/null | /usr/bin/awk '{ print int($1) }'
}

get_memory_usage() {
    PAGE_SIZE="$(get_sysctl_num vm.stats.vm.v_page_size)"
    PAGE_COUNT="$(get_sysctl_num vm.stats.vm.v_page_count)"
    ACTIVE_COUNT="$(get_sysctl_num vm.stats.vm.v_active_count)"
    WIRE_COUNT="$(get_sysctl_num vm.stats.vm.v_wire_count)"
    LAUNDRY_COUNT="$(get_sysctl_num vm.stats.vm.v_laundry_count)"

    [ -z "$PAGE_SIZE" ] && PAGE_SIZE=0
    [ -z "$PAGE_COUNT" ] && PAGE_COUNT=0
    [ -z "$ACTIVE_COUNT" ] && ACTIVE_COUNT=0
    [ -z "$WIRE_COUNT" ] && WIRE_COUNT=0
    [ -z "$LAUNDRY_COUNT" ] && LAUNDRY_COUNT=0

    USED_PAGES=$((ACTIVE_COUNT + WIRE_COUNT + LAUNDRY_COUNT))
    TOTAL_MIB=$((PAGE_COUNT * PAGE_SIZE / 1048576))
    USED_MIB=$((USED_PAGES * PAGE_SIZE / 1048576))

    if [ "$TOTAL_MIB" -le 0 ]; then
        echo "0 0"
        return
    fi

    PCT=$(((USED_MIB * 100 + TOTAL_MIB / 2) / TOTAL_MIB))
    echo "$PCT $TOTAL_MIB"
}

get_swap_usage() {
    /usr/sbin/swapinfo -m 2>/dev/null | /usr/bin/awk '
        /^Total/ {
            total = $2 + 0
            used = $3 + 0

            if (total <= 0) {
                print "0 0"
            } else {
                printf "%d %d\n", int((used * 100 / total) + 0.5), total
            }

            found = 1
        }
        END {
            if (!found) {
                print "0 0"
            }
        }'
}

get_disk_usage() {
    MOUNT="$1"

    /bin/df -m -P "$MOUNT" 2>/dev/null | /usr/bin/awk '
        NR == 2 {
            pct = $5
            gsub("%", "", pct)
            total = $2 + 0

            printf "%d %d\n", pct + 0, total
            found = 1
        }
        END {
            if (!found) {
                print "0 0"
            }
        }'
}

append_triggered() {
    LABEL="$1"

    if [ -z "$TRIGGERED" ]; then
        TRIGGERED="$LABEL"
    else
        TRIGGERED="${TRIGGERED}, ${LABEL}"
    fi
}

check_metric() {
    KEY="$1"
    LABEL="$2"
    PCT="$3"
    WARN="$4"
    CLEAR="$5"

    STATE_FILE="${STATE_DIR}/${KEY}.state"

    if [ "$PCT" -ge "$WARN" ]; then
        if [ ! -f "$STATE_FILE" ]; then
            append_triggered "$LABEL"
            echo "$PCT" > "$STATE_FILE"
        fi
    elif [ "$PCT" -lt "$CLEAR" ]; then
        /bin/rm -f "$STATE_FILE"
    fi
}

mkdir -p "$STATE_DIR"

# === Read values ===
MEM_DATA="$(get_memory_usage)"
SWAP_DATA="$(get_swap_usage)"
TMP_DATA="$(get_disk_usage /tmp)"
VAR_DATA="$(get_disk_usage /var)"

MEM_PCT="${MEM_DATA%% *}"
MEM_TOTAL_MIB="${MEM_DATA##* }"

SWAP_PCT="${SWAP_DATA%% *}"
SWAP_TOTAL_MIB="${SWAP_DATA##* }"

TMP_PCT="${TMP_DATA%% *}"
TMP_TOTAL_MIB="${TMP_DATA##* }"

VAR_PCT="${VAR_DATA%% *}"
VAR_TOTAL_MIB="${VAR_DATA##* }"

# === Clear thresholds ===
MEM_CLEAR_PCT="$(calc_clear_pct "$MEM_WARN_PCT")"
SWAP_CLEAR_PCT="$(calc_clear_pct "$SWAP_WARN_PCT")"
TMP_CLEAR_PCT="$(calc_clear_pct "$TMP_WARN_PCT")"
VAR_CLEAR_PCT="$(calc_clear_pct "$VAR_WARN_PCT")"

TRIGGERED=""

check_metric "memory" "Minnesanvändning" "$MEM_PCT" "$MEM_WARN_PCT" "$MEM_CLEAR_PCT"
check_metric "swap" "SWAP usage" "$SWAP_PCT" "$SWAP_WARN_PCT" "$SWAP_CLEAR_PCT"
check_metric "tmp" "Diskutrymme /tmp" "$TMP_PCT" "$TMP_WARN_PCT" "$TMP_CLEAR_PCT"
check_metric "var" "Diskutrymme /var" "$VAR_PCT" "$VAR_WARN_PCT" "$VAR_CLEAR_PCT"

if [ -n "$TRIGGERED" ]; then
    MSG="pfSense ${HOST}: gränsvärde överskridet: ${TRIGGERED}

Minnesanvändning: ${MEM_PCT} % av ${MEM_TOTAL_MIB} MiB
SWAP usage: ${SWAP_PCT} % av ${SWAP_TOTAL_MIB} MiB
Diskutrymme /tmp: ${TMP_PCT} % av ${TMP_TOTAL_MIB} MiB
Diskutrymme /var: ${VAR_PCT} % av ${VAR_TOTAL_MIB} MiB"

    notify_pfsense "$MSG"
fi

exit 0