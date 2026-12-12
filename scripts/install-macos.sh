#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
source "$repo/install.sh"

web_only=false
if [[ "${1:-}" == --web ]]; then web_only=true; fi
major="$(sw_vers -productVersion | cut -d. -f1)"
if (( major < 14 )); then
  echo "This Mac will use StudioRec Web. The native app requires macOS 14 or later."
  web_only=true
fi
studiorec_xcode
case "$(uname -m)" in
  arm64) mamba_platform=osx-arm64; bottle_arch=arm64_ ;;
  x86_64) mamba_platform=osx-64; bottle_arch="" ;;
  *) echo "Unsupported Mac architecture." >&2; exit 1 ;;
esac

mkdir -p "$STUDIOREC_ROOT"/{bin,engine,models} "$HOME/.local/bin"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

has_bottle() {
  local os
  command -v brew >/dev/null || return 1
  case "$major" in
    13) os=ventura ;;
    14) os=sonoma ;;
    15) os=sequoia ;;
    26) os=tahoe ;;
    27) os=golden_gate ;;
    *) return 1 ;;
  esac
  HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 "$1" | /usr/bin/python3 -c '
import json, sys
files = json.load(sys.stdin)["formulae"][0].get("bottle", {}).get("stable", {}).get("files", {})
sys.exit(not (sys.argv[1] in files or "all" in files))
' "$bottle_arch$os"
}

install_bottle() {
  has_bottle "$1" && HOMEBREW_NO_AUTO_UPDATE=1 brew install --force-bottle "$1"
}

# Prefer a working local installation, including Homebrew's keg-only build.
full=""
if command -v brew >/dev/null; then full="$(brew --prefix)/opt/ffmpeg-full/bin"; fi
if [[ -n "$full" ]] && studiorec_ffmpeg_works "$full/ffmpeg" "$full/ffprobe"; then
  ln -sfn "$full/ffmpeg" "$STUDIOREC_ROOT/bin/ffmpeg"
  ln -sfn "$full/ffprobe" "$STUDIOREC_ROOT/bin/ffprobe"
elif ! studiorec_ffmpeg_works ffmpeg ffprobe; then
  if [[ -n "$full" ]] && install_bottle ffmpeg-full && studiorec_ffmpeg_works "$full/ffmpeg" "$full/ffprobe"; then
    ln -sfn "$full/ffmpeg" "$STUDIOREC_ROOT/bin/ffmpeg"
    ln -sfn "$full/ffprobe" "$STUDIOREC_ROOT/bin/ffprobe"
  else
    studiorec_conda_ffmpeg
  fi
fi

tools_prefix="$STUDIOREC_ROOT/mamba/envs/tools"
whisper="$(command -v whisper-cli || true)"
if ! studiorec_whisper_works "$whisper"; then
  if ! { install_bottle whisper.cpp && studiorec_whisper_works "$(brew --prefix whisper.cpp)/bin/whisper-cli"; }; then
    if ! command -v cmake >/dev/null; then
      if [[ ! -x "$tools_prefix/bin/cmake" ]]; then
        studiorec_conda_install "$tools_prefix" cmake
      fi
      export PATH="$tools_prefix/bin:$PATH"
    fi
    studiorec_build_whisper "$(sysctl -n hw.ncpu)" -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON
  else
    ln -sfn "$(brew --prefix whisper.cpp)/bin/whisper-cli" "$STUDIOREC_ROOT/bin/whisper-cli"
  fi
fi

python=python3
if ! studiorec_python_works "$STUDIOREC_ROOT/venv/bin/python3" && ! studiorec_python_works "$python"; then
  python="$tools_prefix/bin/python3"
  if ! studiorec_python_works "$python"; then
    studiorec_conda_install "$tools_prefix" python=3.12
  fi
fi
studiorec_install_engine "$python" deepfilter
studiorec_web_launcher studiorec-web

if "$web_only"; then
  echo "Launching StudioRec Web. Run ~/.local/bin/studiorec-web to open it again."
  "$HOME/.local/bin/studiorec-web"
else
  "$repo/scripts/build_app.sh"
  destination=/Applications/StudioRec.app
  if [[ -w /Applications && ( ! -e "$destination" || -w "$destination" ) ]]; then
    ditto "$repo/build/StudioRec.app" "$destination"
  else
    studiorec_root_command ditto "$repo/build/StudioRec.app" "$destination"
  fi
  codesign --verify --strict "$destination"
  open "$destination"
fi
