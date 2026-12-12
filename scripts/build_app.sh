#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/StudioRec"

APP="build/StudioRec.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/StudioRec"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>StudioRec</string>
  <key>CFBundleDisplayName</key><string>StudioRec</string>
  <key>CFBundleIdentifier</key><string>com.yoni.studiorec</string>
  <key>CFBundleExecutable</key><string>StudioRec</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSCameraUsageDescription</key><string>StudioRec מקליט את המצלמה</string>
  <key>NSMicrophoneUsageDescription</key><string>StudioRec מקליט את המיקרופון</string>
  <key>NSScreenCaptureUsageDescription</key><string>StudioRec מקליט את המסך</string>
  <key>NSAppleEventsUsageDescription</key><string>StudioRec uses Apple Events for user-requested recording controls.</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "נבנה: $APP"
