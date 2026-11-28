#!/bin/bash
# Builds Resources/AppIcon.icns from Resources/icon.svg.
#
# The SVG is rasterised with QuickLook (no rsvg/inkscape dependency), then
# composed onto the macOS icon grid and expanded into an .iconset.
set -euo pipefail
cd "$(dirname "$0")"

SRC="Resources/icon.svg"
OUT="Resources/AppIcon.icns"
[ -f "$SRC" ] || { echo "missing $SRC" >&2; exit 1; }

if [ -f "$OUT" ] && [ ! "$SRC" -nt "$OUT" ] && [ ! make-icon.swift -nt "$OUT" ]; then
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

qlmanage -t -s 1024 -o "$TMP" "$SRC" >/dev/null 2>&1
GLYPH="$TMP/icon.svg.png"
[ -f "$GLYPH" ] || { echo "QuickLook could not render $SRC" >&2; exit 1; }

swift make-icon.swift "$GLYPH" "$TMP/master.png"

SET="$TMP/AppIcon.iconset"
mkdir -p "$SET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$TMP/master.png" --out "$SET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$TMP/master.png" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$SET" -o "$OUT"
echo "built $OUT"
