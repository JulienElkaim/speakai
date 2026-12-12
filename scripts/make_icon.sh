#!/bin/zsh
# Renders the SwiftUI icon (AppIcon.swift) and packs it into app/Resources/AppIcon.icns
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${1:-$ROOT/build/SpeakAI.app/Contents/MacOS/SpeakAI}"
TMP="$(mktemp -d)"; SET="$TMP/AppIcon.iconset"; mkdir -p "$SET" "$ROOT/app/Resources"
"$BIN" --icon "$TMP/icon1024.png"
for s in 16 32 64 128 256 512 1024; do sips -z $s $s "$TMP/icon1024.png" --out "$TMP/i$s.png" >/dev/null; done
cp "$TMP/i16.png"   "$SET/icon_16x16.png";      cp "$TMP/i32.png"   "$SET/icon_16x16@2x.png"
cp "$TMP/i32.png"   "$SET/icon_32x32.png";      cp "$TMP/i64.png"   "$SET/icon_32x32@2x.png"
cp "$TMP/i128.png"  "$SET/icon_128x128.png";    cp "$TMP/i256.png"  "$SET/icon_128x128@2x.png"
cp "$TMP/i256.png"  "$SET/icon_256x256.png";    cp "$TMP/i512.png"  "$SET/icon_256x256@2x.png"
cp "$TMP/i512.png"  "$SET/icon_512x512.png";    cp "$TMP/i1024.png" "$SET/icon_512x512@2x.png"
iconutil -c icns "$SET" -o "$ROOT/app/Resources/AppIcon.icns"
cp "$TMP/icon1024.png" "$ROOT/app/Resources/AppIcon-1024.png"
echo "✅ app/Resources/AppIcon.icns"
