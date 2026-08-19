#!/bin/sh

SECRETS_FILE="/usr/local/etc/pfsense-script-secrets.conf"

if [ ! -r "$SECRETS_FILE" ]; then
    /usr/bin/logger -t nut-onbattery "Missing secrets configuration"
    exit 1
fi

. "$SECRETS_FILE"
: "${HC_PING_UPS_URL:?Missing HC_PING_UPS_URL}"

PING_URL="$HC_PING_UPS_URL"

UPSC="/usr/local/bin/upsc"
CURL="/usr/local/bin/curl"
DATE="/bin/date"

STATUS=$($UPSC ups@localhost ups.status 2>/dev/null) || exit 0

case "$STATUS" in
    *OB*)
        ;;
    *)
        exit 0
        ;;
esac

CHARGE=$($UPSC ups@localhost battery.charge 2>/dev/null)
RUNTIME=$($UPSC ups@localhost battery.runtime 2>/dev/null)
TIMESTAMP=$($DATE '+%Y-%m-%d %H:%M:%S')

[ -n "$CHARGE" ] || CHARGE="unknown"
[ -n "$RUNTIME" ] || RUNTIME="unknown"

if [ "$RUNTIME" != "unknown" ]; then
    RUNTIME_MIN=$((RUNTIME / 60))
    RUNTIME_TEXT="${RUNTIME_MIN} minutes"
else
    RUNTIME_TEXT="unknown"
fi

BODY="status=$STATUS
charge=${CHARGE}%
runtime=$RUNTIME_TEXT
timestamp=$TIMESTAMP"

$CURL \
    --silent \
    --show-error \
    --fail \
    --max-time 10 \
    --data-raw "$BODY" \
    "$PING_URL" >/dev/null 2>&1

exit 0
