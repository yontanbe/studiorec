#!/usr/bin/env bash
# StudioRec installer for macOS (Apple Silicon). Run once from the repo folder: ./install.sh
set -euo pipefail

ROOT="$HOME/.studiorec"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "1/6 בדיקת כלים"
if ! xcode-select -p >/dev/null 2>&1; then
  echo "מתקין Xcode Command Line Tools. אחרי שההתקנה מסתיימת הרץ את הסקריפט שוב."
  xcode-select --install || true
  exit 1
fi
if ! command -v brew >/dev/null 2>&1; then
  echo "חסר Homebrew. התקן מ brew.sh ואז הרץ שוב."
  exit 1
fi

echo "2/6 התקנת ffmpeg ו whisper.cpp"
brew install ffmpeg-full whisper-cpp python@3.12 || true

echo "3/6 סביבת פייתון וניקוי רעשים (DeepFilterNet)"
mkdir -p "$ROOT/models"
PY="$(brew --prefix python@3.12)/bin/python3.12"
[ -x "$PY" ] || PY="$(command -v python3)"
"$PY" -m venv "$ROOT/venv"
"$ROOT/venv/bin/pip" install --upgrade pip
"$ROOT/venv/bin/pip" install deepfilternet || echo "DeepFilterNet לא הותקן. הניקוי ימשיך בלי השלב הנוירוני."
ln -sf "$ROOT/venv/bin/deepFilter" "$ROOT/deepFilter" 2>/dev/null || true

echo "4/6 מודלי תמלול"
if [ ! -f "$ROOT/models/ggml-ivrit-turbo.bin" ]; then
  curl -L --fail -o "$ROOT/models/ggml-ivrit-turbo.bin" \
    "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin"
fi
if [ ! -f "$ROOT/models/ggml-large-v3-turbo.bin" ]; then
  curl -L --fail -o "$ROOT/models/ggml-large-v3-turbo.bin" \
    "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin"
fi

echo "5/6 העתקת מנוע העיבוד"
rm -rf "$ROOT/engine"
cp -R "$REPO_DIR/engine" "$ROOT/engine"

echo "6/6 בניית האפליקציה"
"$REPO_DIR/scripts/build_app.sh"
rm -rf /Applications/StudioRec.app
cp -R "$REPO_DIR/build/StudioRec.app" /Applications/StudioRec.app
echo "מוכן. פותח את StudioRec. אשר הרשאות מסך, מצלמה ומיקרופון כשתתבקש."
open /Applications/StudioRec.app
