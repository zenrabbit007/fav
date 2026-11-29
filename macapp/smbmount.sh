#!/bin/sh
# Keeps the SMB share mounted. Run by com.max.smbmount on network changes,
# or by hand - it is a one-shot command either way.
#
# macOS treats an SMB share as a network filesystem: when the TCP session dies
# (Wi-Fi drop, sleep, server reboot) the mount is either ejected - and nothing
# remounts it - or left behind in a dead state where every process that touches
# it (Finder included) blocks in the kernel for up to kern_hard_deadtimer,
# 600 seconds by default. Both cases are handled here:
#
#   * a mount that stops answering is force-unmounted, so Finder stops waiting
#     on it instead of beachballing for ten minutes;
#   * a missing mount is re-created through Finder with the password from the
#     login Keychain, so it never stops to ask;
#   * only one run is ever in flight and failed attempts back off, so a server
#     that is away cannot build up a queue of Finder mount requests.
#
# The password comes from the login Keychain item Finder saved for the server
# (read by /usr/bin/security, which is already trusted) and is handed to
# Finder in the URL.
#
# usage: smbmount.sh <share-url> <mount-point> [--status]
#        (share and mount point are passed by the agent; see install-smbmount.sh)
#        --status only reports what it finds and changes nothing.

set -u

usage() {
    echo "usage: smbmount.sh <smb://user@host/share> <mount-point> [--status]" >&2
    exit 2
}

[ "$#" -ge 2 ] || usage

SHARE="$1"
MOUNT="$2"
MODE="${3:-}"

# /tmp and /var/... are symlinks; mount reports the resolved path.
if [ -d "$MOUNT" ]; then
    MOUNT="$(cd "$MOUNT" 2>/dev/null && pwd -P)" || MOUNT="$2"
    [ -n "$MOUNT" ] || MOUNT="$2"
fi

REST="${SHARE#smb://}"
AUTHORITY="${REST%%/*}"
VOLUME="/${REST#*/}"
case "$AUTHORITY" in
    *@*) ACCOUNT="${AUTHORITY%%@*}"; HOST="${AUTHORITY#*@}" ;;
    *)   ACCOUNT="";                  HOST="$AUTHORITY" ;;
esac

SUPPORT="${HOME:-/tmp}/Library/Application Support/Fav"
LOCK="$SUPPORT/smbmount.lock"
BACKOFF="$SUPPORT/smbmount.backoff"
# A credential item of our own. Finder rewrites the "server" item it saved every
# time it mounts, which drops the trust that let /usr/bin/security read it - so
# the old item starts prompting. Ours is never touched by Finder.
CRED_SERVICE="com.max.fav.smb"

log() { printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

# Run a command under a wall-clock limit. A filesystem call on a dead mount
# blocks in the kernel and cannot be signalled, so the limit is enforced by
# watching the child instead of waiting on it; the child is released when the
# force-unmount below makes the kernel call return. Returns 124 on timeout.
bounded() {
    _secs=$1
    shift
    "$@" >/dev/null 2>&1 &
    _child=$!
    _ticks=$((_secs * 4))
    while [ "$_ticks" -gt 0 ]; do
        kill -0 "$_child" 2>/dev/null || break
        sleep 0.25
        _ticks=$((_ticks - 1))
    done
    if [ "$_ticks" -gt 0 ]; then
        wait "$_child"
        return $?
    fi
    # Do not wait: a child wedged in a kernel call ignores SIGKILL until the
    # mount is released, and waiting for it would stall this run for minutes.
    # Dropping it from the job table keeps the shell from reporting it as a
    # failure - the run will be judged by its own log line instead.
    disown 2>/dev/null || true
    kill -9 "$_child" 2>/dev/null
    return 124
}

# Print the path where this share is mounted, if it is mounted anywhere.
share_mount() {
    /sbin/mount | /usr/bin/awk -v host="$HOST" -v vol="$VOLUME" '
        function urldecode(s) {
            gsub(/%24/, "$", s)
            gsub(/%20/, " ", s)
            gsub(/%25/, "%", s)
            return s
        }
        {
            src = $0
            sub(/ on .*/, "", src)
            sub(/^\/\//, "", src)
            path = src
            sub(/^.*\//, "", path)
            path = urldecode(path)
            server = src
            sub(/\/.*$/, "", server)
            sub(/^.*@/, "", server)
            if (server == host && "/" path == vol) {
                mp = $0
                sub(/^.* on /, "", mp)
                sub(/ \(.*$/, "", mp)
                print mp
                exit
            }
        }'
}

# A healthy mount answers a filesystem call immediately; a dead one never does.
# Attribute reads are the only cheap call smbfs does not answer from its cache -
# stat, readdir and statfs all return stale data for a wedged session, so they
# would happily report a dead mount as healthy. One slow reply is not enough to
# condemn a mount - a spun-down disk can take seconds - so mount_healthy below
# requires two failures in a row.
mount_alive() {
    bounded 5 /usr/bin/xattr -l "$1"
    # Only a timeout means the share is not answering; an error from xattr means
    # the server answered, just not with attributes we may read.
    [ $? -ne 124 ]
}
mount_healthy() { mount_alive "$1" || mount_alive "$1"; }

force_unmount() {
    _mp="$1"
    log "force-unmounting ${_mp}"
    bounded 20 /usr/sbin/diskutil unmount force "$_mp"
    /sbin/mount | /usr/bin/grep -qF " on ${_mp} " || return 0
    bounded 20 /sbin/umount -f "$_mp"
    /sbin/mount | /usr/bin/grep -qF " on ${_mp} " && return 1
    return 0
}

# True while an earlier failure is still in its cool-down period.
cooling_down() {
    [ -f "$BACKOFF" ] || return 1
    _until=$(/bin/cat "$BACKOFF" 2>/dev/null)
    case "$_until" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_until" -gt "$(/bin/date +%s)" ]
}

defer() { /bin/echo $(( $(/bin/date +%s) + $1 )) > "$BACKOFF" 2>/dev/null; }
clear_defer() { /bin/rm -f "$BACKOFF"; }

# Print the share password stored by install-smbmount.sh, or nothing. Bounded
# because a Keychain item whose trust was revoked turns the read into a modal
# prompt, and a background agent must never leave one of those on screen.
stored_password() {
    _out="$SUPPORT/.password.$$"
    /bin/rm -f "$_out"
    if [ -n "$ACCOUNT" ]; then
        /usr/bin/security find-generic-password -s "$CRED_SERVICE" -a "$ACCOUNT" -w >"$_out" 2>/dev/null &
    else
        /usr/bin/security find-generic-password -s "$CRED_SERVICE" -w >"$_out" 2>/dev/null &
    fi
    _pid=$!
    _n=20
    while [ "$_n" -gt 0 ]; do
        kill -0 "$_pid" 2>/dev/null || break
        sleep 0.25
        _n=$((_n - 1))
    done
    if [ "$_n" -eq 0 ]; then
        disown 2>/dev/null || true
        kill -9 "$_pid" 2>/dev/null
        /bin/rm -f "$_out"
        return 1
    fi
    wait "$_pid" 2>/dev/null || { /bin/rm -f "$_out"; return 1; }
    /bin/cat "$_out"
    /bin/rm -f "$_out"
    return 0
}

if [ "$MODE" = "--status" ]; then
    MOUNTED="$(share_mount)"
    if [ -z "$MOUNTED" ]; then
        echo "not mounted"
        exit 1
    fi
    if mount_alive "$MOUNTED"; then
        echo "mounted at ${MOUNTED}, answering"
        exit 0
    fi
    echo "mounted at ${MOUNTED}, NOT answering"
    exit 1
fi

/bin/mkdir -p "$SUPPORT" 2>/dev/null

# One attempt at a time. A run stuck on a dead mount must not lock us out for
# good, so a lock older than five minutes is dropped.
if ! /bin/mkdir "$LOCK" 2>/dev/null; then
    /usr/bin/find "$LOCK" -maxdepth 0 -mmin +5 -exec /bin/rmdir {} \; 2>/dev/null
    /bin/mkdir "$LOCK" 2>/dev/null || exit 0
fi
trap '/bin/rmdir "$LOCK" 2>/dev/null' EXIT INT TERM HUP

MOUNTED="$(share_mount)"
if [ -n "$MOUNTED" ]; then
    if mount_healthy "$MOUNTED"; then
        # A second copy of the share (Finder names the extra one data-1) would
        # leave the app pointing at a path that no longer exists.
        [ "$MOUNTED" = "$MOUNT" ] || log "mounted at ${MOUNTED}, but ${MOUNT} was expected"
        exit 0
    fi
    log "mount at ${MOUNTED} stopped answering; unmounting it so Finder is released"
    if ! force_unmount "$MOUNTED"; then
        log "could not unmount ${MOUNTED}; will retry"
        defer 120
        exit 0
    fi
fi

if /sbin/mount | /usr/bin/grep -qF " on ${MOUNT} "; then
    log "another volume is mounted at ${MOUNT}; skipping"
    exit 0
fi

# A leftover directory with local files would be shadowed by the mount.
if [ -d "$MOUNT" ] && [ -n "$(/bin/ls -A "$MOUNT" 2>/dev/null)" ]; then
    log "${MOUNT} exists and is not empty; refusing to mount over it"
    exit 0
fi

# Finder shows "There was a problem connecting" for every attempt against a
# dead server, so check the SMB port first.
/usr/bin/nc -z -G 2 "$HOST" 445 >/dev/null 2>&1 || exit 0

cooling_down && exit 0

PASS="$(stored_password || true)"
if [ -z "$PASS" ]; then
    log "no stored password for ${ACCOUNT:-$HOST}; Finder will have to ask for one"
fi
# Percent-encode the characters that would break the URL.
ENCODED="$(printf '%s' "$PASS" \
    | sed -e 's/%/%25/g' -e 's/@/%40/g' -e 's/:/%3A/g' -e 's/\//%2F/g' \
          -e 's/?/%3F/g' -e 's/#/%23/g' -e 's/&/%26/g' -e 's/+/%2B/g' -e 's/ /%20/g')"

AUTH=""
[ -n "$ACCOUNT" ] && [ -n "$PASS" ] && AUTH="${ACCOUNT}:${ENCODED}@"

log "mounting ${SHARE}"
# open hands the URL to Finder and returns straight away; if Finder itself is
# wedged the hand-off blocks, and a killed hand-off counts as a failed attempt.
if ! bounded 10 /usr/bin/open -g "smb://${AUTH}${HOST}${VOLUME}"; then
    log "Finder did not take the mount request; backing off"
    defer 600
    exit 0
fi

i=0
while [ "$i" -lt 24 ]; do
    MOUNTED="$(share_mount)"
    [ -n "$MOUNTED" ] && break
    sleep 0.5
    i=$((i + 1))
done

if [ -z "$MOUNTED" ]; then
    log "mount did not appear within 12 s; backing off"
    defer 600
    exit 0
fi

if ! mount_healthy "$MOUNTED"; then
    log "mounted at ${MOUNTED} but not answering; unmounting it"
    force_unmount "$MOUNTED" || defer 120
    exit 0
fi

clear_defer
if [ "$MOUNTED" = "$MOUNT" ]; then
    log "mounted at ${MOUNT}"
else
    log "mounted at ${MOUNTED}, but ${MOUNT} was expected"
fi
