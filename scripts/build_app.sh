#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN="$(swift build -c release --show-bin-path)/StudioRec"

# STUDIOREC_BUILD_DIR lets CI/tests build somewhere other than ./build.
APP="${STUDIOREC_BUILD_DIR:-build}/StudioRec.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/StudioRec"

# App icon (Dock / Finder). scripts/AppIcon.icns is committed; regenerate if missing.
ICON="scripts/AppIcon.icns"
if [ ! -f "$ICON" ]; then
  swift scripts/make_icon.swift "$ICON"
fi
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"

# Bundled camera backgrounds (picked from the in-app gallery).
if ls assets/backgrounds/*.jpg >/dev/null 2>&1; then
  mkdir -p "$APP/Contents/Resources/Backgrounds"
  cp assets/backgrounds/*.jpg "$APP/Contents/Resources/Backgrounds/"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>StudioRec</string>
  <key>CFBundleDisplayName</key><string>StudioRec</string>
  <key>CFBundleIdentifier</key><string>com.yoni.studiorec</string>
  <key>CFBundleExecutable</key><string>StudioRec</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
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
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APP/Contents/Info.plist")" = "AppIcon" ] || { echo "CFBundleIconFile is not AppIcon" >&2; exit 1; }
[ -s "$APP/Contents/Resources/AppIcon.icns" ] || { echo "AppIcon.icns missing from bundle" >&2; exit 1; }

# Stable code identity. With a plain ad-hoc signature the designated requirement is
# `cdhash H"..."`, which changes on every build, so macOS forgets the screen / camera / mic
# grants after each rebuild. We therefore pin the requirement to the bundle id.
#   * STUDIOREC_SIGN_ID=<identity name>  -> sign with that certificate (best: fully stable).
#   * otherwise, if the opt-in identity from scripts/make_signing_identity.sh exists in the
#     keychain, it is used automatically.
#   * otherwise ad-hoc + pinned requirement.
IDENTITY_NAME="StudioRec Local Signing"
SIGN_ID="${STUDIOREC_SIGN_ID:-}"
if [ -z "$SIGN_ID" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$IDENTITY_NAME\""; then
  SIGN_ID="$IDENTITY_NAME"
fi
if [ -n "$SIGN_ID" ] && [ "$SIGN_ID" != "-" ]; then
  # Real certificate: the default requirement (identifier + certificate leaf) is stable per cert.
  codesign --force --sign "$SIGN_ID" --identifier com.yoni.studiorec "$APP"
  echo "Signed with identity: $SIGN_ID"
else
  codesign --force --sign - --identifier com.yoni.studiorec \
    -r='designated => identifier "com.yoni.studiorec"' "$APP"
  echo "Signed ad-hoc with a pinned requirement (identity is stable across rebuilds)."
fi
codesign --verify --strict --deep "$APP"
codesign -d -r- "$APP" 2>&1 | grep '^designated' || { echo "No designated requirement found" >&2; exit 1; }
echo "Built: $APP"
