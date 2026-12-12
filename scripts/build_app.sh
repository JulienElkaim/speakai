#!/bin/zsh
# Builds SpeakAI.app (Swift menu-bar app), signs it with your Developer ID cert so macOS
# permissions (Accessibility / Microphone) survive rebuilds, and installs it to ~/Applications.
# Optional overrides, from the environment or from scripts/build.local.sh (ignored by git):
#   SPEAKAI_BUNDLE_ID   e.g. com.yourname.speakai   (keep it stable: macOS permissions are tied to it)
#   SPEAKAI_SIGN_ID     e.g. "Apple Development"    (any valid identity from: security find-identity -v -p codesigning)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/SpeakAI.app"
DEST="$HOME/Applications/SpeakAI.app"
[ -f "$ROOT/scripts/build.local.sh" ] && source "$ROOT/scripts/build.local.sh"
BUNDLE_ID="${SPEAKAI_BUNDLE_ID:-local.speakai.app}"

cd "$ROOT/app" && swift build -c release
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/app/.build/release/SpeakAI" "$APP/Contents/MacOS/SpeakAI"
[ -f "$ROOT/app/Resources/AppIcon.icns" ] && cp "$ROOT/app/Resources/AppIcon.icns" "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>SpeakAI</string>
  <key>CFBundleDisplayName</key><string>SpeakAI</string>
  <key>CFBundleExecutable</key><string>SpeakAI</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>SpeakAI listens to your voice to turn it into text, fully on-device.</string>
  <key>SpeakAIRoot</key><string>$ROOT</string>
</dict></plist>
PLIST

IDENTITY="${SPEAKAI_SIGN_ID:-Developer ID Application}"
if security find-identity -v -p codesigning 2>/dev/null | grep -qF -- "$IDENTITY"; then
  codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP"
else
  echo "ℹ️  No '$IDENTITY' certificate: signing for this Mac only. That's fine; macOS will just ask for permissions again after an update."
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP" 2>/dev/null
fi

# Replace the installed copy (stop the running one first).
pkill -x SpeakAI 2>/dev/null && sleep 0.8 || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST" && cp -R "$APP" "$DEST"
echo "✅ Installed $DEST"
