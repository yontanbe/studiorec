#!/usr/bin/env bash
# shellcheck disable=SC2154  # mamba_platform, scratch and repo are set by the platform installer that sources this file
set -euo pipefail

STUDIOREC_ROOT="$HOME/.studiorec"
STUDIOREC_URL="https://github.com/yontanbe/studiorec.git"
export PATH="$STUDIOREC_ROOT/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

studiorec_root_command() {
  if [[ "$(id -u)" == 0 ]]; then "$@"; else sudo "$@"; fi
}

studiorec_xcode() {
  if ! xcode-select -p >/dev/null 2>&1; then
    xcode-select --install || true
    echo "Complete the Command Line Tools installation in the macOS dialog, then run the same StudioRec installer again." >&2
    return 1
  fi
}

studiorec_ffmpeg_works() {
  local filters encoders
  "$2" -version >/dev/null 2>&1 || return 1
  filters=$("$1" -hide_banner -filters 2>/dev/null) || return 1
  encoders=$("$1" -hide_banner -encoders 2>/dev/null) || return 1
  for filter in subtitles loudnorm deesser; do
    [[ "$filters" =~ [[:space:]]${filter}[[:space:]] ]] || return 1
  done
  for codec in libx264 libx265; do
    [[ "$encoders" =~ [[:space:]]${codec}[[:space:]] ]] || return 1
  done
}

studiorec_conda_install() {
  local prefix="$1" manager="$STUDIOREC_ROOT/bin/micromamba" action=create
  shift
  if [[ ! -x "$manager" ]]; then
    curl -fL --proto '=https' --tlsv1.2 --retry 3 "https://micro.mamba.pm/api/micromamba/$mamba_platform/latest" -o "$scratch/mamba.tar.bz2"
    tar -xjf "$scratch/mamba.tar.bz2" -C "$scratch" bin/micromamba
    install -m 755 "$scratch/bin/micromamba" "$manager"
  fi
  [[ ! -d "$prefix/conda-meta" ]] || action=install
  MAMBA_ROOT_PREFIX="$STUDIOREC_ROOT/mamba" "$manager" "$action" -y --override-channels -c conda-forge -p "$prefix" "$@"
}

studiorec_conda_ffmpeg() {
  local prefix="$STUDIOREC_ROOT/mamba/envs/ffmpeg"
  if ! studiorec_ffmpeg_works "$prefix/bin/ffmpeg" "$prefix/bin/ffprobe"; then
    studiorec_conda_install "$prefix" 'ffmpeg>=7' 'libass' 'x264' 'x265'
  fi
  studiorec_ffmpeg_works "$prefix/bin/ffmpeg" "$prefix/bin/ffprobe" || {
    echo "FFmpeg is missing the required subtitle filters or codecs." >&2
    return 1
  }
  ln -sfn "$prefix/bin/ffmpeg" "$STUDIOREC_ROOT/bin/ffmpeg"
  ln -sfn "$prefix/bin/ffprobe" "$STUDIOREC_ROOT/bin/ffprobe"
}

studiorec_whisper_works() {
  local help
  help=$("$1" --help 2>&1) || true
  [[ "$help" == *--model* && "$help" == *--output-json* ]]
}

studiorec_build_whisper() {
  local source="$STUDIOREC_ROOT/src/whisper.cpp" jobs="$1"
  shift
  mkdir -p "$(dirname "$source")"
  if [[ ! -d "$source/.git" ]]; then
    git clone --depth 1 --branch v1.9.6 https://github.com/ggml-org/whisper.cpp.git "$source"
  fi
  cmake -S "$source" -B "$source/build-studiorec" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON "$@"
  cmake --build "$source/build-studiorec" --target whisper-cli --parallel "$jobs"
  studiorec_whisper_works "$source/build-studiorec/bin/whisper-cli"
  ln -sfn "$source/build-studiorec/bin/whisper-cli" "$STUDIOREC_ROOT/bin/whisper-cli"
  ln -sfn "$STUDIOREC_ROOT/bin/whisper-cli" "$HOME/.local/bin/whisper-cli"
}

studiorec_sha256() {
  if command -v shasum >/dev/null; then shasum -a 256 "$1" | cut -d' ' -f1; else sha256sum "$1" | cut -d' ' -f1; fi
}

