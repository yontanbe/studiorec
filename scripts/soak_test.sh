#!/usr/bin/env bash
# Long-recording test: the real recorder with generated picture and sound (no camera, microphone or screen is used).
#   scripts/soak_test.sh 2700                         record 45 minutes, click Stop, report
#   SOAK_CAMERA_DOWN=20-40 scripts/soak_test.sh 60    camera disappears from second 20 to 40
#   SOAK_MIC_DOWN=20-30, SOAK_SCREEN_FAIL=15, SOAK_BUSY_AT=10 (3 s hang), SOAK_FREEZE_AT=10 (hangs for good), SOAK_OLD=1
set -euo pipefail
cd "$(dirname "$0")/.."
SECONDS_TO_RECORD="${1:-60}"
NAME="${SOAK_NAME:-soak}"
OUT="${SOAK_DIR:-${TMPDIR:-/tmp}/studiorec-soak}"
SCRATCH="$PWD/.build/soak"
[ -n "${SOAK_SKIP_BUILD:-}" ] || swift build -c release --scratch-path "$SCRATCH" -Xswiftc -DSOAK | tail -3
BIN="$(swift build -c release --scratch-path "$SCRATCH" -Xswiftc -DSOAK --show-bin-path)/StudioRec"
APP="$OUT/$NAME/StudioRecSoak.app"
mkdir -p "$APP/Contents/MacOS" "$OUT/$NAME/recordings"
cp "$BIN" "$APP/Contents/MacOS/StudioRec"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>StudioRec Soak</string>
<key>CFBundleIdentifier</key><string>com.yoni.studiorec.soak</string>
<key>CFBundleExecutable</key><string>StudioRec</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" 2>/dev/null
export SOAK_SECONDS="$SECONDS_TO_RECORD" SOAK_ROOT="$OUT/$NAME/recordings" STUDIOREC_LOG_NAME="$NAME"
"$APP/Contents/MacOS/StudioRec" >"$OUT/$NAME/output.txt" 2>&1 && CODE=0 || CODE=$?
echo "exit code $CODE"
tail -n 200 "$HOME/Library/Logs/StudioRec/$NAME.log"
