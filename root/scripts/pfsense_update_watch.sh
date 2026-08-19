#!/bin/sh

LOCK_DIR="/tmp/pfsense_update_watch.lock"
HOST="$(/bin/hostname)"
CURRENT_VERSION="$(/bin/cat /etc/version 2>/dev/null | /usr/bin/head -n 1)"

PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin

FORCE_NOTIFY=0
if [ "$1" = "--force" ]; then
    FORCE_NOTIFY=1
fi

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

extract_available_version() {
    printf "%s\n" "$1" | /usr/bin/awk '
        BEGIN { IGNORECASE = 1 }
        /available|new version|upgrade|upgraded|pfSense:/ {
            for (i = 1; i <= NF; i++) {
                v = $i
                gsub(/[,;:()<>]/, "", v)

                if (v ~ /^[0-9]+([._][0-9]+)+([-_A-Za-z0-9.]*)?$/) {
                    print v
                    exit
                }
            }
        }'
}

send_status_notification() {
    TITLE="$1"
    AVAILABLE_VERSION="$2"
    EXTRA="$3"

    if [ -z "$AVAILABLE_VERSION" ]; then
        AVAILABLE_VERSION="Ingen hittad"
    fi

    MSG="pfSense ${HOST}: ${TITLE}

Installerad version: ${CURRENT_VERSION}
Tillgänglig version: ${AVAILABLE_VERSION}

${EXTRA}"

    notify_pfsense "$MSG"
}

# Prevent overlapping runs
if ! /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    exit 0
fi

trap '/bin/rmdir "$LOCK_DIR" 2>/dev/null' 0 1 2 15

if [ ! -x /usr/local/sbin/pfSense-upgrade ]; then
    send_status_notification \
        "kunde inte kontrollera uppdateringar" \
        "" \
        "Fel: /usr/local/sbin/pfSense-upgrade saknas eller är inte körbar."

    exit 0
fi

OUTPUT="$(/usr/local/sbin/pfSense-upgrade -d -c 2>&1)"
RC="$?"

HAS_ERROR="$(printf "%s\n" "$OUTPUT" | /usr/bin/grep -Eiq '(^ERROR:|Unable to|failed|No active remote repositories|Error updating repositories|pkg-static:.*error)' && echo 1 || echo 0)"

HAS_UPDATE="$(printf "%s\n" "$OUTPUT" | /usr/bin/grep -Eiq '(new version.*available|version .*available|available update|update.*available|upgrade.*available|Installed packages to be UPGRADED|pfSense: .* ->)' && echo 1 || echo 0)"

AVAILABLE_VERSION="$(extract_available_version "$OUTPUT")"

if [ "$RC" -ne 0 ] || [ "$HAS_ERROR" = "1" ]; then
    ERROR_SUMMARY="$(printf "%s\n" "$OUTPUT" | /usr/bin/tail -n 12)"

    send_status_notification \
        "kunde inte kontrollera om systemet är uppdaterat" \
        "$AVAILABLE_VERSION" \
        "Fel vid update-check.

Senaste output:
${ERROR_SUMMARY}"

    exit 0
fi

if [ "$HAS_UPDATE" = "1" ]; then
    if [ -z "$AVAILABLE_VERSION" ]; then
        AVAILABLE_VERSION="Okänd version"
    fi

    send_status_notification \
        "ny pfSense-version finns tillgänglig" \
        "$AVAILABLE_VERSION" \
        "Uppdatera via:
System → Update

Tips: ta backup av konfigurationen innan uppdatering."

    exit 0
fi

if [ "$FORCE_NOTIFY" = "1" ]; then
    send_status_notification \
        "systemet verkar vara uppdaterat" \
        "" \
        "Ingen tillgänglig uppdatering hittades vid kontrollen."

    exit 0
fi

exit 0