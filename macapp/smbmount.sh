#!/bin/sh
# Keeps the SMB share mounted. Run by com.max.smbmount once a minute.
#
# macOS treats an SMB share as a network filesystem: when the TCP session
# dies (Wi-Fi drop, sleep, server reboot) the mount is ejected and nothing
# remounts it. This script closes that gap. It stays silent when the share is
# already mounted or the server is unreachable, so a laptop off the LAN never
# throws a Finder alert.
#
# usage: smbmount.sh [share-url] [mount-point]

set -u

SHARE="${1:-smb://user@fileserver/data}"
MOUNT="${2:-/Volumes/data}"
URL="//${SHARE#smb://}"
SERVER="$(printf '%s' "$SHARE" | sed -E 's#^smb://([^@/]*@)?##; s#/.*$##')"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

mounted() { mount | grep -qF "$URL on "; }

mounted && exit 0

# Something is already mounted at the path (a second session of the same
# share, or another volume): leave it alone.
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
/usr/bin/nc -z -G 2 "$SERVER" 445 >/dev/null 2>&1 || exit 0

log "mounting $SHARE"
/usr/bin/open -g "$SHARE" || { log "open failed"; exit 0; }

i=0
while [ "$i" -lt 20 ]; do
    mounted && { log "mounted"; exit 0; }
    sleep 0.5
    i=$((i + 1))
done
log "mount did not appear"
