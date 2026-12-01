#!/bin/bash
# Builds QuietAnswer.app, signs it with a stable identity and installs it to /Applications.
# A stable signature matters: macOS ties Screen Recording permission to it, and an
# ad-hoc signature changes on every build, which silently invalidates the permission.
set -euo pipefail
cd "$(dirname "$0")"
APP=QuietAnswer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>QuietAnswer</string>
  <key>CFBundleIdentifier</key><string>local.quietanswer</string>
  <key>CFBundleExecutable</key><string>QuietAnswer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCameraUsageDescription</key><string>QuietAnswer takes a photo when you press the camera shortcut, to answer the questions in it.</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
swiftc -O -swift-version 5 main.swift -o "$APP/Contents/MacOS/QuietAnswer"
# Uses a Developer ID or Apple Development certificate if you have one; set SIGN_IDENTITY to
# choose. Falls back to ad-hoc ("-"), which works but loses the permission on each rebuild.
IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  for name in "Developer ID Application" "Apple Development"; do
    if security find-identity -v -p codesigning | grep -q "$name"; then IDENTITY="$name"; break; fi
  done
fi
codesign --force -s "${IDENTITY:--}" "$APP"
pkill -f "/Applications/$APP/Contents/MacOS/QuietAnswer" || true
rm -rf "/Applications/$APP"
cp -R "$APP" /Applications/
echo "Installed /Applications/$APP"
