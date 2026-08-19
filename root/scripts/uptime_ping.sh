#!/bin/sh

SECRETS_FILE="/usr/local/etc/pfsense-script-secrets.conf"

if [ ! -r "$SECRETS_FILE" ]; then
    /usr/bin/logger -t uptime-ping "Missing secrets configuration"
    exit 1
fi

. "$SECRETS_FILE"
: "${HC_PING_UPTIME_URL:?Missing HC_PING_UPTIME_URL}"

HEALTHCHECK_URL="$HC_PING_UPTIME_URL"

HOST="$(/bin/hostname)"
NOW_UTC="$(/bin/date -u +"%Y-%m-%dT%H:%M:%SZ")"
UPTIME="$(/usr/bin/uptime)"

BODY="host=${HOST}
status=ok
time_utc=${NOW_UTC}
uptime=${UPTIME}"

# Send normal OK ping to Healthchecks.io
/usr/local/bin/curl -fsS \
    --max-time 10 \
    --retry 2 \
    --data-raw "$BODY" \
    "$HEALTHCHECK_URL" >/dev/null 2>&1

exit $?
