#!/bin/sh
# Installs the SMB remount agent (com.max.smbmount) for the current user.
#
# usage: install-smbmount.sh [share-url] [mount-point]
#        install-smbmount.sh                       # the SMB share already mounted
#        install-smbmount.sh smb://user@host/share  # mount point defaults to /Volumes/<share>
#        install-smbmount.sh --uninstall            # stop watching, remove the agent
#
# Run it in Terminal on the Mac itself: the agent is a launchd user agent, so
# it needs a GUI login session.

set -eu

UNINSTALL=0
if [ "${1:-}" = "--uninstall" ]; then
    UNINSTALL=1
    shift
fi

SHARE="${1:-}"
MOUNT="${2:-}"
LABEL="com.max.smbmount"
OLD_LABEL="com.max.smbnet"
HERE="$(cd "$(dirname "$0")" && pwd)"
SUPPORT="$HOME/Library/Application Support/Fav"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
OLD_PLIST="$HOME/Library/LaunchAgents/$OLD_LABEL.plist"

if [ "$UNINSTALL" = 1 ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootout "gui/$(id -u)/$OLD_LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$OLD_PLIST" "$SUPPORT/smbmount.sh" "$SUPPORT/smbmountd.sh" \
          "$SUPPORT/smbnet.sh" "$SUPPORT/smbmount.backoff"
    rmdir "$SUPPORT/smbmount.lock" 2>/dev/null || true
    echo "removed the $LABEL agent; the share is no longer remounted automatically"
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
cp "$HERE/smbmountd.sh" "$SUPPORT/smbmountd.sh"
chmod 755 "$SUPPORT/smbmount.sh" "$SUPPORT/smbmountd.sh"

# The agent is the daemon: it runs the check on every reachability change.
# Older installs used a timer agent plus a separate watcher.
launchctl bootout "gui/$(id -u)/$OLD_LABEL" 2>/dev/null || true
rm -f "$OLD_PLIST" "$SUPPORT/smbnet.sh"

sed -e "s|__SCRIPT__|$SUPPORT/smbmountd.sh|" \
    -e "s|__SHARE__|$SHARE|" \
    -e "s|__MOUNT__|$MOUNT|" \
    "$HERE/$LABEL.plist" > "$PLIST"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# bootstrap returns EIO while a previous instance of the job is still going
# away, so retry briefly instead of failing the install.
i=0
while [ "$i" -lt 10 ]; do
    launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break
    sleep 0.5
    i=$((i + 1))
done
if ! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    echo "could not load $PLIST" >&2
    exit 1
fi

echo "installed $PLIST"
echo "agent:   reacts to reachability changes for $HOST, plus a 60 s heartbeat"
echo "log:     /tmp/smbmount.log"
echo "status:  '$SUPPORT/smbmount.sh' '$SHARE' '$MOUNT' --status"
