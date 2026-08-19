#!/bin/sh

SECRETS_FILE="/usr/local/etc/pfsense-script-secrets.conf"

if [ ! -r "$SECRETS_FILE" ]; then
    /usr/bin/logger -t nut-healthcheck "Missing secrets configuration"
    exit 1
fi

. "$SECRETS_FILE"
: "${HC_PING_UPS_URL:?Missing HC_PING_UPS_URL}"

PING_URL="$HC_PING_UPS_URL"
DIRECT_FAIL=true

UPSC="/usr/local/bin/upsc"
CURL="/usr/local/bin/curl"
LOGGER="/usr/bin/logger"
DATE="/bin/date"

TIMESTAMP=$($DATE '+%Y-%m-%d %H:%M:%S')

STATUS=$($UPSC ups@localhost ups.status 2>/dev/null)
RESULT=$?

send_ping()
{
    BODY="$1"

    $CURL \
        --silent \
        --show-error \
        --fail \
        --max-time 10 \
        --data-raw "$BODY" \
        "$PING_URL" >/dev/null 2>&1
}

send_fail()
{
    BODY="$1"

    $CURL \
        --silent \
        --show-error \
        --fail \
        --max-time 10 \
        --data-raw "$BODY" \
        "${PING_URL}/fail" >/dev/null 2>&1
}

if [ "$RESULT" -ne 0 ] || [ -z "$STATUS" ]; then
    MESSAGE="status=UNAVAILABLE
timestamp=$TIMESTAMP"

    $LOGGER -t nut-healthcheck \
        "NUT health check failed: unable to retrieve UPS status"

    if [ "$DIRECT_FAIL" = "true" ]; then
        send_fail "$MESSAGE"
    fi

    exit 1
fi

case "$STATUS" in
    *OL*|*OB*)
        MESSAGE="status=$STATUS
timestamp=$TIMESTAMP"

        if ! send_ping "$MESSAGE"; then
            $LOGGER -t nut-healthcheck \
                "Failed to send Healthchecks.io ping"
            exit 1
        fi
        ;;

    *)
        MESSAGE="status=$STATUS
timestamp=$TIMESTAMP"

        $LOGGER -t nut-healthcheck \
            "NUT health check failed: unexpected UPS status: $STATUS"

        if [ "$DIRECT_FAIL" = "true" ]; then
            send_fail "$MESSAGE"
        fi

        exit 1
        ;;
esac

exit 0
