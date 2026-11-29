#!/bin/sh
# Installs the SMB remount watcher (com.max.smbmount) for the current user.
#
# usage: install-smbmount.sh [share-url] [mount-point]
#        install-smbmount.sh                       # the SMB share already mounted
#        install-smbmount.sh smb://user@fileserver/data     # mount point defaults to /Volumes/<share>
#
# Run it in Terminal on the Mac itself: the agent is a launchd user agent, so
# it needs a GUI login session.

set -eu

SHARE="${1:-}"
MOUNT="${2:-}"
LABEL="com.max.smbmount"
HERE="$(cd "$(dirname "$0")" && pwd)"
SUPPORT="$HOME/Library/Application Support/Fav"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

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

# The script authenticates with the password Finder saved, so it must exist.
PASS=""
if [ -n "$ACCOUNT" ]; then
    PASS="$(/usr/bin/security find-internet-password -s "$HOST" -a "$ACCOUNT" -w 2>/dev/null || true)"
fi
[ -n "$PASS" ] || PASS="$(/usr/bin/security find-internet-password -s "$HOST" -w 2>/dev/null || true)"
if [ -n "$PASS" ]; then
    echo "keychain: password for $HOST found"
else
    echo "keychain: NO password for $HOST" >&2
    echo "  Connect once in Finder (Go > Connect to Server > $SHARE) with" >&2
    echo "  \"Remember this password in my keychain\" ticked, then run this again." >&2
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
