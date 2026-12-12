#!/usr/bin/env bash
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
source "$repo/install.sh"

if command -v apt-get >/dev/null; then
  studiorec_root_command apt-get update
  studiorec_root_command apt-get install -y ffmpeg python3 python3-venv cmake g++ make git curl fonts-dejavu fonts-noto
elif command -v dnf >/dev/null; then
  studiorec_root_command dnf install -y python3 python3-pip cmake gcc-c++ make git curl dejavu-sans-fonts google-noto-sans-hebrew-fonts
  if ! command -v ffmpeg >/dev/null; then
    studiorec_root_command dnf install -y ffmpeg || studiorec_root_command dnf install -y ffmpeg-free
  fi
elif command -v pacman >/dev/null; then
  studiorec_root_command pacman -S --needed --noconfirm ffmpeg python python-pip cmake gcc make git curl ttf-dejavu noto-fonts
else
  echo "StudioRec supports Ubuntu/Debian, Fedora and Arch Linux." >&2
  exit 1
fi
case "$(uname -m)" in
  x86_64) mamba_platform=linux-64 ;;
  aarch64) mamba_platform=linux-aarch64 ;;
  ppc64le) mamba_platform=linux-ppc64le ;;
  *) mamba_platform="" ;;
esac

mkdir -p "$STUDIOREC_ROOT"/{bin,engine,models} "$HOME/.local/bin" "$HOME/.local/share/applications"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

if ! studiorec_ffmpeg_works ffmpeg ffprobe; then
  if [[ -z "$mamba_platform" ]]; then
    echo "Install an FFmpeg build with libass, libx264 and libx265 for this architecture." >&2
    exit 1
  fi
  studiorec_conda_ffmpeg
fi
if ! studiorec_whisper_works "$(command -v whisper-cli || true)"; then
  studiorec_build_whisper "$(getconf _NPROCESSORS_ONLN)" -DGGML_METAL=OFF
fi
python=python3
if ! studiorec_python_works "$STUDIOREC_ROOT/venv/bin/python3" && ! studiorec_python_works "$python"; then
  [[ -n "$mamba_platform" ]] || { echo "Install Python 3.10 or newer." >&2; exit 1; }
  tools_prefix="$STUDIOREC_ROOT/mamba/envs/tools"
  studiorec_conda_install "$tools_prefix" python=3.12
  python="$tools_prefix/bin/python3"
fi
studiorec_install_engine "$python"
studiorec_web_launcher studiorec
desktop_launcher="${HOME//\\/\\\\}"
desktop_launcher="${desktop_launcher//\"/\\\"}"
desktop_launcher="${desktop_launcher//%/%%}"
desktop_launcher="${desktop_launcher//\$/\\\$}"
desktop_launcher="${desktop_launcher//\`/\\\`}"
cat > "$HOME/.local/share/applications/studiorec.desktop" <<DESKTOP
[Desktop Entry]
Type=Application
Name=StudioRec
Comment=Record and edit in StudioRec Web
Exec="$desktop_launcher/.local/bin/studiorec"
Icon=camera-video
Terminal=false
Categories=AudioVideo;Video;
DESKTOP
echo "Open StudioRec from your applications menu or run ~/.local/bin/studiorec."
