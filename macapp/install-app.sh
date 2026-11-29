#!/bin/sh
# Builds and installs Fav.app for the current user and loads the login agent.
#
# usage: install-app.sh [--no-agent]
#
# Needs a Swift toolchain (Xcode or Command Line Tools: `xcode-select --install`).
# Settings live in the app's own defaults/Keychain entry, so reinstalling never
# loses the server host, certificate pin or token.

set -eu

cd "$(dirname "$0")"

LABEL="com.max.fav"
APP="$HOME/Applications/Fav.app"
AGENT=1
[ "${1:-}" = "--no-agent" ] && AGENT=0

if ! command -v swift >/dev/null 2>&1; then
    echo "no Swift toolchain. Install it with: xcode-select --install" >&2
    exit 1
fi

echo "building"
./make-app.sh >/dev/null

# Quit a running copy so the bundle can be replaced.
for pid in $(pgrep -f "Fav.app/Contents/MacOS/Fav" || true); do
    kill "$pid" 2>/dev/null || true
done
i=0
while pgrep -f "Fav.app/Contents/MacOS/Fav" >/dev/null 2>&1 && [ "$i" -lt 20 ]; do
    sleep 0.25
    i=$((i + 1))
done

mkdir -p "$HOME/Applications"
rm -rf "$APP"
cp -R build/Fav.app "$APP"
# A bundle copied from another Mac or AirDrop carries this and Gatekeeper balks.
/usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP" >/dev/null 2>&1 || true

if [ "$AGENT" -eq 1 ]; then
    mkdir -p "$HOME/Library/LaunchAgents"
    sed "s|__APP__|$APP|" com.max.fav.plist > "$HOME/Library/LaunchAgents/$LABEL.plist"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/$LABEL.plist"
fi

/usr/bin/open "$APP"
echo "installed $APP"

if [ ! -f "$HOME/Library/Application Support/Fav/token" ]; then
    echo
    echo "next: Settings (⌘,) -> Server: host, port 8737, Use TLS, certificate"
    echo "      SHA-256 and token. \`Detect from share\` fills the host and mount"
    echo "      path from the mounted share."
fi
