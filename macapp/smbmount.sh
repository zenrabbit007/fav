#!/bin/sh
# Keeps the SMB share mounted. Run by com.max.smbmount once a minute.
#
# macOS treats an SMB share as a network filesystem: when the TCP session
# dies (Wi-Fi drop, sleep, server reboot) the mount is ejected and nothing
# remounts it. This script closes that gap. It stays silent when the share is
# already mounted or the server is unreachable, so a laptop off the LAN never
# throws a Finder alert.
#
# The password comes from the login Keychain item Finder saved for the server
# (read by /usr/bin/security, which is already trusted) and is handed to
# Finder in the URL, so the mount never stops to ask for it.
#
# usage: smbmount.sh <share-url> <mount-point>
#        (both are passed by the agent; see install-smbmount.sh)

set -u

if [ "$#" -lt 2 ]; then
    echo "usage: smbmount.sh <smb://user@host/share> <mount-point>" >&2
    exit 2
fi

SHARE="$1"
MOUNT="$2"

REST="${SHARE#smb://}"
AUTHORITY="${REST%%/*}"
VOLUME="/${REST#*/}"
case "$AUTHORITY" in
    *@*) ACCOUNT="${AUTHORITY%%@*}"; HOST="${AUTHORITY#*@}" ;;
    *)   ACCOUNT="";                  HOST="$AUTHORITY" ;;
esac

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

# Any live session of this share counts, wherever macOS happened to mount it.
if mount | grep -Eq "//[^ ]*@?${HOST}${VOLUME} on "; then exit 0; fi

if mount | grep -qF " on ${MOUNT} ("; then
    log "another volume is mounted at ${MOUNT}; skipping"
    exit 0
fi

# A leftover directory with local files would be shadowed by the mount.
if [ -d "$MOUNT" ] && [ -n "$(ls -A "$MOUNT" 2>/dev/null)" ]; then
    log "${MOUNT} exists and is not empty; refusing to mount over it"
    exit 0
fi

# Finder shows "There was a problem connecting" for every attempt against a
# dead server, so check the SMB port first.
/usr/bin/nc -z -G 2 "$HOST" 445 >/dev/null 2>&1 || exit 0

PASS=""
if [ -n "$ACCOUNT" ]; then
    PASS="$(/usr/bin/security find-internet-password -s "$HOST" -a "$ACCOUNT" -w 2>/dev/null | tr -d '\n')"
fi
[ -n "$PASS" ] || PASS="$(/usr/bin/security find-internet-password -s "$HOST" -w 2>/dev/null | tr -d '\n')"
if [ -z "$PASS" ]; then
    log "no Keychain password for ${HOST}; cannot mount without prompting"
    exit 0
fi
# Percent-encode the characters that would break the URL.
ENCODED="$(printf '%s' "$PASS" \
    | sed -e 's/%/%25/g' -e 's/@/%40/g' -e 's/:/%3A/g' -e 's/\//%2F/g' \
          -e 's/?/%3F/g' -e 's/#/%23/g' -e 's/&/%26/g' -e 's/+/%2B/g' -e 's/ /%20/g')"

AUTH=""
[ -n "$ACCOUNT" ] && AUTH="${ACCOUNT}:${ENCODED}@"

log "mounting $SHARE"
/usr/bin/open -g "smb://${AUTH}${HOST}${VOLUME}" || { log "open failed"; exit 0; }

i=0
while [ "$i" -lt 20 ]; do
    if mount | grep -qF " on ${MOUNT} "; then log "mounted at ${MOUNT}"; exit 0; fi
    sleep 0.5
    i=$((i + 1))
done

if mount | grep -Eq "//[^ ]*@?${HOST}${VOLUME} on "; then
    log "mounted, but not at ${MOUNT}"
else
    log "mount did not appear"
fi
