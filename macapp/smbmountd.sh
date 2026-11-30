#!/bin/sh
# The remount agent: keeps the SMB share mounted, driven by network changes.
#
# It runs smbmount.sh once at start, then again on every reachability change for
# the host, and again whenever the stream has been silent for HEARTBEAT seconds.
# A session that dies while the network is unchanged (server reboot, smbd
# restart) emits no event at all, so that quiet timeout is what notices it -
# one bounded read, no second process and no second launchd job.
#
# smbmount.sh stays a plain one-shot command: run it by hand, or with --status,
# and it behaves exactly as it does here.
#
# usage: smbmountd.sh <share-url> <mount-point>

set -u

if [ "$#" -lt 2 ]; then
    echo "usage: smbmountd.sh <smb://user@host/share> <mount-point>" >&2
    exit 2
fi

SHARE="$1"
MOUNT="$2"

REST="${SHARE#smb://}"
AUTHORITY="${REST%%/*}"
case "$AUTHORITY" in
    *@*) HOST="${AUTHORITY#*@}" ;;
    *)   HOST="$AUTHORITY" ;;
esac

DIR="$(cd "$(dirname "$0")" && pwd)"
CHECK="$DIR/smbmount.sh"
# Seconds of silence before the check runs anyway. A healthy mount costs one
# xattr round trip per beat, and the worst case recovery is one beat instead of
# the next network change.
HEARTBEAT=60
FIFO="${TMPDIR:-/tmp}/smbmountd.$$"

log() { printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

if [ ! -f "$CHECK" ]; then
    log "missing ${CHECK}"
    exit 1
fi

CHILD=""
stop_stream() {
    # `exec` makes its redirections permanent, so a bare `2>/dev/null` here
    # would send every later log line to /dev/null; the group keeps it local.
    { exec 3<&-; } 2>/dev/null
    if [ -n "$CHILD" ]; then
        disown 2>/dev/null || true
        kill -9 "$CHILD" 2>/dev/null
        CHILD=""
    fi
    /bin/rm -f "$FIFO"
}

# scutil -W -r streams a line per reachability change and never exits by itself.
# The fifo keeps it readable without a pipeline, which would leave it orphaned
# when this script is stopped.
start_stream() {
    /bin/rm -f "$FIFO"
    if ! /usr/bin/mkfifo "$FIFO"; then
        return 1
    fi
    /usr/sbin/scutil -W -r "$HOST" >"$FIFO" 2>/dev/null &
    CHILD=$!
    if ! exec 3<"$FIFO"; then
        stop_stream
        return 1
    fi
    return 0
}

stream_alive() { [ -n "$CHILD" ] && kill -0 "$CHILD" 2>/dev/null; }

# A trap on TERM must exit as well, or launchd's bootout is ignored and the job
# stays stuck in SIGTERMed while scutil keeps running.
trap 'stop_stream; exit 0' INT TERM HUP
trap stop_stream EXIT

while :; do
    /bin/sh "$CHECK" "$SHARE" "$MOUNT"

    if ! stream_alive; then
        stop_stream
        if ! start_stream; then
            log "cannot watch reachability; retrying"
            sleep 30
            continue
        fi
    fi

    _event=0
    while IFS= read -r -t "$HEARTBEAT" _line <&3; do
        case "$_line" in
            Reachable*|Unreachable*) _event=1; break ;;
        esac
    done

    if ! stream_alive; then
        # scutil died: reopen it on the next pass rather than spinning here.
        stop_stream
        sleep 5
        continue
    fi
    # Let DHCP and the routes settle before the next attempt.
    [ "$_event" = 1 ] && sleep 2
done
