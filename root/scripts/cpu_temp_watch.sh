#!/bin/sh

SECRETS_FILE="/usr/local/etc/pfsense-script-secrets.conf"

if [ ! -r "$SECRETS_FILE" ]; then
    /usr/bin/logger -t cpu-temp-watch "Missing secrets configuration"
    exit 1
fi

. "$SECRETS_FILE"
: "${HC_PING_TEMP_URL:?Missing HC_PING_TEMP_URL}"

# === Settings ===
HEALTHCHECK_URL="$HC_PING_TEMP_URL"
WARN_C="40"
CLEAR_C="32"

STATE_FILE="/tmp/cpu_temp_watch.state"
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

send_healthcheck_ok() {
    BODY="$1"

    /usr/local/bin/curl -fsS \
        --max-time 10 \
        --retry 2 \
        --data-raw "$BODY" \
        "$HEALTHCHECK_URL" >/dev/null 2>&1
}

send_healthcheck_fail() {
    BODY="$1"

    /usr/local/bin/curl -fsS \
        --max-time 10 \
        --retry 2 \
        --data-raw "$BODY" \
        "${HEALTHCHECK_URL}/fail" >/dev/null 2>&1
}

get_cpu_temp() {
    /sbin/sysctl -a 2>/dev/null | /usr/bin/awk '
        /dev\.cpu\.[0-9]+\.temperature/ {
            t = $2
            gsub("C", "", t)
            if (!found || t + 0 > max) {
                max = t + 0
            }
            found = 1
        }
        END {
            if (found) {
                printf "%.1f", max
            } else {
                exit 1
            }
        }'
}

TEMP="$(get_cpu_temp)"
NOW_UTC="$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")"

if [ -z "$TEMP" ]; then
    MSG="pfSense ${HOST}: CPU temperature could not be read"

    BODY="host=${HOST}
status=error
message=cpu_temperature_could_not_be_read
time_utc=${NOW_UTC}"

    send_healthcheck_fail "$BODY"
    notify_pfsense "$MSG"

    exit 0
fi

IS_HIGH="$(/usr/bin/awk -v temp="$TEMP" -v warn="$WARN_C" 'BEGIN { print (temp >= warn) ? 1 : 0 }')"
IS_CLEAR="$(/usr/bin/awk -v temp="$TEMP" -v clear="$CLEAR_C" 'BEGIN { print (temp <= clear) ? 1 : 0 }')"

STATE="$(/bin/cat "$STATE_FILE" 2>/dev/null)"

if [ "$IS_HIGH" = "1" ]; then
    BODY="host=${HOST}
cpu_temp_c=${TEMP}
status=high
warn_c=${WARN_C}
clear_c=${CLEAR_C}
time_utc=${NOW_UTC}"

    send_healthcheck_fail "$BODY"

    if [ "$STATE" != "high" ]; then
        MSG="pfSense ${HOST}: CPU temperature is high: ${TEMP}°C, threshold ${WARN_C}°C"
        notify_pfsense "$MSG"
        echo "high" > "$STATE_FILE"
    fi

    exit 0
fi

if [ "$IS_CLEAR" = "1" ]; then
    if [ "$STATE" = "high" ]; then
        MSG="pfSense ${HOST}: CPU temperature back to normal: ${TEMP}°C"
        notify_pfsense "$MSG"
        /bin/rm -f "$STATE_FILE"
    fi
fi

BODY="host=${HOST}
cpu_temp_c=${TEMP}
status=ok
warn_c=${WARN_C}
clear_c=${CLEAR_C}
time_utc=${NOW_UTC}"

send_healthcheck_ok "$BODY"

exit 0
