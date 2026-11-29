#!/bin/sh
# Wakes the remount agent when the host becomes reachable or unreachable, so a
# network that comes back is mounted in seconds instead of at the next tick.
#
# scutil -W -r streams a line per reachability change and never exits by itself,
# so its output is read from a fifo and every event is handed to the agent as a
# kickstart. All mounting logic stays in smbmount.sh; nothing is mounted here.
#
# usage: smbnet.sh <host> <agent-label>
#        (both are passed by the agent; see install-smbmount.sh)

set -u

if [ "$#" -lt 2 ]; then
    echo "usage: smbnet.sh <host> <agent-label>" >&2
    exit 2
fi

HOST="$1"
LABEL="$2"
KICK="gui/$(id -u)/$LABEL"
FIFO="${TMPDIR:-/tmp}/smbnet.$$"

log() { printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

/bin/rm -f "$FIFO"
if ! /usr/bin/mkfifo "$FIFO"; then
    log "cannot create ${FIFO}"
    exit 1
fi

CHILD=""
cleanup() {
    [ -n "$CHILD" ] && kill -9 "$CHILD" 2>/dev/null
    exec 3<&- 2>/dev/null
    /bin/rm -f "$FIFO"
}
# A trap on TERM must also exit, or launchd's bootout/stop is ignored and the
# job stays stuck in SIGTERMed while scutil keeps running.
trap 'cleanup; exit 0' INT TERM HUP
trap cleanup EXIT

while :; do
    _started=$(/bin/date +%s)
    /usr/sbin/scutil -W -r "$HOST" >"$FIFO" 2>/dev/null &
    CHILD=$!
    exec 3<"$FIFO"
    _last=0
    while IFS= read -r _line <&3; do
        case "$_line" in
            Reachable*|Unreachable*) ;;
            *) continue ;;
        esac
        # One change produces a burst of flag transitions; only the first one
        # needs a mount attempt.
        _now=$(/bin/date +%s)
        [ $((_now - _last)) -lt 10 ] && continue
        _last=$_now
        log "reachability event for ${HOST}: ${_line}"
        # Let DHCP and the routes settle before the attempt.
        /bin/sleep 2
        /bin/launchctl kickstart -k "$KICK" >/dev/null 2>&1 || true
    done
    exec 3<&-
    kill -9 "$CHILD" 2>/dev/null
    CHILD=""
    # scutil is gone. If it is dying immediately, do not spin.
    [ $(( $(/bin/date +%s) - _started )) -ge 5 ] || sleep 30
done
