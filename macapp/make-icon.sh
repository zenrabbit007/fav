#!/bin/bash
# Builds Resources/AppIcon.icns from make-icon.swift.
#
# The master is drawn directly at 1024x1024 (no rasteriser dependency), then
# expanded into an .iconset and packed with iconutil.
set -euo pipefail
cd "$(dirname "$0")"

OUT="Resources/AppIcon.icns"
[ -f make-icon.swift ] || { echo "missing make-icon.swift" >&2; exit 1; }

if [ -f "$OUT" ] && [ ! make-icon.swift -nt "$OUT" ]; then
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

swift make-icon.swift "$TMP/master.png"

SET="$TMP/AppIcon.iconset"
mkdir -p "$SET"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$TMP/master.png" --out "$SET/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$TMP/master.png" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil -c icns "$SET" -o "$OUT"
echo "built $OUT"
