#!/bin/bash
# Build Fav.app from the SwiftPM target and ad-hoc sign it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --product Fav

./make-icon.sh

APP="build/Fav.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Fav "$APP/Contents/MacOS/Fav"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign - --timestamp=none "$APP" >/dev/null 2>&1 || true

echo "built $APP"
