#!/bin/sh
# Builds build/Fav.dmg: Fav.app plus an /Applications shortcut, so the app
# installs by dragging it in, like any other Mac app.
#
# usage: make-dmg.sh
#
# The app is ad-hoc signed. A DMG copied to another Mac (AirDrop, download)
# is quarantined and Gatekeeper will refuse it until you clear the attribute:
#   xattr -dr com.apple.quarantine /Applications/Fav.app
# Signing with a Developer ID and notarising removes that step; see the README.

set -eu

cd "$(dirname "$0")"

./make-app.sh >/dev/null

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R build/Fav.app "$STAGE/Fav.app"
ln -s /Applications "$STAGE/Applications"

rm -f build/Fav.dmg
hdiutil create -volname Fav -srcfolder "$STAGE" -ov -format UDZO -quiet build/Fav.dmg

echo "built build/Fav.dmg ($(du -h build/Fav.dmg | cut -f1))"