studiorec_model() {
  local dest="$STUDIOREC_ROOT/models/$1" url="$2" expected="" actual
  [[ ! -s "$dest" ]] || return 0
  # Hugging Face publishes each LFS file's SHA-256 as the x-linked-etag header.
  expected="$(curl -sI --proto '=https' --tlsv1.2 "$url" | tr -d '\r' | awk -F'"' 'tolower($1) ~ /^x-linked-etag:/ {print $2; exit}')" || expected=""
  if ! curl -fL --proto '=https' --tlsv1.2 --retry 3 --continue-at - -o "$dest.part" "$url"; then
    # An expired redirect or a server without byte ranges can invalidate a partial download.
    curl -fL --proto '=https' --tlsv1.2 --retry 3 -o "$dest.part" "$url"
  fi
  if [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]]; then
    actual="$(studiorec_sha256 "$dest.part")"
    if [[ "$actual" != "$expected" ]]; then
      rm -f "$dest.part"
      echo "Checksum mismatch for $1 (expected $expected, got $actual). Download discarded; rerun the installer." >&2
      return 1
    fi
  else
    echo "Warning: no published checksum for $1; skipping integrity check." >&2
  fi
  mv "$dest.part" "$dest"
}

studiorec_python_works() {
  "$1" -c 'import sys, venv; assert sys.version_info >= (3, 10)' >/dev/null 2>&1
}

studiorec_install_engine() {
  local python="$STUDIOREC_ROOT/venv/bin/python3" source
  if ! studiorec_python_works "$python"; then
    "$1" -m venv "$STUDIOREC_ROOT/venv"
  fi
  "$python" -m pip install --upgrade pip
  "$python" -m pip install 'pillow>=9.1' python-bidi arabic-reshaper noisereduce scipy soundfile
  "$python" -m pip install pedalboard || echo "Spotify Pedalboard unavailable on this platform. StudioRec will use FFmpeg studio mastering."
  # DeepFilterNet is optional and often has no wheel for the platform. The engine only uses it when
  # a `deepFilter` binary is on PATH, so link it into ~/.studiorec/bin (on StudioRec's PATH).
  denoiser="noisereduce"
  if [[ "${2:-}" == deepfilter ]]; then
    "$python" -m pip install deepfilternet || echo "DeepFilterNet unavailable. StudioRec will use noisereduce + FFmpeg denoising."
    if [[ -x "$STUDIOREC_ROOT/venv/bin/deepFilter" ]]; then
      ln -sfn "$STUDIOREC_ROOT/venv/bin/deepFilter" "$STUDIOREC_ROOT/bin/deepFilter"
      denoiser="DeepFilterNet + noisereduce"
    else
      rm -f "$STUDIOREC_ROOT/bin/deepFilter"
    fi
  fi
  echo "Noise reduction engine: $denoiser"
  studiorec_model ggml-ivrit-turbo.bin https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin
  studiorec_model ggml-large-v3-turbo.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
  for source in studiorec_engine.py overlay_renderer.py audio_mastering.py studio_web.py; do
    install -m 644 "$repo/engine/$source" "$STUDIOREC_ROOT/engine/$source"
  done
  "$python" "$STUDIOREC_ROOT/engine/studio_web.py" --ai-status
}

studiorec_web_launcher() {
  cat > "$HOME/.local/bin/$1" <<'LAUNCH'
#!/usr/bin/env bash
set -euo pipefail
root="$HOME/.studiorec"
export PATH="$root/bin:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
exec "$root/venv/bin/python3" "$root/engine/studio_web.py" --open "$@"
LAUNCH
  chmod +x "$HOME/.local/bin/$1"
}

studiorec_install() {
  local platform repo_dir="" clone="$STUDIOREC_ROOT/repo"
  case "$(uname -s)" in
    Darwin) platform=macos ;;
    Linux) platform=linux ;;
    *) echo "Use install-windows.bat or install.ps1 on Windows." >&2; return 1 ;;
  esac
  if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "$repo_dir/scripts/install-$platform.sh" && -f "$repo_dir/engine/studio_web.py" ]]; then
      exec bash "$repo_dir/scripts/install-$platform.sh" "$@"
    fi
  fi
  if [[ "$platform" == macos ]]; then
    studiorec_xcode
  elif ! command -v git >/dev/null; then
    if command -v apt-get >/dev/null; then
      studiorec_root_command apt-get update
      studiorec_root_command apt-get install -y git
    elif command -v dnf >/dev/null; then
      studiorec_root_command dnf install -y git
    elif command -v pacman >/dev/null; then
      studiorec_root_command pacman -S --needed --noconfirm git
    else
      echo "Install Git and rerun the installer." >&2
      return 1
    fi
  fi
  mkdir -p "$STUDIOREC_ROOT"
  if [[ -d "$clone/.git" ]]; then
    git -C "$clone" pull --ff-only
  else
    git clone --depth 1 "$STUDIOREC_URL" "$clone"
  fi
  exec bash "$clone/scripts/install-$platform.sh" "$@"
}

# The platform installers source this file to share the setup functions.
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" || "$0" == bash ]]; then
  studiorec_install "$@"
fi
