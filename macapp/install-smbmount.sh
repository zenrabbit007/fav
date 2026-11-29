#!/bin/sh
# Installs the SMB remount watcher (com.max.smbmount) for the current user.
#
# usage: install-smbmount.sh [--events] [share-url] [mount-point]
#        install-smbmount.sh                       # the SMB share already mounted
#        install-smbmount.sh smb://user@host/share  # mount point defaults to /Volumes/<share>
#        install-smbmount.sh --events ...           # also wake on network changes
#        install-smbmount.sh [--events] --uninstall # stop watching, remove the agents
#
# Run it in Terminal on the Mac itself: the agents are launchd user agents, so
# they need a GUI login session.

set -eu

EVENTS=0
UNINSTALL=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --events) EVENTS=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        *) break ;;
    esac
done

SHARE="${1:-}"
MOUNT="${2:-}"
LABEL="com.max.smbmount"
NETLABEL="com.max.smbnet"
HERE="$(cd "$(dirname "$0")" && pwd)"
SUPPORT="$HOME/Library/Application Support/Fav"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
NETPLIST="$HOME/Library/LaunchAgents/$NETLABEL.plist"

if [ "$UNINSTALL" = 1 ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/$NETLABEL" 2>/dev/null || true
    rm -f "$PLIST" "$NETPLIST" "$SUPPORT/smbmount.sh" "$SUPPORT/smbnet.sh" \
          "$SUPPORT/smbmount.backoff"
    rmdir "$SUPPORT/smbmount.lock" 2>/dev/null || true
    echo "removed the $LABEL and $NETLABEL agents; the share is no longer remounted automatically"
    exit 0
fi

# With no share given, adopt whatever SMB share is mounted right now.
if [ -z "$SHARE" ]; then
    MOUNTED="$(mount | grep " (smbfs," || true)"
    COUNT="$(printf '%s' "$MOUNTED" | grep -c " on " || true)"
    case "$COUNT" in
        1)
            LINE="$(printf '%s' "$MOUNTED" | head -1)"
            SHARE="smb:${LINE%% on *}"
            [ -n "$MOUNT" ] || MOUNT="${LINE#* on }"
            MOUNT="${MOUNT%% (*}"
            ;;
        0)
            echo "no SMB share is mounted." >&2
            echo "usage: install-smbmount.sh smb://user@host/share [mount-point]" >&2
            exit 2
            ;;
        *)
            echo "several SMB shares are mounted; pass the one to watch:" >&2
            printf '%s\n' "$MOUNTED" | sed -E 's/^([^ ]+) on (.*) \(smbfs.*$/  \1  ->  \2/' >&2
            echo "usage: install-smbmount.sh smb://user@host/share [mount-point]" >&2
            exit 2
            ;;
    esac
fi

case "$SHARE" in
    smb://*/*) ;;
    *) echo "share URL must look like smb://user@host/share" >&2; exit 2 ;;
esac

# A share given without a mount point lands where Finder would put it.
if [ -z "$MOUNT" ]; then
    MOUNT="/Volumes/${SHARE##*/}"
fi

REST="${SHARE#smb://}"
AUTHORITY="${REST%%/*}"
case "$AUTHORITY" in
    *@*) ACCOUNT="${AUTHORITY%%@*}"; HOST="${AUTHORITY#*@}" ;;
    *)   ACCOUNT="";                  HOST="$AUTHORITY" ;;
esac

[ -f "$HERE/smbmount.sh" ] || { echo "missing $HERE/smbmount.sh" >&2; exit 1; }

echo "share:  $SHARE"
echo "mount:  $MOUNT"
echo "host:   $HOST${ACCOUNT:+ (account $ACCOUNT)}"

# The agent needs the password to remount without stopping to ask. It lives in
# a Keychain item of our own, because Finder rewrites the item it saved for the
# server on every mount and that drops the trust that let `security` read it.
CRED_SERVICE="com.max.fav.smb"
CRED_ACCOUNT="${ACCOUNT:-$HOST}"

PASS="${SMBMOUNT_PASSWORD:-}"
if [ -z "$PASS" ]; then
    PASS="$(/usr/bin/security find-generic-password -s "$CRED_SERVICE" -a "$CRED_ACCOUNT" -w 2>/dev/null || true)"
fi
if [ -z "$PASS" ] && [ -t 0 ]; then
    printf 'SMB password for %s (stored in your login keychain): ' "$CRED_ACCOUNT" >&2
    stty -echo 2>/dev/null || true
    IFS= read -r PASS || true
    stty echo 2>/dev/null || true
    printf '\n' >&2
fi

if [ -n "$PASS" ]; then
    # The password is in argv for the few milliseconds this runs, which is the
    # only way `security` takes it without its own prompt.
    if /usr/bin/security add-generic-password -U -s "$CRED_SERVICE" -a "$CRED_ACCOUNT" \
            -T /usr/bin/security -w "$PASS" >/dev/null 2>&1; then
        echo "credential: stored as keychain item $CRED_SERVICE / $CRED_ACCOUNT"
    else
        echo "credential: could not store the password in the keychain" >&2
    fi
else
    echo "credential: none given; remounts will let Finder ask for the password" >&2
fi

if /usr/bin/nc -z -G 2 "$HOST" 445 >/dev/null 2>&1; then
    echo "network:  $HOST:445 reachable"
else
    echo "network:  $HOST:445 not reachable right now (fine if the NAS is asleep)"
fi

mkdir -p "$SUPPORT" "$HOME/Library/LaunchAgents"
cp "$HERE/smbmount.sh" "$SUPPORT/smbmount.sh"
chmod 755 "$SUPPORT/smbmount.sh"

sed -e "s|__SCRIPT__|$SUPPORT/smbmount.sh|" \
    -e "s|__SHARE__|$SHARE|" \
    -e "s|__MOUNT__|$MOUNT|" \
    "$HERE/$LABEL.plist" > "$PLIST"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl kickstart -k "gui/$(id -u)/$LABEL"

echo "installed $PLIST"
echo "log:     /tmp/smbmount.log"
echo "status:  '$SUPPORT/smbmount.sh' '$SHARE' '$MOUNT' --status"

# Optional fast path: wake the agent on network changes. The 20 s tick is what
# guarantees a repair, so this only ever shortens the window.
if [ "$EVENTS" = 1 ]; then
    cp "$HERE/smbnet.sh" "$SUPPORT/smbnet.sh"
    chmod 755 "$SUPPORT/smbnet.sh"
    sed -e "s|__SCRIPT__|$SUPPORT/smbnet.sh|" \
        -e "s|__HOST__|$HOST|" \
        -e "s|__LABEL__|$LABEL|" \
        "$HERE/$NETLABEL.plist" > "$NETPLIST"
    launchctl bootout "gui/$(id -u)/$NETLABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$NETPLIST"
    echo "events:  $NETPLIST (reachability of $HOST, log /tmp/smbnet.log)"
else
    launchctl bootout "gui/$(id -u)/$NETLABEL" 2>/dev/null || true
    rm -f "$NETPLIST" "$SUPPORT/smbnet.sh"
    echo "events:  off (pass --events to wake on network changes)"
fi
