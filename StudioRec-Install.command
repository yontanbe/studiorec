#!/usr/bin/env bash
# Double-click installer. If macOS blocks it ("unidentified developer"), right-click > Open once,
# or run: xattr -dr com.apple.quarantine <this folder>
cd "$(dirname "$0")" || exit 1
bash ./install.sh "$@"
status=$?
echo
read -r -p "Press Return to close this window. " _ || true
exit "$status"
