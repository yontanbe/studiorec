#!/usr/bin/env python3
"""StudioRec Cross-Platform Local Web Studio.

Pure Python stdlib HTTP server (`http.server` + `ThreadingHTTPServer`) with zero
external Python dependencies. Runs identically on macOS, Windows, Linux, and
inside the Electron desktop shell (`desktop/main.js`).
"""
from __future__ import annotations

import argparse
from collections import deque
from concurrent.futures import ThreadPoolExecutor
import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import parse_qs, quote, unquote, urlsplit
import uuid
import webbrowser

VERSION = "1.0"
HOST = "127.0.0.1"
DEFAULT_PORT = 8765
HOME_DIR = Path.home()
INSTALL_DIR = HOME_DIR / ".studiorec"

MAX_CHUNK_BYTES = 16 * 1024 * 1024
MAX_UPLOAD_BYTES = 4 * 1024 * 1024 * 1024  # 4 GiB
MAX_JSON_BYTES = 1024 * 1024
MAX_LIST_ITEMS = 5000
FFMPEG_TIMEOUT = 6 * 3600
REQUEST_TIMEOUT = 300  # seconds of socket inactivity before a stalled client is dropped

PROVIDERS = {
    "claude": {
        "name": "Claude Code",
        "cli": "claude",
        "login_command": "claude auth login",
        "install_hint": "npm install -g @anthropic-ai/claude-code",
        "probe": ("auth", "status"),
    },
    "codex": {
        "name": "Codex",
        "cli": "codex",
        "login_command": "codex login",
        "install_hint": "npm install -g @openai/codex",
        "probe": ("login", "status"),
    },
    "antigravity": {
        "name": "Antigravity",
        "cli": "agy",
        "login_command": "agy login",
        "install_hint": "https://antigravity.google",
        "probe": ("login", "--status"),
    },
    "gemini": {
        "name": "Gemini CLI",
        "cli": "gemini",
        "login_command": "gemini",
        "install_hint": "npm install -g @google/gemini-cli",
        "probe": ("--version",),
    },
}

LAYOUTS = ("loom", "studio", "present", "side", "split", "podcast", "screen")
STAGE_THEMES = ("midnight", "obsidian", "ocean", "sunset", "emerald", "minimal")
CAPTION_STYLES = ("graffiti", "box", "clean")
CAM_SHAPES = ("circle", "rounded")
LOGO_POSITIONS = ("tl", "tr", "bl", "br")
LANGS = ("he", "en")

ENGINE_COMMANDS = {
    "prepare",
    "enhance",
    "transcribe",
    "autocut",
    "claude",
    "ai_edit",
    "ai_animate",
    "ai_director",
    "ai_clips",
    "render",
    "render_clips",
    "export_audio",
    "all",
    "director_all",
}

CLIP_ID_RE = re.compile(r"^[\w-]{1,100}$", re.ASCII)
CLIP_FILE_RE = re.compile(r"^clips/[\w.-]+\.mp4$", re.ASCII)
PREVIEW_FILE = ".web-preview.mp4"
MEDIA_MIME = {
    ".mp4": "video/mp4",
    ".mov": "video/quicktime",
    ".webm": "video/webm",
    ".wav": "audio/wav",
    ".mp3": "audio/mpeg",
    ".m4a": "audio/mp4",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".srt": "text/plain; charset=utf-8",
    ".json": "application/json; charset=utf-8",
}

DEFAULT_EDIT = {
    "layout": "loom",
    "lang": "he",
    "captions": True,
    "caption_style": "graffiti",
    "remove_silence": True,
    "enhance": True,
    "cam_x": 0.86,
    "cam_y": 0.78,
    "cam_size": 0.25,
    "trim_start": 0.0,
    "trim_end": None,
    "cuts": [],
    "intro": None,
    "outro": None,
    "chapters": [],
    "clips": [],
    "ai_summary": None,
    "voice_commands": True,
    "claude_auto": False,
    "logo": None,
    "logo_pos": "tr",
    "logo_size": 0.12,
    "logo_opacity": 0.85,
    "background": "none",
    "background_blur": 0.65,
    "background_preset": "ocean",
    "background_image": None,
    "stage_theme": "midnight",
    "cam_shape": "circle",
    "screen_padding": 0.0,
    "screen_radius": 18.0,
    "fps": 30,
    "include_system_audio": True,
    "sfx_enabled": True,
    "ai_provider": "claude",
    "animations": [],
    "scene_changes": [],
}


class RequestError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def quiet_flags() -> int:
    return getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0


def add_tool_paths():
    extra = [
        INSTALL_DIR / "bin",
        INSTALL_DIR / "venv" / ("Scripts" if os.name == "nt" else "bin"),
        HOME_DIR / ".local/bin",
        HOME_DIR / ".claude/local",
        HOME_DIR / ".npm-global/bin",
        HOME_DIR / ".bun/bin",
        Path("/opt/homebrew/opt/ffmpeg-full/bin"),
        Path("/usr/local/opt/ffmpeg-full/bin"),
        Path("/opt/homebrew/bin"),
        Path("/usr/local/bin"),
        Path("/Applications/Antigravity.app/Contents/Resources/app/bin"),
    ]
    if os.name == "nt":
        for var, suffix in (
            ("APPDATA", "npm"),
            ("LOCALAPPDATA", "Programs/Antigravity/resources/app/bin"),
            ("LOCALAPPDATA", "Microsoft/WinGet/Links"),
            ("ProgramFiles", "Antigravity/resources/app/bin"),
        ):
            val = os.environ.get(var)
            if val:
                extra.append(Path(val) / suffix)
        try:
            import winreg

            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
                user_path = os.path.expandvars(winreg.QueryValueEx(key, "Path")[0])
                for p in user_path.split(os.pathsep):
                    if p:
                        extra.append(Path(p))
        except OSError:
            pass
    current = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    merged = list(dict.fromkeys([*(str(p) for p in extra), *current]))
    os.environ["PATH"] = os.pathsep.join(merged)


def resolve_engine_script() -> Path:
    sibling = Path(__file__).with_name("studiorec_engine.py").resolve()
    if sibling.is_file():
        return sibling
    installed = INSTALL_DIR / "engine" / "studiorec_engine.py"
    if installed.is_file():
        return installed
    return sibling


def resolve_engine_python() -> str:
    venv_py = INSTALL_DIR / "venv" / ("Scripts/python.exe" if os.name == "nt" else "bin/python3")
    if venv_py.is_file():
        return str(venv_py)
    return sys.executable


def pick_ffmpeg() -> tuple[str, str]:
    candidates = [
        str(INSTALL_DIR / "bin"),
        "/opt/homebrew/opt/ffmpeg-full/bin",
        "/usr/local/opt/ffmpeg-full/bin",
        *os.get_exec_path(),
    ]
    exe_ext = ".exe" if os.name == "nt" else ""
    for directory in dict.fromkeys(candidates):
        if not directory:
            continue
        ff = Path(directory) / f"ffmpeg{exe_ext}"
        fp = Path(directory) / f"ffprobe{exe_ext}"
        if ff.is_file() and fp.is_file():
            try:
                ok1 = subprocess.run([str(ff), "-version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     timeout=5, creationflags=quiet_flags()).returncode == 0
                ok2 = subprocess.run([str(fp), "-version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     timeout=5, creationflags=quiet_flags()).returncode == 0
                if ok1 and ok2:
                    return str(ff), str(fp)
            except (OSError, subprocess.SubprocessError):
                continue
    return shutil.which("ffmpeg") or "ffmpeg", shutil.which("ffprobe") or "ffprobe"


def sessions_root() -> Path:
    movies = HOME_DIR / "Movies" / "StudioRec"
    videos = HOME_DIR / "Videos" / "StudioRec"
    if sys.platform == "darwin":
        target = movies
    elif movies.is_dir():
        target = movies
    else:
        target = videos
    target.mkdir(parents=True, exist_ok=True)
    return target


def read_json(path: Path, default):
    try:
        with path.open(encoding="utf-8-sig") as fh:
            return json.load(fh)
    except (FileNotFoundError, OSError, ValueError):
        return default


def write_json(path: Path, value):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as fh:
        tmp = Path(fh.name)
    try:
        tmp.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False), encoding="utf-8")
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


def file_exists(path: Path) -> bool:
    return path.is_file() and not path.is_symlink()


def valid_session_dir(root: Path, name: str) -> Path:
    if not name or name.startswith(".") or ".." in name or any(c in name for c in "/\\:\0"):
        raise RequestError("Invalid session name.")
    directory = root / name
    if directory.is_symlink() or not directory.is_dir():
        raise RequestError("Session not found.", 404)
    if directory.resolve().parent != root.resolve():
        raise RequestError("Invalid session path.", 403)
    return directory


def safe_relpath(session_dir: Path, relpath: str) -> Path:
    clean = relpath.strip().lstrip("/")
    if not clean or ".." in clean.split("/") or "\\" in clean or "\0" in clean:
        raise RequestError("Invalid media path.", 400)
    target = session_dir / clean
    try:
        resolved_session = session_dir.resolve()
        resolved_target = target.resolve()
    except OSError:
        raise RequestError("Media file not found.", 404)
    if not resolved_target.is_relative_to(resolved_session):
        raise RequestError("Forbidden media path.", 403)
    if target.is_symlink() or target.parent.is_symlink() or not target.is_file():
        raise RequestError("Media file not found.", 404)
    if target.suffix.lower() not in MEDIA_MIME:
        raise RequestError("Unsupported media type.", 403)
    return target


def find_cli_binary(cli_name: str) -> str | None:
    found = shutil.which(cli_name)
    if found:
        return found
    extra_dirs = [
        INSTALL_DIR / "bin",
        HOME_DIR / ".local/bin",
        HOME_DIR / ".claude/local",
        HOME_DIR / ".npm-global/bin",
        HOME_DIR / ".bun/bin",
        Path("/opt/homebrew/bin"),
        Path("/usr/local/bin"),
        Path("/Applications/Antigravity.app/Contents/Resources/app/bin"),
    ]
    exts = (".exe", ".cmd", ".bat", "") if os.name == "nt" else ("",)
    for d in extra_dirs:
        for ext in exts:
            cand = d / f"{cli_name}{ext}"
            if cand.is_file() and (os.name == "nt" or os.access(cand, os.X_OK)):
                return str(cand)
    return None


def check_provider(provider_id: str) -> dict:
    meta = PROVIDERS[provider_id]
    cli = meta["cli"]
    binary = find_cli_binary(cli)
    base = {
        "id": provider_id,
        "name": meta["name"],
        "cli": cli,
        "installed": bool(binary),
        "authenticated": False,
        "status": "missing",
        "detail": f"Not installed — {meta['install_hint']}",
        "login_command": meta["login_command"],
        "install_hint": meta["install_hint"],
        "binary_path": binary,
    }
    if not binary:
        return base

    try:
        proc = subprocess.run(
            [binary, *meta["probe"]],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=6,
            creationflags=quiet_flags(),
        )
        stdout = (proc.stdout or "").strip()
        stderr = (proc.stderr or "").strip()
        combined = "\n".join(x for x in (stdout, stderr) if x).strip()
        lower = combined.lower()
        rc = proc.returncode
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {**base, "status": "unverified", "detail": f"Installed ({exc.__class__.__name__})"}

    if provider_id == "claude":
        match = re.search(r"\{.*\}", stdout, re.S)
        if match:
            try:
                payload = json.loads(match.group(0))
                if payload.get("loggedIn") is True:
                    parts = []
                    email = (payload.get("email") or "").strip()
                    sub = (payload.get("subscriptionType") or payload.get("planTier") or payload.get("authMethod") or "").strip()
                    if email:
                        parts.append(email)
                    if sub:
                        parts.append(f"({sub})")
                    detail = " ".join(parts) if parts else "Signed in"
                    return {**base, "authenticated": True, "status": "connected", "detail": detail}
                return {**base, "authenticated": False, "status": "signIn",
                        "detail": f"Installed — run `{meta['login_command']}`"}
            except ValueError:
                pass
        if rc == 0 and ("logged in" in lower or '"loggedin":true' in lower) and "not logged in" not in lower:
            return {**base, "authenticated": True, "status": "connected", "detail": "Signed in"}
        return {**base, "authenticated": False, "status": "signIn",
                "detail": f"Installed — run `{meta['login_command']}`"}

    if provider_id == "codex":
        if rc == 0 and "logged in" in lower and "not logged in" not in lower:
            first_line = next((ln.strip() for ln in combined.splitlines() if ln.strip()), "Logged in")
            return {**base, "authenticated": True, "status": "connected", "detail": first_line}
        return {**base, "authenticated": False, "status": "signIn",
                "detail": f"Installed — run `{meta['login_command']}`"}

    if provider_id == "antigravity":
        if rc == 0 and ("signed in" in lower or "logged in" in lower) and "not signed in" not in lower and "not logged in" not in lower:
            first_line = next((ln.strip() for ln in combined.splitlines() if ln.strip()), "Signed in")
            return {**base, "authenticated": True, "status": "connected", "detail": first_line}
        token = HOME_DIR / ".gemini/antigravity-cli/antigravity-oauth-token"
        if token.is_file() and token.stat().st_size > 0:
            return {**base, "authenticated": True, "status": "cached", "detail": "OAuth token cached"}
        return {**base, "authenticated": False, "status": "signIn",
                "detail": f"Installed — run `{meta['login_command']}`"}

    # gemini CLI check (local OAuth cache / google_accounts.json / CLI env; never prompts for keys)
    gemini_dir = Path(os.environ.get("GEMINI_CLI_HOME") or HOME_DIR) / ".gemini"
    auth_detail = None
    accounts = read_json(gemini_dir / "google_accounts.json", {})
    if isinstance(accounts, dict):
        active = str(accounts.get("active") or "").strip()
        if active:
            auth_detail = active
    if not auth_detail:
        oauth_creds = gemini_dir / "oauth_creds.json"
        creds = read_json(oauth_creds, {})
        if isinstance(creds, dict) and (creds.get("refresh_token") or (oauth_creds.is_file() and oauth_creds.stat().st_size > 2)):
            auth_detail = "Google OAuth"
    if not auth_detail:
        if os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY"):
            auth_detail = "CLI Env Auth"
    ver = stdout.splitlines()[0].strip() if stdout else ""
    suffix = f" · v{ver}" if ver and len(ver) < 24 else ""
    if auth_detail:
        return {**base, "authenticated": True, "status": "connected", "detail": f"{auth_detail}{suffix}"}
    return {**base, "authenticated": False, "status": "signIn",
            "detail": f"Installed{suffix} — run `{meta['login_command']}`"}


def collect_ai_status() -> dict:
    with ThreadPoolExecutor(max_workers=len(PROVIDERS)) as pool:
        rows = list(pool.map(check_provider, PROVIDERS.keys()))
    result = {
        "providers": rows,
        "connected_count": sum(1 for r in rows if r["authenticated"]),
    }
    for r in rows:
        result[r["id"]] = r
    return result


def print_ai_status_table():
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    status = collect_ai_status()
    rows = status["providers"]
    print("\nStudioRec AI CLI Accounts (Zero API Keys — Uses Your Local CLI Logins)")
    print("-" * 82)
    print(f"{'Provider':<14} {'CLI':<8} {'State':<14} {'Detail / Login Command'}")
    print("-" * 82)
    for r in rows:
        if r["authenticated"]:
            state = "[OK] Ready"
        elif r["installed"]:
            state = "[!] Sign in"
        else:
            state = "[-] Missing"
        detail = r["detail"]
        print(f"{r['name']:<14} {r['cli']:<8} {state:<14} {detail}")
    print("-" * 82)
    print(f"Connected: {status['connected_count']}/4\n")


def _probe_python_modules(py_exe: str) -> dict[str, bool]:
    modules = ("pedalboard", "noisereduce", "scipy", "soundfile", "numpy", "PIL", "bidi")
    if Path(py_exe).resolve() == Path(sys.executable).resolve():
        return {m: importlib.util.find_spec(m) is not None for m in modules}
    code = "import importlib.util, json; mods=" + repr(modules) + "; print(json.dumps({m: importlib.util.find_spec(m) is not None for m in mods}))"
    try:
        out = subprocess.check_output([py_exe, "-c", code], text=True, timeout=6, creationflags=quiet_flags())
        data = json.loads(out)
        if isinstance(data, dict):
            return {m: bool(data.get(m, False)) for m in modules}
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return {m: False for m in modules}


def collect_system_status(root: Path) -> dict:
    ff, fp = pick_ffmpeg()
    ff_installed = shutil.which(ff) is not None or Path(ff).is_file()
    ff_version = None
    libass = False
    subtitles_filter = False
    loudnorm = False
    deesser = False
    videotoolbox = False
    if ff_installed:
        try:
            v_out = subprocess.check_output([ff, "-version"], text=True, stderr=subprocess.STDOUT,
                                            timeout=5, creationflags=quiet_flags())
            ff_version = v_out.splitlines()[0].strip() if v_out else None
            libass = "--enable-libass" in v_out
            filters_out = subprocess.check_output([ff, "-hide_banner", "-filters"], text=True,
                                                  stderr=subprocess.DEVNULL, timeout=5, creationflags=quiet_flags())
            subtitles_filter = bool(re.search(r"^\s*\S+\s+subtitles\s+V->V", filters_out, re.M))
            libass = libass or subtitles_filter
            loudnorm = bool(re.search(r"\bloudnorm\b", filters_out))
            deesser = bool(re.search(r"\bdeesser\b", filters_out))
            enc_out = subprocess.check_output([ff, "-hide_banner", "-encoders"], text=True,
                                              stderr=subprocess.DEVNULL, timeout=5, creationflags=quiet_flags())
            videotoolbox = "h264_videotoolbox" in enc_out
        except (OSError, subprocess.SubprocessError):
            ff_installed = False

    whisper_cli = find_cli_binary("whisper-cli") or find_cli_binary("whisper-cpp")
    models_dir = INSTALL_DIR / "models"
    he_model = models_dir / "ggml-ivrit-turbo.bin"
    en_model = models_dir / "ggml-large-v3-turbo.bin"

    def model_info(path: Path, label: str) -> dict:
        exists = path.is_file() and path.stat().st_size > 0
        size_mb = round(path.stat().st_size / (1024 * 1024), 1) if exists else 0.0
        return {"name": path.name, "label": label, "installed": exists, "size_mb": size_mb, "path": str(path)}

    py_exe = resolve_engine_python()
    mods = _probe_python_modules(py_exe)
    mastering_mod = (Path(__file__).with_name("audio_mastering.py").is_file()
                     or (INSTALL_DIR / "engine" / "audio_mastering.py").is_file())

    return {
        "platform": sys.platform,
        "sessions_root": str(root),
        "engine_path": str(resolve_engine_script()),
        "ffmpeg": {
            "installed": ff_installed,
            "path": ff if ff_installed else None,
            "ffprobe_path": fp if ff_installed else None,
            "version": ff_version,
            "libass": libass,
            "subtitles_filter": subtitles_filter,
            "loudnorm": loudnorm,
            "deesser": deesser,
            "videotoolbox": videotoolbox,
        },
        "whisper": {
            "cli_installed": bool(whisper_cli),
            "cli_path": whisper_cli,
            "models": {
                "he": model_info(he_model, "ivrit.ai Hebrew Turbo (ggml-ivrit-turbo.bin)"),
                "en": model_info(en_model, "Whisper Large-v3-Turbo English (ggml-large-v3-turbo.bin)"),
            },
        },
        "audio": {
            "pedalboard": mods["pedalboard"],
            "noisereduce": mods["noisereduce"],
            "scipy": mods["scipy"],
            "soundfile": mods["soundfile"],
            "numpy": mods["numpy"],
            "deepfilter": bool(find_cli_binary("deepFilter")),
            "mastering_module": mastering_mod,
            "sfx_ready": mods["numpy"] and mods["soundfile"],
        },
        "python": {
            "executable": py_exe,
            "version": sys.version.split()[0],
            "pillow": mods["PIL"],
            "bidi": mods["bidi"],
        },
    }


def probe_media(ffprobe_bin: str, *args) -> str:
    return subprocess.check_output(
        [ffprobe_bin, "-v", "error", *map(str, args)],
        stdin=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=20,
        creationflags=quiet_flags(),
    ).decode("utf-8", errors="replace").strip()


def media_duration(ffprobe_bin: str, path: Path) -> float | None:
    try:
        raw = probe_media(ffprobe_bin, "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", path)
        sec = float(raw)
        return sec if math.isfinite(sec) and sec > 0 else None
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def media_has_audio(ffprobe_bin: str, path: Path) -> bool:
    try:
        out = probe_media(ffprobe_bin, "-select_streams", "a:0", "-show_entries", "stream=index", "-of", "csv=p=0", path)
        return bool(out.strip())
    except (OSError, subprocess.SubprocessError):
        return False


def run_ffmpeg_sync(ffmpeg_bin: str, *args, log_fn=None):
    cmd = [ffmpeg_bin, "-hide_banner", "-loglevel", "warning", "-nostdin", "-y", *map(str, args)]
    if log_fn:
        log_fn("$ " + " ".join(cmd[:8]) + (" ..." if len(cmd) > 8 else ""))
    try:
        res = subprocess.run(
            cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=quiet_flags(),
            timeout=FFMPEG_TIMEOUT,
        )
    except FileNotFoundError:
        raise RequestError("ffmpeg is not installed.", 500)
    except subprocess.TimeoutExpired:
        raise RequestError("ffmpeg timed out.", 500)
    if res.stdout and log_fn:
        for line in res.stdout.splitlines():
            if line.strip():
                log_fn(line)
    if res.returncode != 0:
        tail = (res.stdout or "").strip()[-300:]
        hint = "Disk is full. " if "no space left" in tail.lower() else ""
        raise RequestError(f"ffmpeg failed (exit {res.returncode}). {hint}{tail}")


def build_web_preview(session: Path, ffmpeg_bin: str, ffprobe_bin: str, log_fn=None):
    source = next((session / name for name in ("screen.mov", "camera.mov", "final.mp4") if file_exists(session / name)), None)
    if source is None:
        return
    mic = session / "mic_clean.wav" if file_exists(session / "mic_clean.wav") else session / "mic.wav"
    has_mic = file_exists(mic)
    args = ["-i", source]
    if has_mic:
        args.extend(("-i", mic))
    args.extend(("-map", "0:v:0"))
    if has_mic and media_has_audio(ffprobe_bin, source):
        args.extend(("-filter_complex", "[0:a:0]volume=-6dB[sys];[1:a:0][sys]amix=inputs=2:duration=first:normalize=0[a]",
                     "-map", "[a]"))
    else:
        args.extend(("-map", "1:a:0" if has_mic else "0:a:0?"))
    tmp = session / ".web-preview.part.mp4"
    try:
        run_ffmpeg_sync(
            ffmpeg_bin,
            *args,
            "-vf", "scale=w='min(1280,iw)':h='min(720,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2",
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "24", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart",
            tmp,
            log_fn=log_fn,
        )
        tmp.replace(session / PREVIEW_FILE)
    finally:
        tmp.unlink(missing_ok=True)


def session_summary(path: Path, ffprobe_bin: str | None = None) -> dict:
    edit = read_json(path / "edit.json", {})
    meta = read_json(path / "session.json", {})
    clips = edit.get("clips") if isinstance(edit.get("clips"), list) else []
    rendered_clips = [c.get("output_file") for c in clips if isinstance(c, dict) and c.get("output_file")
                      and file_exists(path / str(c.get("output_file")))]
    dur = meta.get("duration") if isinstance(meta, dict) else None
    if dur is None and ffprobe_bin:
        for cand in ("final.mp4", "mic.wav", "screen.mov", "camera.mov"):
            if file_exists(path / cand):
                dur = media_duration(ffprobe_bin, path / cand)
                if dur:
                    break
    return {
        "name": path.name,
        "id": path.name,
        "layout": edit.get("layout") or (meta.get("initialLayout") if isinstance(meta, dict) else None) or "loom",
        "lang": edit.get("lang") or "he",
        "has_screen": file_exists(path / "screen.mov") or file_exists(path / "screen_001.mov"),
        "has_camera": file_exists(path / "camera.mov") or file_exists(path / "camera_001.mov"),
        "has_mic": file_exists(path / "mic.wav") or file_exists(path / "mic_001.wav"),
        "has_mic_clean": file_exists(path / "mic_clean.wav"),
        "has_final": file_exists(path / "final.mp4"),
        "has_preview": file_exists(path / PREVIEW_FILE),
        "has_segments": file_exists(path / "segments.json"),
        "clips_count": len(clips),
        "rendered_clips_count": len(rendered_clips),
        "duration": round(float(dur), 2) if isinstance(dur, (int, float)) else None,
        "mtime": int(path.stat().st_mtime),
    }


def session_detail(path: Path, ffprobe_bin: str) -> dict:
    raw_edit = read_json(path / "edit.json", {})
    meta = read_json(path / "session.json", {})
    edit = dict(DEFAULT_EDIT)
    if isinstance(meta, dict):
        for src, dst in (("initialLayout", "layout"), ("initialTheme", "stage_theme"),
                         ("initialCamShape", "cam_shape"), ("sceneChanges", "scene_changes")):
            if meta.get(src) is not None:
                edit[dst] = meta[src]
    if isinstance(raw_edit, dict):
        edit.update(raw_edit)

    valid_clips = []
    for clip in edit.get("clips") or []:
        if not isinstance(clip, dict):
            continue
        c = dict(clip)
        out = c.get("output_file")
        if not (isinstance(out, str) and CLIP_FILE_RE.fullmatch(out) and not (path / "clips").is_symlink() and file_exists(path / out)):
            c["output_file"] = None
        valid_clips.append(c)
    edit["clips"] = valid_clips

    clips_files = []
    clips_dir = path / "clips"
    if clips_dir.is_dir() and not clips_dir.is_symlink():
        clips_files = sorted(f"clips/{p.name}" for p in clips_dir.glob("*.mp4") if file_exists(p))

    dur = None
    for cand in ("mic.wav", "screen.mov", "camera.mov", "final.mp4"):
        if file_exists(path / cand):
            dur = media_duration(ffprobe_bin, path / cand)
            if dur:
                break

    needs_prepare = (
        (not file_exists(path / "screen.mov") and file_exists(path / "screen_001.mov"))
        or (not file_exists(path / "camera.mov") and file_exists(path / "camera_001.mov"))
        or (not file_exists(path / "mic.wav") and file_exists(path / "mic_001.wav"))
        or not file_exists(path / "edit.json")
    )

    return {
        "name": path.name,
        "id": path.name,
        "path": str(path),
        "edit": edit,
        "segments": read_json(path / "segments.json", []),
        "session": meta if isinstance(meta, dict) else {},
        "files": {
            "screen": "screen.mov" if file_exists(path / "screen.mov") else None,
            "camera": "camera.mov" if file_exists(path / "camera.mov") else None,
            "mic": "mic.wav" if file_exists(path / "mic.wav") else None,
            "mic_clean": "mic_clean.wav" if file_exists(path / "mic_clean.wav") else None,
            "final": "final.mp4" if file_exists(path / "final.mp4") else None,
            "preview": PREVIEW_FILE if file_exists(path / PREVIEW_FILE) else None,
            "transcript_srt": "transcript.srt" if file_exists(path / "transcript.srt") else None,
            "claude_notes": "claude_notes.txt" if file_exists(path / "claude_notes.txt") else None,
            "clips": clips_files,
        },
        "duration": round(dur, 3) if dur else None,
        "needs_prepare": needs_prepare,
    }


def sanitize_edit_update(current: dict, payload: dict) -> dict:
    updated = dict(current)
    src = payload.get("edit") if isinstance(payload.get("edit"), dict) else payload

    enum_rules = {
        "layout": LAYOUTS,
        "stage_theme": STAGE_THEMES,
        "caption_style": CAPTION_STYLES,
        "cam_shape": CAM_SHAPES,
        "logo_pos": LOGO_POSITIONS,
        "lang": LANGS,
        "ai_provider": tuple(PROVIDERS.keys()),
    }
    for key, allowed in enum_rules.items():
        if key in src:
            val = src[key]
            if val not in allowed:
                raise RequestError(f"Invalid {key}: {val}")
            updated[key] = val

    bool_keys = ("captions", "remove_silence", "enhance", "voice_commands",
                 "claude_auto", "include_system_audio", "sfx_enabled")
    for key in bool_keys:
        if key in src:
            if type(src[key]) is not bool:
                raise RequestError(f"Expected boolean for {key}.")
            updated[key] = src[key]

    if "fps" in src:
        fps = src["fps"]
        if fps not in (30, 60):
            raise RequestError("fps must be 30 or 60.")
        updated["fps"] = int(fps)

    float_ranges = {
        "cam_x": (0.0, 1.0),
        "cam_y": (0.0, 1.0),
        "cam_size": (0.05, 0.85),
        "screen_padding": (0.0, 0.22),
        "screen_radius": (0.0, 200.0),
        "trim_start": (0.0, 86400.0),
        "logo_size": (0.01, 0.8),
        "logo_opacity": (0.0, 1.0),
        "background_blur": (0.0, 1.0),
    }
    for key, (lo, hi) in float_ranges.items():
        if key in src and src[key] is not None:
            try:
                num = float(src[key])
            except (TypeError, ValueError):
                raise RequestError(f"Invalid number for {key}.")
            if not math.isfinite(num):
                raise RequestError(f"Invalid number for {key}.")
            updated[key] = min(hi, max(lo, num))

    if "trim_end" in src:
        val = src["trim_end"]
        if val is None or val == "":
            updated["trim_end"] = None
        else:
            try:
                num = float(val)
                if not math.isfinite(num) or num < 0:
                    raise ValueError
                updated["trim_end"] = num
            except (TypeError, ValueError):
                raise RequestError("Invalid trim_end.")

    if "ai_summary" in src:
        updated["ai_summary"] = str(src["ai_summary"])[:3000] if src["ai_summary"] is not None else None

    for list_key in ("cuts", "animations", "chapters", "clips", "scene_changes"):
        if list_key in src:
            items = src[list_key]
            if not isinstance(items, list):
                raise RequestError(f"Expected array for {list_key}.")
            if len(items) > MAX_LIST_ITEMS or not all(isinstance(i, dict) for i in items):
                raise RequestError(f"{list_key} must be a list of at most {MAX_LIST_ITEMS} objects.")
            updated[list_key] = items

    # Single cut toggle shorthand: {"cut_toggle": {"index": 0, "accepted": false}}
    if isinstance(payload.get("cut_toggle"), dict):
        idx = payload["cut_toggle"].get("index")
        acc = payload["cut_toggle"].get("accepted")
        cuts = list(updated.get("cuts") or [])
        if type(idx) is not int or not 0 <= idx < len(cuts) or type(acc) is not bool:
            raise RequestError("Invalid cut_toggle payload.")
        cuts[idx] = {**cuts[idx], "accepted": acc}
        updated["cuts"] = cuts

    return updated


def kill_process_tree(proc: subprocess.Popen, grace: float = 5.0):
    """Stop an engine job together with the ffmpeg/whisper children it started."""
    if proc.poll() is not None:
        return
    try:
        if os.name == "nt":
            subprocess.run(["taskkill", "/PID", str(proc.pid), "/T", "/F"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15,
                           creationflags=quiet_flags())
            return
        os.killpg(proc.pid, signal.SIGTERM)  # the engine turns SIGTERM into a clean shutdown
    except (OSError, subprocess.SubprocessError):
        return

    def reap():
        try:
            proc.wait(timeout=grace)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass

    threading.Thread(target=reap, daemon=True).start()


class Job:
    def __init__(self, cmd: str, session_name: str, argv: list[str] | None = None):
        self.id = uuid.uuid4().hex[:16]
        self.cmd = cmd
        self.session_name = session_name
        self.argv = argv or []
        self.running = True
        self.ok = True
        self.error: str | None = None
        self.result: dict | None = None
        self.lines: deque[str] = deque(maxlen=1000)
        self.offset = 0
        self.lock = threading.Lock()
        self.started_at = time.time()
        self.finished_at: float | None = None
        self.proc: subprocess.Popen | None = None
        self.cancelled = False

    def append_log(self, line: str):
        clean = line.rstrip("\r\n")[:4000]
        if not clean:
            return
        with self.lock:
            self.lines.append(clean)
            self.offset += 1

    def snapshot(self, since: int = 0) -> dict:
        with self.lock:
            start = self.offset - len(self.lines)
            all_lines = list(self.lines)
            sliced = all_lines[max(0, since - start):]
            return {
                "id": self.id,
                "cmd": self.cmd,
                "session": self.session_name,
                "running": self.running,
                "ok": self.ok,
                "error": self.error,
                "result": self.result,
                "log": all_lines,
                "lines": sliced,
                "next": self.offset,
                "elapsed_s": round((self.finished_at or time.time()) - self.started_at, 2),
            }

    def run_process(self, args: list[str]):
        env = {**os.environ, "PYTHONIOENCODING": "utf-8", "PYTHONUNBUFFERED": "1"}
        self.append_log(f"> {' '.join(args)}")
        try:
            # Own process group on POSIX so a cancel reaches ffmpeg/whisper, not just the engine.
            proc = subprocess.Popen(
                args,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=env,
                creationflags=quiet_flags(),
                start_new_session=os.name != "nt",
            )
            with self.lock:
                self.proc = proc
            if self.cancelled:
                kill_process_tree(proc)
            assert proc.stdout is not None
            buf = ""
            while True:
                ch = proc.stdout.read(1)
                if not ch:
                    if buf:
                        self.append_log(buf)
                    break
                if ch in ("\n", "\r"):
                    if buf:
                        self.append_log(buf)
                        buf = ""
                else:
                    buf += ch
            rc = proc.wait()
            with self.lock:
                self.running = False
                self.finished_at = time.time()
                if rc == 0:
                    self.ok = True
                    self.result = {"session": self.session_name, "cmd": self.cmd}
                else:
                    self.ok = False
                    self.error = "Cancelled" if self.cancelled else f"Engine exited with code {rc}"
            if rc != 0:
                self.append_log(f"ERROR: Engine exited with code {rc}")
        except (OSError, subprocess.SubprocessError) as exc:
            with self.lock:
                self.running = False
                self.ok = False
                self.error = str(exc)
                self.finished_at = time.time()
            self.append_log(f"ERROR: {exc}")

    def cancel(self) -> bool:
        with self.lock:
            if not self.running:
                return False
            self.cancelled = True
            proc = self.proc
        if proc is not None:
            kill_process_tree(proc)
        return True

    def run_callable(self, fn):
        try:
            res = fn(self)
            with self.lock:
                self.running = False
                self.ok = True
                self.result = res
                self.finished_at = time.time()
        except Exception as exc:
            with self.lock:
                self.running = False
                self.ok = False
                self.error = str(exc)
                self.finished_at = time.time()
            self.append_log(f"ERROR: {exc}")


class StudioServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, port: int, root: Path):
        self.root = root
        self.root.mkdir(parents=True, exist_ok=True)
        self.incoming = self.root / ".incoming"
        self.incoming.mkdir(exist_ok=True)
        # Uploads interrupted by a crash or a force-quit leave multi-GB staging folders behind.
        for stale in self.incoming.glob("up-*"):
            try:
                if time.time() - stale.stat().st_mtime > 3600:
                    shutil.rmtree(stale, ignore_errors=True)
            except OSError:
                pass
        self.ffmpeg, self.ffprobe = pick_ffmpeg()
        self.engine = resolve_engine_script()
        self.engine_python = resolve_engine_python()
        self.jobs: dict[str, Job] = {}
        self.lock = threading.Lock()
        super().__init__((HOST, port), Handler)

    @property
    def port(self) -> int:
        return int(self.server_port)

    def start_engine_job(self, cmd: str, session_name: str, args: list[str]) -> Job:
        with self.lock:
            if any(j.running and j.session_name == session_name for j in self.jobs.values()):
                raise RequestError("A job is already running for this session.", 409)
            job = Job(cmd, session_name, args)
            self.jobs[job.id] = job
            self._prune_jobs_locked()
            threading.Thread(target=job.run_process, args=(args,), daemon=True).start()
            return job

    def start_custom_job(self, cmd: str, session_name: str, fn) -> Job:
        with self.lock:
            if any(j.running and j.session_name == session_name for j in self.jobs.values()):
                raise RequestError("A job is already running for this session.", 409)
            job = Job(cmd, session_name)
            self.jobs[job.id] = job
            self._prune_jobs_locked()
            threading.Thread(target=job.run_callable, args=(fn,), daemon=True).start()
            return job

    def shutdown_jobs(self):
        with self.lock:
            running = [j for j in self.jobs.values() if j.running]
        for job in running:
            job.cancel()
        deadline = time.time() + 8
        while time.time() < deadline and any(j.running for j in running):
            time.sleep(0.1)

    def _prune_jobs_locked(self):
        if len(self.jobs) > 100:
            done_id = next((jid for jid, j in self.jobs.items() if not j.running), None)
            if done_id:
                del self.jobs[done_id]


def parse_multipart_to_dir(rfile, content_type: str, content_length: int, staging: Path) -> tuple[dict[str, Path], dict[str, str]]:
    """Stream multipart/form-data cleanly without Python's removed cgi module."""
    m = re.search(r'boundary=(?:"([^"]+)"|([^;\s]+))', content_type, re.I)
    if not m:
        raise RequestError("Missing multipart boundary.")
    boundary = (m.group(1) or m.group(2)).encode("latin-1")
    delim = b"--" + boundary

    files: dict[str, Path] = {}
    fields: dict[str, str] = {}
    remaining = content_length
    buf = b""
    eof = False

    def fill(min_bytes: int):
        nonlocal buf, remaining, eof
        while len(buf) < min_bytes and remaining > 0 and not eof:
            chunk = rfile.read(min(remaining, 1024 * 1024))
            if not chunk:
                eof = True
                break
            remaining -= len(chunk)
            buf += chunk

    # Discard preamble up to first boundary
    while True:
        fill(len(delim) + 64)
        idx = buf.find(delim)
        if idx != -1:
            buf = buf[idx + len(delim):]
            break
        if eof or remaining == 0:
            raise RequestError("Malformed multipart payload.")
        if len(buf) > len(delim):
            buf = buf[-len(delim):]

    while True:
        fill(4)
        if buf.startswith(b"--"):
            break
        if buf.startswith(b"\r\n"):
            buf = buf[2:]
        elif buf.startswith(b"\n"):
            buf = buf[1:]
        else:
            break

        # Read headers
        while True:
            hdr_end = buf.find(b"\r\n\r\n")
            sep_len = 4
            if hdr_end == -1:
                hdr_end = buf.find(b"\n\n")
                sep_len = 2
            if hdr_end != -1:
                break
            if eof or remaining == 0 or len(buf) > 64 * 1024:
                raise RequestError("Malformed multipart headers.")
            fill(len(buf) + 4096)

        header_raw = buf[:hdr_end].decode("utf-8", errors="replace")
        buf = buf[hdr_end + sep_len:]

        disp_match = re.search(r'Content-Disposition:\s*form-data;([^\r\n]+)', header_raw, re.I)
        if not disp_match:
            raise RequestError("Missing Content-Disposition header.")
        disp = disp_match.group(1)
        name_m = re.search(r'\bname="([^"]+)"', disp)
        if not name_m:
            raise RequestError("Missing multipart field name.")
        field_name = name_m.group(1)
        file_m = re.search(r'\bfilename="([^"]*)"', disp)
        is_file = bool(file_m and file_m.group(1)) or field_name in ("screen", "camera", "mic", "import", "file", "video")

        needle_crlf = b"\r\n" + delim
        needle_lf = b"\n" + delim
        keep_tail = len(needle_crlf)

        if is_file:
            safe_key = re.sub(r"[^a-zA-Z0-9_-]", "_", field_name)[:32] or "file"
            ext = Path(file_m.group(1)).suffix[:12] if (file_m and file_m.group(1)) else ".bin"
            ext = re.sub(r"[^.a-zA-Z0-9]", "", ext) or ".bin"
            dest = staging / f"upload_{safe_key}{ext}"
            with dest.open("wb") as out_fh:
                while True:
                    fill(1024 * 1024)
                    i1 = buf.find(needle_crlf)
                    i2 = buf.find(needle_lf)
                    candidates = [x for x in ((i1, 2), (i2, 1)) if x[0] != -1]
                    if candidates:
                        pos, skip = min(candidates, key=lambda item: item[0])
                        out_fh.write(buf[:pos])
                        buf = buf[pos + skip + len(delim):]
                        break
                    if eof or remaining == 0:
                        raise RequestError("Unexpected end of multipart upload.")
                    flush_len = max(0, len(buf) - keep_tail)
                    if flush_len:
                        out_fh.write(buf[:flush_len])
                        buf = buf[flush_len:]
            if dest.stat().st_size > 0:
                files[field_name] = dest
            else:
                dest.unlink(missing_ok=True)
        else:
            collected = bytearray()
            while True:
                fill(65536)
                i1 = buf.find(needle_crlf)
                i2 = buf.find(needle_lf)
                candidates = [x for x in ((i1, 2), (i2, 1)) if x[0] != -1]
                if candidates:
                    pos, skip = min(candidates, key=lambda item: item[0])
                    collected.extend(buf[:pos])
                    buf = buf[pos + skip + len(delim):]
                    break
                if eof or remaining == 0:
                    raise RequestError("Unexpected end of multipart field.")
                flush_len = max(0, len(buf) - keep_tail)
                if flush_len:
                    collected.extend(buf[:flush_len])
                    buf = buf[flush_len:]
                if len(collected) > 1024 * 1024:
                    raise RequestError("Form field too large.", 413)
            fields[field_name] = bytes(collected).decode("utf-8", errors="replace")

    return files, fields


def unique_session_dir(root: Path, preferred: str | None = None) -> Path:
    base = datetime.datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
    if preferred:
        clean = re.sub(r"[^\w.-]+", "-", preferred.strip()).strip(".-")[:60]
        if clean:
            base = clean
    candidate = root / base
    idx = 2
    while candidate.exists():
        candidate = root / f"{base}-{idx}"
        idx += 1
    return candidate


def finalize_media_session(
    server: StudioServer,
    staging: Path,
    files: dict[str, Path],
    fields: dict[str, str],
) -> dict:
    ff = server.ffmpeg
    fp = server.ffprobe
    mode = (fields.get("mode") or "").strip().lower()
    import_file = files.get("import") or files.get("file") or files.get("video")
    if not mode:
        mode = "import" if import_file and not (files.get("screen") or files.get("camera")) else "record"

    if mode == "import":
        if not import_file:
            raise RequestError("No video file provided in upload.")
        run_ffmpeg_sync(
            ff,
            "-protocol_whitelist", "file", "-fflags", "+genpts",
            "-i", import_file,
            "-map", "0:v:0",
            "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "19", "-pix_fmt", "yuv420p",
            "-an",
            staging / "screen.mov",
        )
        if media_has_audio(fp, import_file):
            run_ffmpeg_sync(
                ff, "-protocol_whitelist", "file", "-i", import_file, "-map", "0:a:0", "-ac", "1", "-ar", "48000",
                "-c:a", "pcm_s24le", staging / "mic.wav",
            )
    else:
        screen_in = files.get("screen")
        camera_in = files.get("camera")
        mic_in = files.get("mic")
        if not screen_in and not camera_in:
            raise RequestError("Provide at least a screen or camera recording.")
        if screen_in:
            run_ffmpeg_sync(
                ff,
                "-protocol_whitelist", "file", "-fflags", "+genpts",
                "-i", screen_in,
                "-map", "0:v:0",
                "-map", "0:a:0?" if mic_in else "-0:a?",
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-r", "30",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "19", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "192k",
                staging / "screen.mov",
            )
        if camera_in:
            run_ffmpeg_sync(
                ff,
                "-protocol_whitelist", "file", "-fflags", "+genpts",
                "-i", camera_in,
                "-map", "0:v:0",
                "-an",
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-r", "30",
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "19", "-pix_fmt", "yuv420p",
                staging / "camera.mov",
            )
        if mic_in:
            primary = staging / ("screen.mov" if (staging / "screen.mov").is_file() else "camera.mov")
            dur = media_duration(fp, primary)
            dur_args = ("-af", "apad", "-t", f"{dur:.6f}") if dur else ()
            run_ffmpeg_sync(
                ff, "-protocol_whitelist", "file", "-i", mic_in, "-map", "0:a:0", "-ac", "1", "-ar", "48000",
                *dur_args, "-c:a", "pcm_s24le", staging / "mic.wav",
            )
        elif screen_in and media_has_audio(fp, screen_in):
            run_ffmpeg_sync(
                ff, "-protocol_whitelist", "file", "-i", screen_in, "-map", "0:a:0", "-ac", "1", "-ar", "48000",
                "-c:a", "pcm_s24le", staging / "mic.wav",
            )

    primary_video = staging / ("screen.mov" if (staging / "screen.mov").is_file() else "camera.mov")
    if not (staging / "mic.wav").is_file():
        dur = media_duration(fp, primary_video) or 1.0
        run_ffmpeg_sync(
            ff, "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", f"{dur:.6f}",
            "-c:a", "pcm_s24le", staging / "mic.wav",
        )

    # Save session.json metadata if supplied
    session_meta = {}
    if fields.get("session_json"):
        try:
            parsed = json.loads(fields["session_json"])
            if isinstance(parsed, dict):
                session_meta.update(parsed)
        except ValueError:
            pass
    if fields.get("markers"):
        try:
            m = json.loads(fields["markers"])
            if isinstance(m, list):
                session_meta["markers"] = m
        except ValueError:
            pass
    if fields.get("scene_changes"):
        try:
            sc = json.loads(fields["scene_changes"])
            if isinstance(sc, list):
                session_meta["sceneChanges"] = sc
        except ValueError:
            pass
    if fields.get("layout") in LAYOUTS:
        session_meta["initialLayout"] = fields["layout"]
    if fields.get("stage_theme") in STAGE_THEMES:
        session_meta["initialTheme"] = fields["stage_theme"]
    session_meta.setdefault("startedAt", datetime.datetime.now(datetime.timezone.utc).isoformat())
    if session_meta:
        write_json(staging / "session.json", session_meta)

    # Clean temp raw uploads before running prepare
    for p in files.values():
        p.unlink(missing_ok=True)

    # Run studiorec_engine.py prepare
    try:
        prepared = subprocess.run(
            [server.engine_python, str(server.engine), "prepare", str(staging)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            creationflags=quiet_flags(),
            timeout=1800,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RequestError(f"Could not prepare the recording: {exc}", 500)
    if prepared.returncode:
        raise RequestError(f"Could not prepare the recording: {(prepared.stdout or '').strip()[-300:]}", 422)

    # Apply requested settings on top of edit.json
    edit = read_json(staging / "edit.json", dict(DEFAULT_EDIT))
    if mode == "import" and "layout" not in fields:
        edit["layout"] = "screen"
    for k, allowed in (("layout", LAYOUTS), ("stage_theme", STAGE_THEMES), ("caption_style", CAPTION_STYLES),
                       ("lang", LANGS), ("ai_provider", tuple(PROVIDERS.keys())), ("cam_shape", CAM_SHAPES)):
        if fields.get(k) in allowed:
            edit[k] = fields[k]
    write_json(staging / "edit.json", edit)

    build_web_preview(staging, ff, fp)

    destination = unique_session_dir(server.root, fields.get("session_name"))
    staging.replace(destination)
    return {"ok": True, "session": destination.name, "detail": session_detail(destination, fp)}


class Handler(BaseHTTPRequestHandler):
    server: StudioServer
    timeout = REQUEST_TIMEOUT

    def log_message(self, _format, *_args):
        pass

    def _allowed_hosts(self) -> set[str]:
        p = self.server.port
        return {f"127.0.0.1:{p}", f"localhost:{p}", f"[::1]:{p}", "127.0.0.1", "localhost", "[::1]"}

    def _check_origin_security(self, is_write: bool):
        host = (self.headers.get("Host") or "").strip().lower()
        if host and host not in self._allowed_hosts():
            raise RequestError("StudioRec accepts loopback Host headers only.", 403)
        if is_write:
            p = self.server.port
            allowed_origins = {f"http://127.0.0.1:{p}", f"http://localhost:{p}", f"http://[::1]:{p}"}
            origin = (self.headers.get("Origin") or "").strip().lower()
            if origin:
                if origin not in allowed_origins:
                    raise RequestError("Cross-origin write rejected.", 403)
            else:
                # No Origin header: only accept requests a browser marks as same-origin / non-browser.
                fetch_site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
                if fetch_site and fetch_site not in ("same-origin", "none"):
                    raise RequestError("Cross-site write rejected.", 403)
            ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if ctype not in ("application/json", "application/octet-stream", "multipart/form-data", "") :
                raise RequestError("Unsupported content type for write.", 415)

    def send_json(self, payload, status: int = 200):
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def send_html(self, html_text: str):
        raw = html_text.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
            "connect-src 'self'; media-src 'self' blob: data:; img-src 'self' blob: data:; "
            "frame-ancestors 'none'; base-uri 'none'",
        )
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def read_json_body(self) -> dict:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            raise RequestError("Invalid Content-Length.")
        if not 0 < length <= MAX_JSON_BYTES:
            raise RequestError("Request body too large or empty.", 413 if length > MAX_JSON_BYTES else 400)
        raw = self.rfile.read(length)
        try:
            data = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            raise RequestError("Invalid JSON body.")
        if not isinstance(data, dict):
            raise RequestError("Expected JSON object.")
        return data

    def do_HEAD(self):
        self._dispatch(False)

    def do_GET(self):
        self._dispatch(False)

    def do_POST(self):
        self._dispatch(True)

    def _dispatch(self, is_write: bool):
        try:
            self._check_origin_security(is_write)
            parsed = urlsplit(self.path)
            path = parsed.path
            query = {k: v[-1] for k, v in parse_qs(parsed.query).items()}
            if is_write:
                self._route_post(path, query)
            else:
                self._route_get(path, query)
        except (BrokenPipeError, ConnectionResetError):
            return
        except RequestError as err:
            self.send_json({"ok": False, "error": str(err)}, err.status)
        except Exception as err:
            self.send_json({"ok": False, "error": str(err)}, 500)

    def _route_get(self, path: str, query: dict[str, str]):
        if path == "/":
            return self.send_html(PAGE)

        if path == "/api/health":
            return self.send_json({"ok": True, "version": VERSION})

        if path == "/api/ai-status":
            return self.send_json(collect_ai_status())

        if path == "/api/system-status":
            return self.send_json(collect_system_status(self.server.root))

        if path == "/api/sessions":
            items = []
            for p in self.server.root.iterdir():
                if p.name.startswith(".") or p.is_symlink() or not p.is_dir():
                    continue
                if any(file_exists(p / n) for n in (
                    "screen.mov", "camera.mov", "mic.wav", "screen_001.mov", "camera_001.mov", "mic_001.wav", "final.mp4"
                )):
                    items.append(session_summary(p, self.server.ffprobe))
            items.sort(key=lambda s: s["name"], reverse=True)
            return self.send_json({"sessions": items, "root": str(self.server.root)})

        # GET /api/session/<name> (plus legacy query ?id=<name>)
        if path == "/api/session" and "id" in query:
            sdir = valid_session_dir(self.server.root, unquote(query["id"]))
            return self.send_json(session_detail(sdir, self.server.ffprobe))

        if path.startswith("/api/session/") and path.count("/") == 3:
            name = unquote(path[len("/api/session/"):])
            sdir = valid_session_dir(self.server.root, name)
            return self.send_json(session_detail(sdir, self.server.ffprobe))

        # GET /api/job/<id>
        if path.startswith("/api/job/") and path.count("/") == 3:
            jid = unquote(path[len("/api/job/"):])
            with self.server.lock:
                job = self.server.jobs.get(jid)
            if not job:
                raise RequestError("Job not found.", 404)
            since = max(0, int(query.get("since", "0")))
            return self.send_json(job.snapshot(since))

        # GET /media/<session>/<relpath>
        if path.startswith("/media/"):
            rest = path[len("/media/"):]
            if "/" not in rest:
                raise RequestError("Invalid media URL.", 404)
            sess_raw, rel_raw = rest.split("/", 1)
            sdir = valid_session_dir(self.server.root, unquote(sess_raw))
            target = safe_relpath(sdir, unquote(rel_raw))
            return self._serve_media_file(target, download=query.get("download") == "1")

        raise RequestError("Endpoint not found.", 404)

    def _route_post(self, path: str, query: dict[str, str]):
        # POST /api/session/<name>/edit
        if path.startswith("/api/session/") and path.endswith("/edit"):
            inner = path[len("/api/session/"):-len("/edit")]
            if not inner or "/" in inner:
                raise RequestError("Invalid session path.", 404)
            sdir = valid_session_dir(self.server.root, unquote(inner))
            payload = self.read_json_body()
            with self.server.lock:
                if any(j.running and j.session_name == sdir.name for j in self.server.jobs.values()):
                    raise RequestError("Wait for running session job to finish before editing.", 409)
                edit_path = sdir / "edit.json"
                current = read_json(edit_path, dict(DEFAULT_EDIT))
                updated = sanitize_edit_update(current, payload)
                write_json(edit_path, updated)
            return self.send_json({"ok": True, "edit": updated})

        # POST /api/session/<name>/segments (save manual transcript edits)
        if path.startswith("/api/session/") and path.endswith("/segments"):
            inner = path[len("/api/session/"):-len("/segments")]
            if not inner or "/" in inner:
                raise RequestError("Invalid session path.", 404)
            sdir = valid_session_dir(self.server.root, unquote(inner))
            payload = self.read_json_body()
            segs = payload.get("segments")
            if not isinstance(segs, list):
                raise RequestError("Expected segments array.")
            if len(segs) > MAX_LIST_ITEMS * 10:
                raise RequestError("Too many segments.", 413)
            cleaned = []
            for sg in segs:
                if isinstance(sg, dict) and "start" in sg and "end" in sg and "text" in sg:
                    try:
                        start, end = float(sg["start"]), float(sg["end"])
                    except (TypeError, ValueError, OverflowError):
                        raise RequestError("Segment start/end must be numbers.")
                    if not (math.isfinite(start) and math.isfinite(end)) or start < 0 or end < start:
                        raise RequestError("Segment times must be finite with 0 <= start <= end.")
                    cleaned.append({"start": start, "end": end, "text": str(sg["text"])[:2000]})
            with self.server.lock:
                if any(j.running and j.session_name == sdir.name for j in self.server.jobs.values()):
                    raise RequestError("Wait for running session job to finish before editing.", 409)
                write_json(sdir / "segments.json", cleaned)
            return self.send_json({"ok": True, "segments": cleaned})

        # POST /api/upload
        if path == "/api/upload":
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                raise RequestError("Invalid Content-Length.")
            if not 0 < length <= MAX_UPLOAD_BYTES:
                raise RequestError("Invalid upload size.", 413)
            ctype = self.headers.get("Content-Type", "")
            staging = Path(tempfile.mkdtemp(prefix="up-", dir=self.server.incoming))
            try:
                if "multipart/form-data" in ctype.lower():
                    files, fields = parse_multipart_to_dir(self.rfile, ctype, length, staging)
                else:
                    # Raw file stream upload (e.g., curl --data-binary)
                    track = query.get("track", "import")
                    if track not in ("screen", "camera", "mic", "import"):
                        track = "import"
                    raw_dest = staging / f"upload_{track}.bin"
                    rem = length
                    with raw_dest.open("wb") as fh:
                        while rem:
                            blk = self.rfile.read(min(rem, 1024 * 1024))
                            if not blk:
                                raise RequestError("Upload ended prematurely.")
                            fh.write(blk)
                            rem -= len(blk)
                    files = {track: raw_dest}
                    fields = {k: v for k, v in query.items()}
                result = finalize_media_session(self.server, staging, files, fields)
                return self.send_json(result)
            except Exception:
                shutil.rmtree(staging, ignore_errors=True)
                raise

        # POST /api/job/<id>/cancel
        if path.startswith("/api/job/") and path.endswith("/cancel"):
            jid = unquote(path[len("/api/job/"):-len("/cancel")])
            with self.server.lock:
                job = self.server.jobs.get(jid)
            if not job:
                raise RequestError("Job not found.", 404)
            return self.send_json({"ok": True, "cancelled": job.cancel()})

        # POST /api/run
        if path == "/api/run":
            data = self.read_json_body()
            cmd = str(data.get("cmd") or data.get("command") or "").strip()
            sess_name = str(data.get("session") or data.get("session_id") or data.get("id") or "").strip()
            sdir = valid_session_dir(self.server.root, unquote(sess_name))

            if cmd == "preview":
                job = self.server.start_custom_job(
                    "preview",
                    sdir.name,
                    lambda j: (build_web_preview(sdir, self.server.ffmpeg, self.server.ffprobe, j.append_log),
                               {"session": sdir.name, "preview": PREVIEW_FILE})[1],
                )
                return self.send_json({"ok": True, "id": job.id, "job": job.id, "cmd": cmd, "session": sdir.name})

            if cmd not in ENGINE_COMMANDS:
                raise RequestError(f"Unsupported engine command: {cmd}")

            args = [self.server.engine_python, str(self.server.engine), cmd, str(sdir)]

            provider = data.get("provider")
            if provider is not None:
                if provider not in PROVIDERS:
                    raise RequestError(f"Invalid provider: {provider}")
                args.extend(["--provider", provider])

            lang = data.get("lang")
            if lang is not None:
                if lang not in LANGS:
                    raise RequestError(f"Invalid lang: {lang}")
                args.extend(["--lang", lang])

            layout = data.get("layout")
            if layout is not None:
                if layout not in LAYOUTS:
                    raise RequestError(f"Invalid layout: {layout}")
                args.extend(["--layout", layout])

            instruction = data.get("instruction")
            if isinstance(instruction, str) and instruction.strip():
                # `=` form: an instruction that starts with "-" must not be parsed as an option.
                args.append("--instruction=" + instruction.strip()[:10000])

            clip_id = data.get("clip_id") or data.get("clip")
            if clip_id is not None:
                if not isinstance(clip_id, str) or not CLIP_ID_RE.fullmatch(clip_id):
                    raise RequestError("Invalid clip_id.")
                args.extend(["--clip-id", clip_id])

            if data.get("auto") is True:
                args.append("--auto")

            job = self.server.start_engine_job(cmd, sdir.name, args)
            return self.send_json({"ok": True, "id": job.id, "job": job.id, "cmd": cmd, "session": sdir.name})

        raise RequestError("Endpoint not found.", 404)

    def _serve_media_file(self, file_path: Path, download: bool = False):
        ctype = MEDIA_MIME.get(file_path.suffix.lower(), "application/octet-stream")
        with file_path.open("rb") as fh:
            size = os.fstat(fh.fileno()).st_size
            start = 0
            end = max(0, size - 1)
            status = 200
            rng = self.headers.get("Range")
            if rng and size > 0:
                m = re.fullmatch(r"bytes=(\d*)-(\d*)", rng.strip())
                if m and m.group(1):
                    start = int(m.group(1))
                    if m.group(2):
                        end = min(end, int(m.group(2)))
                elif m and m.group(2):
                    suffix = int(m.group(2))
                    start = max(0, size - suffix)
                else:
                    start = size
                if start > end or start >= size:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                status = 206

            content_len = 0 if size == 0 else (end - start + 1)
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(content_len))
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            if download:
                self.send_header("Content-Disposition", f"attachment; filename*=UTF-8''{quote(file_path.name)}")
            self.end_headers()
            if self.command != "HEAD" and content_len > 0:
                fh.seek(start)
                rem = content_len
                while rem > 0:
                    blk = fh.read(min(rem, 1024 * 1024))
                    if not blk:
                        break
                    self.wfile.write(blk)
                    rem -= len(blk)


PAGE = r"""<!DOCTYPE html>
<html lang="he" dir="rtl">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>StudioRec — AI Video Studio</title>
<style>
  :root {
    --bg: #080a0f;
    --bg-panel: #0e121a;
    --bg-card: #131924;
    --bg-elev: #1a2130;
    --border: rgba(255, 255, 255, 0.08);
    --border-hi: rgba(255, 255, 255, 0.16);
    --text: #f3f6fc;
    --muted: #8b95ad;
    --dim: #5d6780;
    --accent: #6366f1;
    --accent-2: #8b5cf6;
    --blue: #3b82f6;
    --cyan: #06b6d4;
    --green: #10b981;
    --amber: #f59e0b;
    --pink: #ec4899;
    --red: #ef4444;
    --radius: 12px;
    --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    --sans: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  }
  * { box-sizing: border-box; }
  html, body {
    margin: 0; padding: 0; height: 100%;
    background: var(--bg); color: var(--text);
    font-family: var(--sans); font-size: 13px; line-height: 1.45;
    -webkit-font-smoothing: antialiased;
  }
  button, select, input, textarea {
    font-family: inherit; font-size: inherit; color: inherit;
  }
  button { cursor: pointer; border: 1px solid var(--border); background: var(--bg-elev); border-radius: 8px; padding: 7px 12px; transition: all .15s ease; display: inline-flex; align-items: center; gap: 6px; justify-content: center; }
  button:hover:not(:disabled) { border-color: var(--border-hi); background: #212a3d; }
  button:disabled { opacity: 0.45; cursor: not-allowed; }
  select, input[type="text"], textarea {
    background: #0b0e15; border: 1px solid var(--border); border-radius: 8px; padding: 7px 10px; outline: none;
  }
  select:focus, input[type="text"]:focus, textarea:focus { border-color: var(--accent); }
  .app { display: flex; flex-direction: column; min-height: 100vh; }

  /* Top T3 + Premiere Header */
  .topbar {
    position: sticky; top: 0; z-index: 40;
    display: flex; align-items: center; justify-content: space-between; gap: 12px;
    padding: 10px 18px; background: rgba(11, 14, 21, 0.92);
    backdrop-filter: blur(14px); border-bottom: 1px solid var(--border);
  }
  .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 15px; letter-spacing: -0.2px; }
  .brand-badge {
    width: 30px; height: 30px; border-radius: 8px;
    background: linear-gradient(135deg, #ef4444, #8b5cf6);
    display: grid; place-items: center; font-size: 15px; box-shadow: 0 4px 16px rgba(139, 92, 246, .35);
  }
  .nav-tabs { display: flex; gap: 4px; background: #0a0d13; padding: 4px; border-radius: 10px; border: 1px solid var(--border); }
  .nav-tab {
    background: transparent; border: 1px solid transparent; color: var(--muted);
    padding: 6px 14px; border-radius: 7px; font-weight: 600; font-size: 12.5px;
  }
  .nav-tab.active { background: var(--bg-elev); color: var(--text); border-color: var(--border-hi); box-shadow: 0 2px 8px rgba(0,0,0,0.3); }
  .topbar-right { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .session-select { min-width: 210px; max-width: 280px; font-family: var(--mono); font-size: 12px; }
  .pill-btn {
    background: var(--bg-card); border: 1px solid var(--border); border-radius: 999px;
    padding: 5px 11px; font-size: 12px; display: inline-flex; align-items: center; gap: 6px;
  }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: var(--dim); display: inline-block; flex-shrink: 0; }
  .dot.ok { background: var(--green); box-shadow: 0 0 8px rgba(16,185,129,0.7); }
  .dot.warn { background: var(--amber); box-shadow: 0 0 8px rgba(245,158,11,0.6); }
  .dot.err { background: var(--red); }

  /* Primary Buttons */
  .btn-magic {
    background: linear-gradient(135deg, #6366f1 0%, #8b5cf6 52%, #ec4899 100%);
    border: 0; color: #fff; font-weight: 700; padding: 9px 16px;
    box-shadow: 0 4px 20px rgba(99, 102, 241, 0.35);
  }
  .btn-magic:hover:not(:disabled) { filter: brightness(1.1); background: linear-gradient(135deg, #6366f1 0%, #8b5cf6 52%, #ec4899 100%); }
  .btn-primary { background: var(--blue); border-color: rgba(255,255,255,0.12); color: #fff; font-weight: 600; }
  .btn-primary:hover:not(:disabled) { background: #2563eb; }
  .btn-danger { background: rgba(239, 68, 68, 0.16); border-color: rgba(239, 68, 68, 0.4); color: #fca5a5; }
  .btn-danger:hover:not(:disabled) { background: rgba(239, 68, 68, 0.28); }
  .btn-success { background: rgba(16, 185, 129, 0.18); border-color: rgba(16, 185, 129, 0.45); color: #6ee7b7; }
  .btn-sm { padding: 4px 9px; font-size: 11.5px; border-radius: 6px; }

  .main { flex: 1; padding: 16px 18px 28px; max-width: 1680px; width: 100%; margin: 0 auto; }
  .tab-pane { display: none; }
  .tab-pane.active { display: block; }
  .card {
    background: var(--bg-panel); border: 1px solid var(--border); border-radius: var(--radius); padding: 14px;
  }
  .card-title { font-weight: 700; font-size: 13.5px; margin: 0 0 10px; display: flex; align-items: center; justify-content: space-between; gap: 8px; }

  /* Record Tab */
  .record-grid { display: grid; grid-template-columns: 1fr 340px; gap: 16px; align-items: start; }
  .stage-box {
    background: #05070b; border: 1px solid var(--border); border-radius: 14px; overflow: hidden;
    position: relative; aspect-ratio: 16 / 9; display: grid; place-items: center;
  }
  canvas#recCanvas { width: 100%; height: 100%; display: block; background: #05070b; }
  .rec-hud {
    position: absolute; bottom: 14px; left: 50%; transform: translateX(-50%);
    background: rgba(12, 16, 24, 0.88); backdrop-filter: blur(12px);
    border: 1px solid var(--border-hi); border-radius: 999px; padding: 7px 14px;
    display: flex; align-items: center; gap: 8px; box-shadow: 0 10px 30px rgba(0,0,0,0.55);
  }
  .rec-timer { font-family: var(--mono); font-weight: 700; font-size: 13px; min-width: 54px; text-align: center; }
  .rec-dot { width: 10px; height: 10px; border-radius: 50%; background: var(--red); animation: pulse 1.2s infinite; display: none; }
  .rec-dot.live { display: inline-block; }
  @keyframes pulse { 0%,100% { opacity: 1; } 50% { opacity: 0.35; } }
  .vu-wrap { height: 10px; background: #0a0d14; border: 1px solid var(--border); border-radius: 999px; overflow: hidden; margin-top: 6px; }
  .vu-fill { height: 100%; width: 0%; background: linear-gradient(90deg, #10b981, #f59e0b, #ef4444); transition: width .06s linear; }
  .field { display: flex; flex-direction: column; gap: 5px; margin-bottom: 11px; }
  .field label { font-size: 11.5px; color: var(--muted); font-weight: 600; }
  .upload-bar { display: none; margin-top: 10px; background: var(--bg-card); border: 1px solid var(--border); border-radius: 10px; padding: 10px 12px; }
  .upload-bar.show { display: block; }
  .progress-track { height: 7px; border-radius: 99px; background: #0a0d14; overflow: hidden; margin-top: 6px; }
  .progress-fill { height: 100%; width: 0%; background: linear-gradient(90deg, var(--blue), var(--accent-2)); transition: width .2s ease; }

  /* Premiere AI Magic Studio Tab */
  .magic-bar {
    display: flex; flex-wrap: wrap; align-items: center; gap: 8px;
    background: var(--bg-panel); border: 1px solid var(--border); border-radius: var(--radius);
    padding: 10px 14px; margin-bottom: 14px;
  }
  .studio-grid { display: grid; grid-template-columns: 1fr 350px; gap: 14px; align-items: start; }
  .monitor-card { padding: 12px; }
  .monitor-wrap {
    background: #04060a; border: 1px solid var(--border); border-radius: 10px; overflow: hidden;
    aspect-ratio: 16 / 9; max-height: 460px; width: 100%; display: grid; place-items: center; position: relative;
  }
  .monitor-wrap.portrait { aspect-ratio: 9 / 16; max-height: 480px; margin: 0 auto; width: auto; }
  .monitor-wrap video { width: 100%; height: 100%; object-fit: contain; background: #000; }
  .transport {
    display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
    margin-top: 10px; padding-top: 10px; border-top: 1px solid var(--border);
  }
  .timecode { font-family: var(--mono); font-size: 13px; color: var(--cyan); font-weight: 700; }
  .summary-box {
    margin-top: 10px; padding: 10px 12px; border-radius: 10px;
    background: rgba(99, 102, 241, 0.09); border: 1px solid rgba(99, 102, 241, 0.28);
    font-size: 12.5px; color: #dbe4ff;
  }

  /* Premiere Multi-Track Timeline */
  .timeline-card { margin-top: 12px; padding: 12px; }
  .tl-head { display: flex; align-items: center; justify-content: space-between; margin-bottom: 8px; gap: 8px; flex-wrap: wrap; }
  .tl-scroll { overflow-x: auto; border: 1px solid var(--border); border-radius: 10px; background: #07090e; position: relative; }
  .tl-canvas-inner { position: relative; min-width: 100%; padding-bottom: 8px; }
  .tl-ruler {
    height: 24px; border-bottom: 1px solid var(--border); position: relative; cursor: pointer;
    background: #0b0e16; font-family: var(--mono); font-size: 10px; color: var(--muted); user-select: none;
  }
  .tl-tick { position: absolute; top: 0; bottom: 0; border-inline-start: 1px solid rgba(255,255,255,0.12); padding-inline-start: 4px; padding-top: 4px; }
  .tl-row { display: flex; align-items: center; border-bottom: 1px solid rgba(255,255,255,0.04); height: 34px; position: relative; }
  .tl-row:last-child { border-bottom: 0; }
  .tl-label {
    position: sticky; inset-inline-start: 0; z-index: 6; width: 112px; flex-shrink: 0; height: 100%;
    background: #0d111a; border-inline-end: 1px solid var(--border);
    display: flex; align-items: center; padding: 0 8px; font-size: 11px; font-weight: 600; color: var(--muted);
  }
  .tl-lane { position: relative; flex: 1; height: 100%; cursor: pointer; }
  .tl-block {
    position: absolute; top: 5px; bottom: 5px; border-radius: 5px; padding: 0 6px;
    font-size: 10.5px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
    display: flex; align-items: center; border: 1px solid rgba(255,255,255,0.16);
  }
  .tl-video { background: rgba(59,130,246,0.28); border-color: rgba(59,130,246,0.6); color: #bfdbfe; }
  .tl-audio { background: rgba(16,185,129,0.25); border-color: rgba(16,185,129,0.55); color: #a7f3d0; }
  .tl-cut { background: rgba(239,68,68,0.42); border-color: rgba(239,68,68,0.85); color: #fecaca; }
  .tl-cut.rejected { background: rgba(100,116,139,0.22); border-style: dashed; border-color: rgba(148,163,184,0.45); color: var(--muted); }
  .tl-anim { background: rgba(139,92,246,0.38); border-color: rgba(139,92,246,0.78); color: #ddd6fe; }
  .tl-anim.zoom { background: rgba(6,182,212,0.35); border-color: rgba(6,182,212,0.8); color: #a5f3fc; }
  .tl-clip-social { background: rgba(245,158,11,0.34); border-color: rgba(245,158,11,0.8); color: #fde68a; }
  .tl-clip-story { background: rgba(236,72,153,0.34); border-color: rgba(236,72,153,0.8); color: #fbcfe8; }
  .tl-chapter-pin {
    position: absolute; top: 2px; bottom: 2px; width: 3px; background: var(--amber); border-radius: 2px;
  }
  .tl-playhead {
    position: absolute; top: 0; bottom: 0; width: 2px; background: #ff3b30; pointer-events: none; z-index: 10;
    box-shadow: 0 0 8px rgba(255,59,48,0.8);
  }

  /* Inspector & Lists */
  .subtabs { display: flex; gap: 6px; margin-bottom: 10px; border-bottom: 1px solid var(--border); padding-bottom: 8px; }
  .subtab { background: transparent; border: 1px solid transparent; padding: 5px 10px; font-size: 12px; color: var(--muted); }
  .subtab.active { background: var(--bg-elev); color: var(--text); border-color: var(--border); }
  .item-list { display: flex; flex-direction: column; gap: 7px; max-height: 290px; overflow-y: auto; }
  .list-row {
    background: var(--bg-card); border: 1px solid var(--border); border-radius: 9px; padding: 8px 10px;
    display: flex; align-items: center; justify-content: space-between; gap: 10px;
  }
  .list-row:hover { border-color: var(--border-hi); }
  .badge {
    display: inline-flex; align-items: center; padding: 2px 7px; border-radius: 999px;
    font-size: 10.5px; font-weight: 700; background: rgba(255,255,255,0.08); color: var(--text);
  }
  .badge-ai { background: rgba(139, 92, 246, 0.25); color: #ddd6fe; }
  .badge-cyan { background: rgba(6, 182, 212, 0.22); color: #a5f3fc; }
  .badge-amber { background: rgba(245, 158, 11, 0.24); color: #fde68a; }
  .badge-pink { background: rgba(236, 72, 153, 0.24); color: #fbcfe8; }
  .badge-green { background: rgba(16, 185, 129, 0.22); color: #6ee7b7; }
  .badge-red { background: rgba(239, 68, 68, 0.24); color: #fca5a5; }

  /* Right Sidebar Controls */
  .preset-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 6px; margin-bottom: 12px; }
  .preset-btn { justify-content: flex-start; padding: 7px 9px; font-size: 12px; background: var(--bg-card); }
  .preset-btn.active { border-color: var(--accent); background: rgba(99, 102, 241, 0.16); }
  .theme-swatches { display: grid; grid-template-columns: repeat(3, 1fr); gap: 6px; margin-bottom: 12px; }
  .swatch-btn { padding: 6px 8px; font-size: 11px; background: var(--bg-card); gap: 6px; justify-content: flex-start; }
  .swatch-btn.active { border-color: var(--cyan); }
  .swatch-dot { width: 12px; height: 12px; border-radius: 4px; flex-shrink: 0; border: 1px solid rgba(255,255,255,0.25); }
  .toggle-row { display: flex; align-items: center; justify-content: space-between; padding: 6px 0; border-bottom: 1px solid rgba(255,255,255,0.04); }
  .toggle-row:last-child { border-bottom: 0; }

  /* Log Drawer */
  .log-box {
    margin-top: 12px; background: #05070b; border: 1px solid var(--border); border-radius: 10px;
    padding: 10px 12px; font-family: var(--mono); font-size: 11.5px; color: #b7c3db;
    max-height: 190px; overflow-y: auto; white-space: pre-wrap; word-break: break-word;
  }

  /* 3+3 Clips Tab */
  .clips-section-title { font-size: 14px; font-weight: 700; margin: 16px 0 10px; display: flex; align-items: center; gap: 8px; }
  .clips-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(310px, 1fr)); gap: 14px; }
  .clip-card { display: flex; flex-direction: column; gap: 10px; }
  .clip-video-box {
    aspect-ratio: 9 / 16; max-height: 410px; background: #05070b; border: 1px solid var(--border);
    border-radius: 10px; overflow: hidden; display: grid; place-items: center; width: 100%;
  }
  .clip-video-box video { width: 100%; height: 100%; object-fit: cover; background: #000; }
  .clip-hook { background: rgba(245, 158, 11, 0.14); border: 1px solid rgba(245, 158, 11, 0.3); color: #fde68a; border-radius: 8px; padding: 6px 9px; font-weight: 700; font-size: 12px; }
  .clip-hook.story { background: rgba(236, 72, 153, 0.14); border-color: rgba(236, 72, 153, 0.3); color: #fbcfe8; }

  /* Settings & 4 AI Accounts Tab (T3 Code-style) */
  .ai-cards { display: grid; grid-template-columns: repeat(auto-fill, minmax(300px, 1fr)); gap: 14px; margin-bottom: 18px; }
  .ai-card {
    background: linear-gradient(180deg, rgba(22, 28, 42, 0.9), rgba(14, 18, 26, 0.95));
    border: 1px solid var(--border); border-radius: 14px; padding: 15px; display: flex; flex-direction: column; gap: 10px;
  }
  .ai-card.active-provider { border-color: rgba(99, 102, 241, 0.7); box-shadow: 0 0 0 1px rgba(99, 102, 241, 0.3); }
  .cmd-box {
    display: flex; align-items: center; justify-content: space-between; gap: 8px;
    background: #07090e; border: 1px solid var(--border); border-radius: 8px; padding: 7px 10px;
    font-family: var(--mono); font-size: 11.5px; color: #c7d2fe;
  }
  .sys-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(320px, 1fr)); gap: 14px; }
  .kv-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; padding: 7px 0; border-bottom: 1px solid rgba(255,255,255,0.05); }
  .kv-row:last-child { border-bottom: 0; }

  .toast {
    position: fixed; bottom: 18px; inset-inline-end: 18px; z-index: 90;
    background: #171e2e; border: 1px solid var(--border-hi); color: var(--text);
    padding: 10px 14px; border-radius: 10px; font-weight: 600; box-shadow: 0 12px 30px rgba(0,0,0,0.45);
    display: none;
  }
  .toast.show { display: block; }

  @media (max-width: 1060px) {
    .record-grid, .studio-grid { grid-template-columns: 1fr; }
  }
</style>
</head>
<body>
<div class="app">
  <header class="topbar">
    <div class="brand">
      <div class="brand-badge">🎬</div>
      <div>
        <span>StudioRec</span>
        <span id="envBadge" class="badge" style="margin-inline-start:6px;">Web Studio</span>
      </div>
    </div>

    <nav class="nav-tabs" role="tablist">
      <button class="nav-tab active" data-tab="record" onclick="switchTab('record')" data-i18n="tab_record">🎙️ הקלטה</button>
      <button class="nav-tab" data-tab="studio" onclick="switchTab('studio')" data-i18n="tab_studio">✨ במאי AI ואולפן</button>
      <button class="nav-tab" data-tab="clips" onclick="switchTab('clips')" data-i18n="tab_clips">📱 3+3 קליפים</button>
      <button class="nav-tab" data-tab="settings" onclick="switchTab('settings')" data-i18n="tab_settings">⚙️ הגדרות וחשבונות AI</button>
    </nav>

    <div class="topbar-right">
      <select id="sessionSelect" class="session-select" onchange="selectSession(this.value)"></select>
      <button class="btn-sm" onclick="refreshSessions(true)" title="Refresh">↻</button>
      <button class="pill-btn" onclick="switchTab('settings')">
        <span id="topAiDot" class="dot"></span>
        <span id="topAiLabel">Claude Code</span>
      </button>
      <button class="pill-btn" onclick="toggleLang()" id="langBtn">EN / עב</button>
    </div>
  </header>

  <main class="main">
    <!-- TAB 1: RECORD -->
    <section id="tab-record" class="tab-pane active">
      <div class="record-grid">
        <div>
          <div class="stage-box">
            <canvas id="recCanvas" width="1280" height="720"></canvas>
            <div class="rec-hud">
              <span id="recDot" class="rec-dot"></span>
              <span id="recTimer" class="rec-timer">00:00</span>
              <button id="btnStartRec" class="btn-danger btn-sm" onclick="startRecording()" data-i18n="rec_start">● התחל הקלטה</button>
              <button id="btnPauseRec" class="btn-sm" onclick="togglePauseRecording()" disabled data-i18n="rec_pause">⏸ השהה</button>
              <button id="btnMarkCut" class="btn-sm" onclick="markCutLastSentence()" disabled title="Cut last sentence">✂️ <span data-i18n="rec_cut_prev">מחק משפט</span></button>
              <button id="btnStopRec" class="btn-primary btn-sm" onclick="stopAndSaveRecording()" disabled data-i18n="rec_stop">⏹ סיים ושמור</button>
            </div>
          </div>

          <div id="uploadBar" class="upload-bar">
            <div style="display:flex;justify-content:space-between;align-items:center;">
              <strong id="uploadStatus">מעלה וממיר הקלטה...</strong>
              <span id="uploadPct" style="font-family:var(--mono);">0%</span>
            </div>
            <div class="progress-track"><div id="uploadFill" class="progress-fill"></div></div>
          </div>
        </div>

        <aside class="card">
          <div class="card-title">
            <span data-i18n="rec_setup">הגדרות הקלטה וייבוא</span>
            <button class="btn-sm" onclick="armDevices()" data-i18n="rec_preview">👁️ תצוגה מקדימה</button>
          </div>

          <div class="field">
            <label data-i18n="rec_mode">מקורות הקלטה</label>
            <select id="recMode" onchange="drawPreviewFrame()">
              <option value="screen+cam" data-i18n="mode_sc">מסך + מצלמה + מיקרופון</option>
              <option value="screen" data-i18n="mode_s">מסך + מיקרופון</option>
              <option value="cam" data-i18n="mode_c">מצלמה + מיקרופון</option>
            </select>
          </div>

          <div class="field">
            <label data-i18n="rec_cam">מצלמה</label>
            <select id="camDevice"></select>
          </div>

          <div class="field">
            <label data-i18n="rec_mic">מיקרופון</label>
            <select id="micDevice"></select>
            <div class="vu-wrap"><div id="vuFill" class="vu-fill"></div></div>
          </div>

          <div class="field">
            <label data-i18n="rec_layout">פריסת מצלמה בתצוגה</label>
            <select id="recLayout" onchange="drawPreviewFrame()">
              <option value="loom">Loom Bubble (עיגול)</option>
              <option value="studio">Studio Frame (מסגרת אולפן)</option>
              <option value="present">Slides 70/30</option>
              <option value="side">Half & Half (חצי חצי)</option>
              <option value="split">Reels 9:16</option>
              <option value="podcast">Podcast (מצלמה מלאה)</option>
              <option value="screen">Screen Only (רק מסך)</option>
            </select>
          </div>

          <div class="field">
            <label data-i18n="rec_bubble_pos">מיקום בועת מצלמה</label>
            <select id="recBubblePos" onchange="drawPreviewFrame()">
              <option value="br">פינה ימנית תחתונה</option>
              <option value="bl">פינה שמאלית תחתונה</option>
              <option value="tr">פינה ימנית עליונה</option>
              <option value="tl">פינה שמאלית עליונה</option>
            </select>
          </div>

          <hr style="border:0;border-top:1px solid var(--border);margin:14px 0;">

          <div class="field">
            <label data-i18n="import_title">ייבוא סרטון קיים לעריכה עם AI</label>
            <input id="importFileInput" type="file" accept="video/*,.mp4,.mov,.mkv,.webm" style="display:none" onchange="handleImportVideo(this)" />
            <button class="btn-primary" style="width:100%;" onclick="document.getElementById('importFileInput').click()" data-i18n="import_btn">📥 ייבא וידאו (MP4 / MOV / WebM)</button>
          </div>
        </aside>
      </div>
    </section>

    <!-- TAB 2: PREMIERE AI MAGIC STUDIO -->
    <section id="tab-studio" class="tab-pane">
      <div class="magic-bar">
        <button class="btn-magic" onclick="runEngine('director_all')" id="btnDirectorAll" data-i18n="act_director_all">✨ הפעל במאי AI מלא (כל אורך סרטון)</button>
        <button onclick="runEngine('enhance')" data-i18n="act_enhance">🎙️ נקה סאונד אולפן</button>
        <button onclick="runEngine('transcribe')" data-i18n="act_transcribe">📝 תמלל (ivrit.ai / Whisper)</button>
        <button onclick="runEngine('ai_animate')" data-i18n="act_animate">🔍 הצע זום ואנימציות</button>
        <button class="btn-primary" onclick="runEngine('render')" data-i18n="act_render">🎬 ייצא מאסטר</button>
        <span style="flex:1"></span>
        <span id="jobBadge" class="badge" style="display:none;"></span>
      </div>

      <div id="noSessionBanner" class="card" style="display:none;text-align:center;padding:34px;">
        <h3 style="margin:0 0 8px;" data-i18n="no_session_title">אין עדיין הקלטה נבחרת</h3>
        <p style="color:var(--muted);margin:0 0 14px;" data-i18n="no_session_desc">הקלט מסך ומצלמה או ייבא סרטון קיים בלשונית ההקלטה.</p>
        <button class="btn-primary" onclick="switchTab('record')" data-i18n="go_record">עבור להקלטה וייבוא</button>
      </div>

      <div id="studioWorkspace" class="studio-grid">
        <div>
          <!-- Stage Video Monitor -->
          <div class="card monitor-card">
            <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;gap:8px;flex-wrap:wrap;">
              <div style="display:flex;align-items:center;gap:8px;">
                <strong id="monitorTitle">תצוגת אולפן</strong>
                <span id="monitorSourceBadge" class="badge badge-cyan">—</span>
              </div>
              <div style="display:flex;align-items:center;gap:6px;">
                <button class="btn-sm" onclick="toggleAudioCompare()" id="btnAudioCompare" style="display:none;" data-i18n="audio_ab">🎧 האזן לסאונד אולפן</button>
                <button class="btn-sm" onclick="runEngine('preview')" id="btnBuildPreview" data-i18n="build_preview">🔄 בנה תצוגה מהירה</button>
                <a id="downloadMasterLink" style="display:none;text-decoration:none;">
                  <button class="btn-success btn-sm" type="button" data-i18n="dl_master">⬇️ הורד מאסטר MP4</button>
                </a>
              </div>
            </div>

            <div id="monitorWrap" class="monitor-wrap">
              <video id="studioVideo" controls playsinline preload="metadata"></video>
            </div>

            <audio id="audioComparePlayer" controls style="width:100%;margin-top:8px;display:none;"></audio>

            <div class="transport">
              <div style="display:flex;align-items:center;gap:6px;">
                <button class="btn-sm" onclick="seekRelative(-5)">⏪ 5s</button>
                <button class="btn-sm" onclick="togglePlay()">⏯</button>
                <button class="btn-sm" onclick="seekRelative(5)">5s ⏩</button>
                <span id="playheadClock" class="timecode">00:00 / 00:00</span>
              </div>
              <div style="display:flex;align-items:center;gap:6px;flex:1;min-width:240px;max-width:520px;">
                <input id="aiInstruction" type="text" style="flex:1;" placeholder="הוראה חופשית ל-AI (למשל: מחק את החלק על המחיר)" />
                <button class="btn-sm btn-primary" onclick="runAiInstruction()" data-i18n="run_instruction">הפעל AI</button>
                <button class="btn-sm" onclick="runAiAutoClean()" data-i18n="run_autoclean">נקה גמגומים</button>
              </div>
            </div>

            <div id="aiSummaryBox" class="summary-box" style="display:none;"></div>
          </div>

          <!-- Multi-Track Premiere Timeline -->
          <div class="card timeline-card">
            <div class="tl-head">
              <div style="display:flex;align-items:center;gap:8px;">
                <strong data-i18n="tl_title">ציר זמן רב-ערוצי (Premiere AI)</strong>
                <span id="tlStats" class="badge"></span>
              </div>
              <div style="display:flex;align-items:center;gap:8px;">
                <button class="btn-sm" onclick="addManualCutAtPlayhead()" data-i18n="add_cut">✂️ הוסף חיתוך כאן (3s)</button>
                <label style="font-size:11.5px;color:var(--muted);">Zoom</label>
                <input id="tlZoom" type="range" min="1" max="8" step="0.5" value="1" oninput="renderTimeline()" style="width:90px;" />
              </div>
            </div>
            <div class="tl-scroll" id="tlScroll">
              <div class="tl-canvas-inner" id="tlInner">
                <div class="tl-ruler" id="tlRuler" onclick="handleTimelineSeek(event)"></div>
                <div class="tl-row">
                  <div class="tl-label" data-i18n="trk_video">וידאו / מסך</div>
                  <div class="tl-lane" id="laneVideo" onclick="handleTimelineSeek(event)"></div>
                </div>
                <div class="tl-row">
                  <div class="tl-label" data-i18n="trk_audio">סאונד אולפן</div>
                  <div class="tl-lane" id="laneAudio" onclick="handleTimelineSeek(event)"></div>
                </div>
                <div class="tl-row">
                  <div class="tl-label" data-i18n="trk_cuts">חיתוכי AI</div>
                  <div class="tl-lane" id="laneCuts" onclick="handleTimelineSeek(event)"></div>
                </div>
                <div class="tl-row">
                  <div class="tl-label" data-i18n="trk_anim">זום ואנימציות</div>
                  <div class="tl-lane" id="laneAnim" onclick="handleTimelineSeek(event)"></div>
                </div>
                <div class="tl-row">
                  <div class="tl-label" data-i18n="trk_clips">פרקים ו-3+3</div>
                  <div class="tl-lane" id="laneClips" onclick="handleTimelineSeek(event)"></div>
                </div>
                <div class="tl-playhead" id="tlPlayhead" style="inset-inline-start:112px;"></div>
              </div>
            </div>
          </div>

          <!-- Inspector: Cuts / Animations / Chapters / Transcript -->
          <div class="card" style="margin-top:12px;">
            <div class="subtabs">
              <button class="subtab active" data-sub="cuts" onclick="switchSubTab('cuts')" data-i18n="sub_cuts">✂️ חיתוכי AI</button>
              <button class="subtab" data-sub="anims" onclick="switchSubTab('anims')" data-i18n="sub_anims">🔍 זום, אנימציות ופרקים</button>
              <button class="subtab" data-sub="transcript" onclick="switchSubTab('transcript')" data-i18n="sub_transcript">📝 תמלול</button>
            </div>
            <div id="sub-cuts" class="item-list"></div>
            <div id="sub-anims" class="item-list" style="display:none;"></div>
            <div id="sub-transcript" class="item-list" style="display:none;"></div>
          </div>

          <!-- Live Job Log -->
          <div class="card" style="margin-top:12px;">
            <div class="card-title">
              <span data-i18n="job_log_title">יומן עיבוד חי</span>
              <span id="jobElapsed" style="font-family:var(--mono);font-size:11.5px;color:var(--muted);"></span>
            </div>
            <div id="jobLogBox" class="log-box">—</div>
          </div>
        </div>

        <!-- Right Studio Controls Sidebar -->
        <aside class="card">
          <div class="card-title" data-i18n="ctrl_templates">7 תבניות אולפן</div>
          <div id="presetGrid" class="preset-grid"></div>

          <div class="card-title" data-i18n="ctrl_stage">רקע במה</div>
          <div id="themeSwatches" class="theme-swatches"></div>

          <div class="field">
            <label data-i18n="ctrl_captions_style">סגנון כתוביות צרובות</label>
            <select id="edCaptionStyle" onchange="saveEditPatch({caption_style:this.value})">
              <option value="graffiti">Graffiti (צהוב בולט)</option>
              <option value="box">Box (קופסה כהה)</option>
              <option value="clean">Clean (נקי)</option>
            </select>
          </div>

          <div class="field">
            <label data-i18n="ctrl_lang">שפת תמלול וכתוביות</label>
            <select id="edLang" onchange="saveEditPatch({lang:this.value})">
              <option value="he">עברית (ivrit.ai Hebrew Turbo)</option>
              <option value="en">English (Whisper Large-v3-Turbo)</option>
            </select>
          </div>

          <div class="field">
            <label data-i18n="ctrl_ai">כלי AI לבמאי והעריכה</label>
            <select id="edAiProvider" onchange="saveEditPatch({ai_provider:this.value})">
              <option value="claude">Claude Code (claude)</option>
              <option value="codex">Codex (codex)</option>
              <option value="antigravity">Antigravity (agy)</option>
              <option value="gemini">Gemini CLI (gemini)</option>
            </select>
          </div>

          <div class="field">
            <label data-i18n="ctrl_cam_shape">צורת מצלמה וקצב פריימים</label>
            <div style="display:grid;grid-template-columns:1fr 1fr;gap:8px;">
              <select id="edCamShape" onchange="saveEditPatch({cam_shape:this.value})">
                <option value="circle">Circle (עיגול)</option>
                <option value="rounded">Rounded (מלבן)</option>
              </select>
              <select id="edFps" onchange="saveEditPatch({fps:Number(this.value)})">
                <option value="30">30 FPS</option>
                <option value="60">60 FPS</option>
              </select>
            </div>
          </div>

          <div class="field">
            <label><span data-i18n="ctrl_cam_size">גודל מצלמה</span>: <span id="lblCamSize">25%</span></label>
            <input id="edCamSize" type="range" min="0.12" max="0.45" step="0.01" oninput="lblCamSize.textContent=Math.round(this.value*100)+'%'" onchange="saveEditPatch({cam_size:Number(this.value)})" />
          </div>

          <div class="field">
            <label><span data-i18n="ctrl_pad">שוליים למסגרת אולפן</span>: <span id="lblPad">0%</span></label>
            <input id="edPad" type="range" min="0" max="0.14" step="0.005" oninput="lblPad.textContent=Math.round(this.value*100)+'%'" onchange="saveEditPatch({screen_padding:Number(this.value)})" />
          </div>

          <div style="margin-top:8px;">
            <div class="toggle-row">
              <span data-i18n="tog_captions">כתוביות צרובות</span>
              <input id="edCaptions" type="checkbox" onchange="saveEditPatch({captions:this.checked})" />
            </div>
            <div class="toggle-row">
              <span data-i18n="tog_enhance">ניקוי סאונד (Pedalboard + R128)</span>
              <input id="edEnhance" type="checkbox" onchange="saveEditPatch({enhance:this.checked})" />
            </div>
            <div class="toggle-row">
              <span data-i18n="tog_sfx">אפקטי סאונד (Whoosh / Chime / Pop)</span>
              <input id="edSfx" type="checkbox" onchange="saveEditPatch({sfx_enabled:this.checked})" />
            </div>
            <div class="toggle-row">
              <span data-i18n="tog_silence">חיתוך שתיקות ארוכות</span>
              <input id="edSilence" type="checkbox" onchange="saveEditPatch({remove_silence:this.checked})" />
            </div>
            <div class="toggle-row">
              <span data-i18n="tog_sysaudio">כלול סאונד מערכת</span>
              <input id="edSysAudio" type="checkbox" onchange="saveEditPatch({include_system_audio:this.checked})" />
            </div>
          </div>
        </aside>
      </div>
    </section>

    <!-- TAB 3: 3+3 SOCIAL & STORY CLIPS -->
    <section id="tab-clips" class="tab-pane">
      <div class="magic-bar">
        <button class="btn-magic" onclick="runEngine('ai_clips')" data-i18n="clips_find">✨ בחר 3 קליפים לרשתות + 3 לסטורי (AI)</button>
        <button class="btn-primary" onclick="runEngine('render_clips')" data-i18n="clips_render_all">🎬 ייצא את כל 6 הקליפים (9:16)</button>
        <span style="flex:1"></span>
        <span id="clipsStatusBadge" class="badge"></span>
      </div>

      <div id="clipsEmpty" class="card" style="display:none;text-align:center;padding:34px;">
        <h3 style="margin:0 0 8px;" data-i18n="clips_empty_title">אין עדיין קליפים לסשן הזה</h3>
        <p style="color:var(--muted);margin:0 0 14px;" data-i18n="clips_empty_desc">הפעל "במאי AI מלא" או לחץ על "בחר 3+3 קליפים" לאחר התמלול.</p>
      </div>

      <div id="clipsContainer">
        <div class="clips-section-title">🔥 <span data-i18n="clips_social_h">3 קליפים לרשתות — Reels / TikTok / Shorts (9:16)</span></div>
        <div id="socialClipsGrid" class="clips-grid"></div>

        <div class="clips-section-title">⚡ <span data-i18n="clips_story_h">3 קליפים לסטורי — Stories (9:16)</span></div>
        <div id="storyClipsGrid" class="clips-grid"></div>
      </div>
    </section>

    <!-- TAB 4: SETTINGS & 4 AI ACCOUNTS (T3 CODE STYLE) -->
    <section id="tab-settings" class="tab-pane">
      <div style="display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:10px;margin-bottom:14px;">
        <div>
          <h2 style="margin:0;font-size:18px;" data-i18n="ai_hub_title">4 חשבונות AI מקומיים (בלי מפתחות API)</h2>
          <p style="margin:4px 0 0;color:var(--muted);" data-i18n="ai_hub_sub">StudioRec משתמש בחשבונות ה-CLI שכבר מחוברים אצלך במחשב — Claude Code, Codex, Antigravity, Gemini CLI.</p>
        </div>
        <button onclick="loadAiStatus(true)" data-i18n="refresh_status">↻ רענן סטטוס</button>
      </div>

      <div id="aiCardsGrid" class="ai-cards"></div>

      <div class="sys-grid">
        <div class="card">
          <div class="card-title" data-i18n="sys_audio_title">🎙️ מנוע סאונד אולפני ואפקטים</div>
          <div id="sysAudioRows"></div>
        </div>
        <div class="card">
          <div class="card-title" data-i18n="sys_whisper_title">🧠 מודלי תמלול מקומיים (ivrit.ai & Whisper)</div>
          <div id="sysWhisperRows"></div>
        </div>
      </div>
    </section>
  </main>
</div>

<div id="toast" class="toast"></div>

<script>
const I18N = {
  he: {
    tab_record: "🎙️ הקלטה",
    tab_studio: "✨ במאי AI ואולפן",
    tab_clips: "📱 3+3 קליפים",
    tab_settings: "⚙️ הגדרות וחשבונות AI",
    rec_start: "● התחל הקלטה",
    rec_pause: "⏸ השהה",
    rec_resume: "▶ המשך",
    rec_cut_prev: "מחק משפט",
    rec_stop: "⏹ סיים ושמור",
    rec_setup: "הגדרות הקלטה וייבוא",
    rec_preview: "👁️ תצוגה מקדימה",
    rec_mode: "מקורות הקלטה",
    mode_sc: "מסך + מצלמה + מיקרופון",
    mode_s: "מסך + מיקרופון",
    mode_c: "מצלמה + מיקרופון",
    rec_cam: "מצלמה",
    rec_mic: "מיקרופון",
    rec_layout: "פריסת מצלמה בתצוגה",
    rec_bubble_pos: "מיקום בועת מצלמה",
    import_title: "ייבוא סרטון קיים לעריכה עם AI",
    import_btn: "📥 ייבא וידאו (MP4 / MOV / WebM)",
    act_director_all: "✨ הפעל במאי AI מלא (כל אורך סרטון)",
    act_enhance: "🎙️ נקה סאונד אולפן",
    act_transcribe: "📝 תמלל (ivrit.ai / Whisper)",
    act_animate: "🔍 הצע זום ואנימציות",
    act_render: "🎬 ייצא מאסטר",
    no_session_title: "אין עדיין הקלטה נבחרת",
    no_session_desc: "הקלט מסך ומצלמה או ייבא סרטון קיים בלשונית ההקלטה.",
    go_record: "עבור להקלטה וייבוא",
    audio_ab: "🎧 האזן לסאונד אולפן",
    build_preview: "🔄 בנה תצוגה מהירה",
    dl_master: "⬇️ הורד מאסטר MP4",
    run_instruction: "הפעל AI",
    run_autoclean: "נקה גמגומים",
    tl_title: "ציר זמן רב-ערוצי (Premiere AI)",
    add_cut: "✂️ הוסף חיתוך כאן (3s)",
    trk_video: "וידאו / מסך",
    trk_audio: "סאונד אולפן",
    trk_cuts: "חיתוכי AI",
    trk_anim: "זום ואנימציות",
    trk_clips: "פרקים ו-3+3",
    sub_cuts: "✂️ חיתוכי AI",
    sub_anims: "🔍 זום, אנימציות ופרקים",
    sub_transcript: "📝 תמלול",
    job_log_title: "יומן עיבוד חי",
    ctrl_templates: "7 תבניות אולפן",
    ctrl_stage: "רקע במה",
    ctrl_captions_style: "סגנון כתוביות צרובות",
    ctrl_lang: "שפת תמלול וכתוביות",
    ctrl_ai: "כלי AI לבמאי והעריכה",
    ctrl_cam_shape: "צורת מצלמה וקצב פריימים",
    ctrl_cam_size: "גודל מצלמה",
    ctrl_pad: "שוליים למסגרת אולפן",
    tog_captions: "כתוביות צרובות",
    tog_enhance: "ניקוי סאונד (Pedalboard + R128)",
    tog_sfx: "אפקטי סאונד (Whoosh / Chime / Pop)",
    tog_silence: "חיתוך שתיקות ארוכות",
    tog_sysaudio: "כלול סאונד מערכת",
    clips_find: "✨ בחר 3 קליפים לרשתות + 3 לסטורי (AI)",
    clips_render_all: "🎬 ייצא את כל 6 הקליפים (9:16)",
    clips_empty_title: "אין עדיין קליפים לסשן הזה",
    clips_empty_desc: 'הפעל "במאי AI מלא" או לחץ על "בחר 3+3 קליפים" לאחר התמלול.',
    clips_social_h: "3 קליפים לרשתות — Reels / TikTok / Shorts (9:16)",
    clips_story_h: "3 קליפים לסטורי — Stories (9:16)",
    ai_hub_title: "4 חשבונות AI מקומיים (בלי מפתחות API)",
    ai_hub_sub: "StudioRec משתמש בחשבונות ה-CLI שכבר מחוברים אצלך במחשב — Claude Code, Codex, Antigravity, Gemini CLI.",
    refresh_status: "↻ רענן סטטוס",
    sys_audio_title: "🎙️ מנוע סאונד אולפני ואפקטים",
    sys_whisper_title: "🧠 מודלי תמלול מקומיים (ivrit.ai & Whisper)",
    ready: "מוכן",
    missing: "חסר",
    connected: "מחובר",
    signin_req: "נדרשת התחברות",
    not_installed: "לא מותקן",
    use_provider: "בחר ככלי ראשי",
    active_provider: "כלי פעיל",
    copy_cmd: "העתק פקודה",
    copied: "הועתק ללוח!",
    render_clip: "🎬 ייצא קליפ",
    dl_clip: "⬇️ הורד MP4",
    jump_master: "⏩ קפוץ למקור",
    accept: "כלול חיתוך",
    rejected: "מבוטל",
  },
  en: {
    tab_record: "🎙️ Record",
    tab_studio: "✨ AI Magic Studio",
    tab_clips: "📱 3+3 Clips",
    tab_settings: "⚙️ Settings & 4 AI Accounts",
    rec_start: "● Start Recording",
    rec_pause: "⏸ Pause",
    rec_resume: "▶ Resume",
    rec_cut_prev: "Cut Last",
    rec_stop: "⏹ Stop & Save",
    rec_setup: "Recording & Import",
    rec_preview: "👁️ Arm Preview",
    rec_mode: "Capture Sources",
    mode_sc: "Screen + Camera + Mic",
    mode_s: "Screen + Mic",
    mode_c: "Camera + Mic",
    rec_cam: "Camera",
    rec_mic: "Microphone",
    rec_layout: "Preview Composition",
    rec_bubble_pos: "Camera Bubble Corner",
    import_title: "Import Existing Video for AI Studio",
    import_btn: "📥 Import Video (MP4 / MOV / WebM)",
    act_director_all: "✨ Run Full AI Director (Any Length)",
    act_enhance: "🎙️ Master Studio Audio",
    act_transcribe: "📝 Transcribe (ivrit.ai / Whisper)",
    act_animate: "🔍 Suggest Zoom & Animations",
    act_render: "🎬 Export Master",
    no_session_title: "No Recording Selected Yet",
    no_session_desc: "Record your screen & camera or import a video in the Record tab.",
    go_record: "Go to Record & Import",
    audio_ab: "🎧 Play Studio Audio",
    build_preview: "🔄 Build Web Preview",
    dl_master: "⬇️ Download Master MP4",
    run_instruction: "Run AI",
    run_autoclean: "Auto-Clean Stumbles",
    tl_title: "Multi-Track Timeline (Premiere AI)",
    add_cut: "✂️ Add Cut Here (3s)",
    trk_video: "Video / Screen",
    trk_audio: "Studio Audio",
    trk_cuts: "AI Cuts",
    trk_anim: "Zoom & Anim",
    trk_clips: "Chapters & 3+3",
    sub_cuts: "✂️ AI Cuts",
    sub_anims: "🔍 Zoom, Animations & Chapters",
    sub_transcript: "📝 Transcript",
    job_log_title: "Live Engine Log",
    ctrl_templates: "7 Studio Templates",
    ctrl_stage: "Stage Theme",
    ctrl_captions_style: "Burned Caption Style",
    ctrl_lang: "Transcription & Caption Language",
    ctrl_ai: "AI Director & Editor Provider",
    ctrl_cam_shape: "Camera Shape & Frame Rate",
    ctrl_cam_size: "Camera Size",
    ctrl_pad: "Studio Frame Padding",
    tog_captions: "Burned Captions",
    tog_enhance: "Studio Mastering (Pedalboard + R128)",
    tog_sfx: "Procedural SFX (Whoosh / Chime / Pop)",
    tog_silence: "Auto-Remove Long Silences",
    tog_sysaudio: "Include System Audio",
    clips_find: "✨ Find 3 Social + 3 Story Clips (AI)",
    clips_render_all: "🎬 Render All 6 Clips (9:16)",
    clips_empty_title: "No Clips Generated Yet",
    clips_empty_desc: 'Run "Full AI Director" or click "Find 3+3 Clips" after transcription.',
    clips_social_h: "3 Social Clips — Reels / TikTok / Shorts (9:16)",
    clips_story_h: "3 Story Clips — Stories (9:16)",
    ai_hub_title: "4 Local AI Accounts (Zero API Keys)",
    ai_hub_sub: "StudioRec uses your own local CLI logins — Claude Code, Codex, Antigravity, Gemini CLI.",
    refresh_status: "↻ Refresh Status",
    sys_audio_title: "🎙️ Studio Audio Engine & SFX",
    sys_whisper_title: "🧠 Local Whisper Models (ivrit.ai & English)",
    ready: "Ready",
    missing: "Missing",
    connected: "Connected",
    signin_req: "Sign in required",
    not_installed: "Not installed",
    use_provider: "Set Active",
    active_provider: "Active",
    copy_cmd: "Copy Command",
    copied: "Copied to clipboard!",
    render_clip: "🎬 Render Clip",
    dl_clip: "⬇️ Download MP4",
    jump_master: "⏩ Jump to Moment",
    accept: "Cut Active",
    rejected: "Rejected",
  }
};

const PRESETS = [
  { id: "loom", he: "מצגת בועה", en: "Loom Bubble", icon: "🟣", patch: { layout: "loom", stage_theme: "midnight", cam_shape: "circle", screen_padding: 0, screen_radius: 0, caption_style: "graffiti" } },
  { id: "studio", he: "מסגרת אולפן", en: "Studio Frame", icon: "🖼️", patch: { layout: "studio", stage_theme: "ocean", cam_shape: "rounded", screen_padding: 0.05, screen_radius: 22, caption_style: "box" } },
  { id: "present", he: "מצגת 70/30", en: "Slides 70/30", icon: "📊", patch: { layout: "present", stage_theme: "midnight", cam_shape: "rounded", screen_padding: 0.04, screen_radius: 18, caption_style: "clean" } },
  { id: "podcast", he: "פודקאסט אולפני", en: "Studio Podcast", icon: "🎙️", patch: { layout: "podcast", stage_theme: "obsidian", cam_shape: "rounded", screen_padding: 0, screen_radius: 0, caption_style: "clean" } },
  { id: "split", he: "רילס 9:16", en: "Reels 9:16", icon: "📱", patch: { layout: "split", stage_theme: "sunset", cam_shape: "rounded", screen_padding: 0, screen_radius: 0, caption_style: "graffiti" } },
  { id: "side", he: "חצי חצי", en: "Half & Half", icon: "🌓", patch: { layout: "side", stage_theme: "emerald", cam_shape: "rounded", screen_padding: 0.03, screen_radius: 16, caption_style: "box" } },
  { id: "screen", he: "רק מסך", en: "Screen Only", icon: "🖥️", patch: { layout: "screen", stage_theme: "obsidian", cam_shape: "circle", screen_padding: 0, screen_radius: 0, caption_style: "clean" } },
];

const THEMES = [
  { id: "midnight", he: "חצות", en: "Midnight", c1: "#101223", c2: "#455083" },
  { id: "obsidian", he: "שחור", en: "Obsidian", c1: "#101114", c2: "#494852" },
  { id: "ocean", he: "אוקיינוס", en: "Ocean", c1: "#082038", c2: "#368c9e" },
  { id: "sunset", he: "שקיעה", en: "Sunset", c1: "#37152b", c2: "#c67752" },
  { id: "emerald", he: "אזמרגד", en: "Emerald", c1: "#092b26", c2: "#43947b" },
  { id: "minimal", he: "בהיר", en: "Minimal", c1: "#c6cfdc", c2: "#fafbff" },
];

let uiLang = localStorage.getItem("studiorec_ui_lang") || "he";
let currentSessionId = localStorage.getItem("studiorec_session") || "";
let currentSession = null;
let sessionsList = [];
let aiStatusCache = null;
let systemStatusCache = null;
let activeJobId = null;
let jobPollTimer = null;
let currentSubTab = "cuts";
let audioCompareMode = false;

// WebRTC Recording state
let screenStream = null;
let camStream = null;
let micStream = null;
let screenVidEl = null;
let camVidEl = null;
let recScreenMR = null;
let recCamMR = null;
let recMicMR = null;
let screenChunks = [];
let camChunks = [];
let micChunks = [];
let recState = "idle"; // idle | recording | paused
let recStartTs = 0;
let recPausedAccum = 0;
let recPauseStarted = 0;
let recTickHandle = null;
let recMarkers = [];
let recSceneChanges = [];
let analyserCtx = null;
let analyserNode = null;
let previewRaf = null;

const t = (key) => (I18N[uiLang] && I18N[uiLang][key]) || I18N.en[key] || key;

function toast(msg) {
  const el = document.getElementById("toast");
  el.textContent = msg;
  el.classList.add("show");
  clearTimeout(el._timer);
  el._timer = setTimeout(() => el.classList.remove("show"), 2600);
}

function fmtTime(sec) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  const m = Math.floor(s / 60);
  const r = s % 60;
  return String(m).padStart(2, "0") + ":" + String(r).padStart(2, "0");
}

function applyI18n() {
  document.documentElement.lang = uiLang;
  document.documentElement.dir = uiLang === "he" ? "rtl" : "ltr";
  localStorage.setItem("studiorec_ui_lang", uiLang);
  document.querySelectorAll("[data-i18n]").forEach((el) => {
    const k = el.getAttribute("data-i18n");
    if (k) el.textContent = t(k);
  });
  document.getElementById("aiInstruction").placeholder = uiLang === "he"
    ? "הוראה חופשית ל-AI (למשל: מחק את החלק על המחיר)"
    : "Custom AI edit instruction (e.g. remove the pricing tangent)";
  renderPresetButtons();
  renderThemeSwatches();
  if (aiStatusCache) renderAiCards();
  if (systemStatusCache) renderSystemCards();
  if (currentSession) renderSessionUI();
}

function toggleLang() {
  uiLang = uiLang === "he" ? "en" : "he";
  applyI18n();
}

function switchTab(tabId) {
  document.querySelectorAll(".nav-tab").forEach((b) => b.classList.toggle("active", b.dataset.tab === tabId));
  document.querySelectorAll(".tab-pane").forEach((p) => p.classList.toggle("active", p.id === "tab-" + tabId));
  if (tabId === "settings") {
    loadAiStatus(false);
    loadSystemStatus();
  }
  if (tabId === "studio" || tabId === "clips") {
    if (currentSession) renderTimeline();
  }
}

function switchSubTab(sub) {
  currentSubTab = sub;
  document.querySelectorAll(".subtab").forEach((b) => b.classList.toggle("active", b.dataset.sub === sub));
  ["cuts", "anims", "transcript"].forEach((k) => {
    document.getElementById("sub-" + k).style.display = k === sub ? "flex" : "none";
  });
}

async function api(url, opts = {}) {
  const res = await fetch(url, opts);
  const data = await res.json().catch(() => ({}));
  if (!res.ok || data.ok === false) {
    throw new Error(data.error || `HTTP ${res.status}`);
  }
  return data;
}

// ---------------- Sessions & Studio ----------------

async function refreshSessions(showToast = false) {
  try {
    const data = await api("/api/sessions");
    sessionsList = data.sessions || [];
    const sel = document.getElementById("sessionSelect");
    sel.innerHTML = "";
    if (!sessionsList.length) {
      const opt = document.createElement("option");
      opt.value = "";
      opt.textContent = uiLang === "he" ? "אין הקלטות עדיין" : "No sessions yet";
      sel.appendChild(opt);
      currentSessionId = "";
      currentSession = null;
      renderSessionUI();
      return;
    }
    for (const s of sessionsList) {
      const opt = document.createElement("option");
      opt.value = s.name;
      const badge = s.has_final ? " ✓" : "";
      opt.textContent = `${s.name}${badge}`;
      sel.appendChild(opt);
    }
    if (!currentSessionId || !sessionsList.some((s) => s.name === currentSessionId)) {
      currentSessionId = sessionsList[0].name;
    }
    sel.value = currentSessionId;
    await loadSession(currentSessionId);
    if (showToast) toast(uiLang === "he" ? "רשימת ההקלטות עודכנה" : "Sessions refreshed");
  } catch (err) {
    toast(err.message);
  }
}

async function selectSession(name) {
  currentSessionId = name;
  localStorage.setItem("studiorec_session", name);
  if (name) await loadSession(name);
}

async function loadSession(name) {
  if (!name) {
    currentSession = null;
    renderSessionUI();
    return;
  }
  try {
    currentSession = await api(`/api/session/${encodeURIComponent(name)}`);
    renderSessionUI();
  } catch (err) {
    toast(err.message);
  }
}

function renderPresetButtons() {
  const grid = document.getElementById("presetGrid");
  const cur = currentSession?.edit?.layout || "loom";
  grid.innerHTML = "";
  for (const p of PRESETS) {
    const b = document.createElement("button");
    b.className = "preset-btn" + (cur === p.id ? " active" : "");
    b.innerHTML = `<span>${p.icon}</span><span>${uiLang === "he" ? p.he : p.en}</span>`;
    b.onclick = () => saveEditPatch(p.patch);
    grid.appendChild(b);
  }
}

function renderThemeSwatches() {
  const box = document.getElementById("themeSwatches");
  const cur = currentSession?.edit?.stage_theme || "midnight";
  box.innerHTML = "";
  for (const th of THEMES) {
    const b = document.createElement("button");
    b.className = "swatch-btn" + (cur === th.id ? " active" : "");
    b.innerHTML = `<span class="swatch-dot" style="background:linear-gradient(135deg,${th.c1},${th.c2})"></span><span>${uiLang === "he" ? th.he : th.en}</span>`;
    b.onclick = () => saveEditPatch({ stage_theme: th.id });
    box.appendChild(b);
  }
}

function renderSessionUI() {
  const has = Boolean(currentSession);
  document.getElementById("noSessionBanner").style.display = has ? "none" : "block";
  document.getElementById("studioWorkspace").style.display = has ? "grid" : "none";
  document.getElementById("clipsContainer").style.display = has && (currentSession.edit?.clips?.length || 0) > 0 ? "block" : "none";
  document.getElementById("clipsEmpty").style.display = !has || (currentSession.edit?.clips?.length || 0) === 0 ? "block" : "none";
  if (!has) return;

  const edit = currentSession.edit || {};
  const files = currentSession.files || {};

  renderPresetButtons();
  renderThemeSwatches();

  document.getElementById("edCaptionStyle").value = edit.caption_style || "graffiti";
  document.getElementById("edLang").value = edit.lang || "he";
  document.getElementById("edAiProvider").value = edit.ai_provider || "claude";
  document.getElementById("edCamShape").value = edit.cam_shape || "circle";
  document.getElementById("edFps").value = String(edit.fps || 30);
  document.getElementById("edCamSize").value = String(edit.cam_size ?? 0.25);
  document.getElementById("lblCamSize").textContent = Math.round((edit.cam_size ?? 0.25) * 100) + "%";
  document.getElementById("edPad").value = String(edit.screen_padding ?? 0);
  document.getElementById("lblPad").textContent = Math.round((edit.screen_padding ?? 0) * 100) + "%";
  document.getElementById("edCaptions").checked = edit.captions !== false;
  document.getElementById("edEnhance").checked = edit.enhance !== false;
  document.getElementById("edSfx").checked = edit.sfx_enabled !== false;
  document.getElementById("edSilence").checked = edit.remove_silence !== false;
  document.getElementById("edSysAudio").checked = edit.include_system_audio !== false;

  // Top AI pill sync
  const prov = edit.ai_provider || "claude";
  updateTopAiBadge(prov);

  // Monitor Video Source
  const baseUrl = `/media/${encodeURIComponent(currentSession.name)}`;
  const videoEl = document.getElementById("studioVideo");
  const wrap = document.getElementById("monitorWrap");
  wrap.classList.toggle("portrait", edit.layout === "split");

  let srcRel = files.final || files.preview || files.screen || files.camera;
  let badgeText = files.final ? "Final Master (final.mp4)" : files.preview ? "Web Preview" : (srcRel || "No Video");
  document.getElementById("monitorTitle").textContent = currentSession.name;
  document.getElementById("monitorSourceBadge").textContent = badgeText;

  if (srcRel) {
    const nextSrc = `${baseUrl}/${srcRel}?v=${Date.now()}`;
    if (!videoEl.dataset.rel || videoEl.dataset.rel !== srcRel || files.final) {
      const prevTime = videoEl.currentTime || 0;
      videoEl.dataset.rel = srcRel;
      videoEl.src = nextSrc;
      videoEl.onloadedmetadata = () => {
        if (prevTime > 0 && prevTime < videoEl.duration) videoEl.currentTime = prevTime;
        renderTimeline();
      };
    }
  } else {
    videoEl.removeAttribute("src");
  }

  const dlMaster = document.getElementById("downloadMasterLink");
  if (files.final) {
    dlMaster.href = `${baseUrl}/final.mp4?download=1`;
    dlMaster.style.display = "inline-flex";
  } else {
    dlMaster.style.display = "none";
  }

  const abBtn = document.getElementById("btnAudioCompare");
  const abPlayer = document.getElementById("audioComparePlayer");
  if (files.mic_clean || files.mic) {
    abBtn.style.display = "inline-flex";
    const audioRel = audioCompareMode && files.mic ? files.mic : (files.mic_clean || files.mic);
    abBtn.textContent = files.mic_clean
      ? (audioCompareMode ? (uiLang === "he" ? "🎧 ערוץ מקורי (Raw)" : "🎧 Raw Mic") : (uiLang === "he" ? "🎧 האזן לסאונד אולפן (Mastered)" : "🎧 Studio Mastered WAV"))
      : (uiLang === "he" ? "🎧 האזן למיקרופון" : "🎧 Mic WAV");
    abPlayer.src = `${baseUrl}/${audioRel}`;
  } else {
    abBtn.style.display = "none";
    abPlayer.style.display = "none";
  }

  const sumBox = document.getElementById("aiSummaryBox");
  if (edit.ai_summary) {
    sumBox.style.display = "block";
    sumBox.innerHTML = `<strong>✨ AI Summary:</strong> ${escapeHtml(edit.ai_summary)}`;
  } else {
    sumBox.style.display = "none";
  }

  renderTimeline();
  renderInspectorLists();
  renderClipsGrid();
}

function toggleAudioCompare() {
  const p = document.getElementById("audioComparePlayer");
  if (p.style.display === "none") {
    p.style.display = "block";
    p.play().catch(() => {});
  } else {
    audioCompareMode = !audioCompareMode;
    renderSessionUI();
    p.style.display = "block";
    p.play().catch(() => {});
  }
}

function escapeHtml(str) {
  return String(str || "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

async function saveEditPatch(patch) {
  if (!currentSession) return;
  try {
    const res = await api(`/api/session/${encodeURIComponent(currentSession.name)}/edit`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(patch),
    });
    currentSession.edit = res.edit;
    renderSessionUI();
  } catch (err) {
    toast(err.message);
  }
}

function getTimelineDuration() {
  const v = document.getElementById("studioVideo");
  const vDur = v && isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
  const sDur = Number(currentSession?.duration) || 0;
  const segEnd = (currentSession?.segments || []).reduce((m, s) => Math.max(m, Number(s.end) || 0), 0);
  return Math.max(vDur, sDur, segEnd, 1);
}

function renderTimeline() {
  if (!currentSession) return;
  const edit = currentSession.edit || {};
  const dur = getTimelineDuration();
  const zoom = Number(document.getElementById("tlZoom").value) || 1;
  const inner = document.getElementById("tlInner");
  inner.style.width = (zoom * 100) + "%";

  const pct = (tSec) => Math.max(0, Math.min(100, (tSec / dur) * 100));
  const spanStyle = (a, b) => {
    const left = pct(a);
    const width = Math.max(0.5, pct(b) - left);
    return `inset-inline-start:${left.toFixed(3)}%;width:${width.toFixed(3)}%;`;
  };

  // Ruler ticks
  const ruler = document.getElementById("tlRuler");
  const steps = Math.max(4, Math.min(24, Math.round(8 * zoom)));
  let rulerHtml = "";
  for (let i = 0; i <= steps; i++) {
    const ts = (dur * i) / steps;
    rulerHtml += `<div class="tl-tick" style="inset-inline-start:${(i / steps) * 100}%">${fmtTime(ts)}</div>`;
  }
  ruler.innerHTML = rulerHtml;

  // Video & Audio tracks
  const files = currentSession.files || {};
  document.getElementById("laneVideo").innerHTML = `<div class="tl-block tl-video" style="inset-inline-start:0;width:100%;">${escapeHtml(files.screen || files.camera || "Video")} (${fmtTime(dur)})</div>`;
  document.getElementById("laneAudio").innerHTML = `<div class="tl-block tl-audio" style="inset-inline-start:0;width:100%;">${files.mic_clean ? "🎙️ mic_clean.wav (Studio Mastered)" : "mic.wav"}</div>`;

  // AI Cuts
  const cuts = edit.cuts || [];
  document.getElementById("laneCuts").innerHTML = cuts.map((c, idx) => {
    const cls = c.accepted === false ? "tl-block tl-cut rejected" : "tl-block tl-cut";
    const label = c.reason || c.source || "Cut";
    return `<div class="${cls}" style="${spanStyle(c.start, c.end)}" title="${escapeHtml(label)}" onclick="event.stopPropagation();seekTo(${Number(c.start)})">${escapeHtml(label)}</div>`;
  }).join("");

  // Animations & Smart Zoom
  const anims = edit.animations || [];
  document.getElementById("laneAnim").innerHTML = anims.map((a) => {
    const cls = a.type === "zoom" ? "tl-block tl-anim zoom" : "tl-block tl-anim";
    const label = a.type === "zoom" ? `🔍 Zoom ${Number(a.zoom_scale || 1.24).toFixed(2)}x` : `${a.type}: ${a.title || ""}`;
    return `<div class="${cls}" style="${spanStyle(a.start, Number(a.start) + Number(a.duration || 2))}" title="${escapeHtml(label)}" onclick="event.stopPropagation();seekTo(${Number(a.start)})">${escapeHtml(label)}</div>`;
  }).join("");

  // Chapters & 3+3 Clips
  const chapters = (edit.chapters || []).map((ch) =>
    `<div class="tl-chapter-pin" style="inset-inline-start:${pct(ch.start).toFixed(3)}%" title="${escapeHtml(ch.title)}"></div>`
  ).join("");
  const clips = (edit.clips || []).map((cl) => {
    const cls = cl.kind === "story" ? "tl-block tl-clip-story" : "tl-block tl-clip-social";
    return `<div class="${cls}" style="${spanStyle(cl.start, cl.end)}" title="${escapeHtml(cl.title)}" onclick="event.stopPropagation();seekTo(${Number(cl.start)})">${escapeHtml(cl.id)}: ${escapeHtml(cl.title)}</div>`;
  }).join("");
  document.getElementById("laneClips").innerHTML = chapters + clips;

  const activeCuts = cuts.filter((c) => c.accepted !== false).length;
  document.getElementById("tlStats").textContent = `${activeCuts} cuts · ${anims.length} anim · ${(edit.clips || []).length} clips`;
  updatePlayhead();
}

function updatePlayhead() {
  const v = document.getElementById("studioVideo");
  const dur = getTimelineDuration();
  const cur = v ? Number(v.currentTime) || 0 : 0;
  document.getElementById("playheadClock").textContent = `${fmtTime(cur)} / ${fmtTime(dur)}`;
  const lane = document.getElementById("laneVideo");
  const head = document.getElementById("tlPlayhead");
  if (lane && head) {
    const w = lane.getBoundingClientRect().width || 1;
    const px = 112 + Math.max(0, Math.min(1, cur / dur)) * w;
    head.style.insetInlineStart = px + "px";
  }
}

document.addEventListener("DOMContentLoaded", () => {
  const v = document.getElementById("studioVideo");
  v.addEventListener("timeupdate", updatePlayhead);
  v.addEventListener("loadedmetadata", updatePlayhead);
});

function handleTimelineSeek(ev) {
  const lane = ev.currentTarget.classList.contains("tl-ruler")
    ? document.getElementById("laneVideo")
    : ev.currentTarget;
  const rect = lane.getBoundingClientRect();
  if (!rect.width) return;
  const isRtl = document.documentElement.dir === "rtl";
  let ratio = isRtl ? (rect.right - ev.clientX) / rect.width : (ev.clientX - rect.left) / rect.width;
  ratio = Math.max(0, Math.min(1, ratio));
  seekTo(ratio * getTimelineDuration());
}

function seekTo(sec) {
  const v = document.getElementById("studioVideo");
  if (!v) return;
  v.currentTime = Math.max(0, sec);
  updatePlayhead();
}

function seekRelative(delta) {
  const v = document.getElementById("studioVideo");
  if (v) seekTo((v.currentTime || 0) + delta);
}

function togglePlay() {
  const v = document.getElementById("studioVideo");
  if (!v) return;
  if (v.paused) v.play().catch(() => {});
  else v.pause();
}

async function addManualCutAtPlayhead() {
  if (!currentSession) return;
  const v = document.getElementById("studioVideo");
  const start = Math.max(0, Number((v?.currentTime || 0).toFixed(2)));
  const end = Math.min(getTimelineDuration(), Number((start + 3.0).toFixed(2)));
  if (end <= start) return;
  const cuts = [...(currentSession.edit.cuts || []), { start, end, source: "manual", reason: uiLang === "he" ? "חיתוך ידני" : "Manual cut", accepted: true }];
  cuts.sort((a, b) => a.start - b.start);
  await saveEditPatch({ cuts });
}

function renderInspectorLists() {
  const edit = currentSession?.edit || {};
  const cuts = edit.cuts || [];
  const cutsEl = document.getElementById("sub-cuts");
  if (!cuts.length) {
    cutsEl.innerHTML = `<div style="color:var(--muted);padding:10px;">${uiLang === "he" ? "אין חיתוכים עדיין. הפעל במאי AI או הוסף חיתוך מציר הזמן." : "No cuts yet. Run AI Director or add a manual cut."}</div>`;
  } else {
    cutsEl.innerHTML = cuts.map((c, idx) => {
      const accepted = c.accepted !== false;
      return `
      <div class="list-row">
        <div style="min-width:0;flex:1;">
          <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
            <a href="#" onclick="seekTo(${Number(c.start)});return false;" style="color:var(--cyan);font-family:var(--mono);font-weight:700;text-decoration:none;">${fmtTime(c.start)} - ${fmtTime(c.end)}</a>
            <span class="badge badge-ai">${escapeHtml(c.source || "manual")}</span>
            <span class="badge ${accepted ? "badge-red" : ""}">${accepted ? t("accept") : t("rejected")}</span>
          </div>
          ${c.reason ? `<div style="color:var(--muted);font-size:12px;margin-top:3px;">${escapeHtml(c.reason)}</div>` : ""}
        </div>
        <div style="display:flex;gap:5px;">
          <button class="btn-sm" onclick="toggleCutAccepted(${idx})">${accepted ? "↩️" : "✂️"}</button>
          <button class="btn-sm btn-danger" onclick="deleteCut(${idx})">✕</button>
        </div>
      </div>`;
    }).join("");
  }

  const anims = edit.animations || [];
  const chapters = edit.chapters || [];
  const animsEl = document.getElementById("sub-anims");
  if (!anims.length && !chapters.length) {
    animsEl.innerHTML = `<div style="color:var(--muted);padding:10px;">${uiLang === "he" ? "אין אנימציות או פרקים עדיין." : "No animations or chapters yet."}</div>`;
  } else {
    const chHtml = chapters.map((ch) => `
      <div class="list-row">
        <div><span class="badge badge-amber">Chapter</span> <a href="#" onclick="seekTo(${Number(ch.start)});return false;" style="color:var(--cyan);font-family:var(--mono);text-decoration:none;margin:0 6px;">${fmtTime(ch.start)}</a> <strong>${escapeHtml(ch.title)}</strong></div>
      </div>`).join("");
    const anHtml = anims.map((a, idx) => `
      <div class="list-row">
        <div>
          <span class="badge ${a.type === "zoom" ? "badge-cyan" : "badge-ai"}">${escapeHtml(a.type)}</span>
          <a href="#" onclick="seekTo(${Number(a.start)});return false;" style="color:var(--cyan);font-family:var(--mono);text-decoration:none;margin:0 6px;">${fmtTime(a.start)} (${Number(a.duration || 0).toFixed(1)}s)</a>
          <strong>${escapeHtml(a.title || (a.type === "zoom" ? `Zoom ${Number(a.zoom_scale || 1.25).toFixed(2)}x @ (${Number(a.zoom_x || 0.5).toFixed(2)}, ${Number(a.zoom_y || 0.5).toFixed(2)})` : ""))}</strong>
        </div>
        <button class="btn-sm btn-danger" onclick="deleteAnim(${idx})">✕</button>
      </div>`).join("");
    animsEl.innerHTML = chHtml + anHtml;
  }

  const segs = currentSession?.segments || [];
  const trEl = document.getElementById("sub-transcript");
  if (!segs.length) {
    trEl.innerHTML = `<div style="color:var(--muted);padding:10px;">${uiLang === "he" ? "לחץ על 'תמלל (ivrit.ai / Whisper)' לקבלת כתוביות ותמלול." : "Click 'Transcribe' to generate Hebrew/English transcript segments."}</div>`;
  } else {
    trEl.innerHTML = segs.map((sg) => `
      <div class="list-row">
        <div style="flex:1;">
          <a href="#" onclick="seekTo(${Number(sg.start)});return false;" style="color:var(--cyan);font-family:var(--mono);font-size:11px;text-decoration:none;">${fmtTime(sg.start)}</a>
          <span style="margin-inline-start:8px;">${escapeHtml(sg.text)}</span>
        </div>
        <button class="btn-sm" onclick="cutSegment(${Number(sg.start)},${Number(sg.end)})">✂️</button>
      </div>`).join("");
  }
}

async function toggleCutAccepted(idx) {
  await saveEditPatch({ cut_toggle: { index: idx, accepted: !(currentSession.edit.cuts[idx].accepted !== false) } });
}

async function deleteCut(idx) {
  const cuts = (currentSession.edit.cuts || []).filter((_, i) => i !== idx);
  await saveEditPatch({ cuts });
}

async function deleteAnim(idx) {
  const animations = (currentSession.edit.animations || []).filter((_, i) => i !== idx);
  await saveEditPatch({ animations });
}

async function cutSegment(start, end) {
  const cuts = [...(currentSession.edit.cuts || []), { start, end, source: "manual", reason: "Transcript cut", accepted: true }];
  cuts.sort((a, b) => a.start - b.start);
  await saveEditPatch({ cuts });
}

// ---------------- 3+3 Clips Tab ----------------

function renderClipsGrid() {
  const clips = currentSession?.edit?.clips || [];
  const social = clips.filter((c) => c.kind !== "story");
  const story = clips.filter((c) => c.kind === "story");
  document.getElementById("clipsStatusBadge").textContent = clips.length
    ? `${clips.filter((c) => c.output_file).length}/${clips.length} rendered`
    : "0 clips";

  const renderCard = (clip, idx) => {
    const isStory = clip.kind === "story";
    const baseUrl = `/media/${encodeURIComponent(currentSession.name)}`;
    const mediaHtml = clip.output_file
      ? `<video controls playsinline preload="metadata" src="${baseUrl}/${clip.output_file.split("/").map(encodeURIComponent).join("/")}?v=${Date.now()}"></video>`
      : `<div style="padding:20px;text-align:center;color:var(--muted);">
           <div style="font-size:28px;margin-bottom:8px;">📱</div>
           <div>9:16 ${isStory ? "Story" : "Social"}</div>
           <div style="font-family:var(--mono);font-size:11.5px;margin-top:4px;">${fmtTime(clip.start)} - ${fmtTime(clip.end)} (${Math.round(clip.end - clip.start)}s)</div>
         </div>`;
    return `
      <div class="card clip-card">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:6px;">
          <span class="badge ${isStory ? "badge-pink" : "badge-amber"}">${escapeHtml(clip.id)} · ${Math.round(clip.end - clip.start)}s</span>
          <span class="badge badge-green">⭐ ${Math.round(Number(clip.score)) || 85}/100</span>
        </div>
        <div class="clip-hook ${isStory ? "story" : ""}">${escapeHtml(clip.hook || clip.title)}</div>
        <div>
          <div style="font-weight:700;font-size:13.5px;">${escapeHtml(clip.title)}</div>
          <div style="color:var(--muted);font-size:12px;margin-top:3px;">${escapeHtml(clip.reason)}</div>
        </div>
        <div class="clip-video-box">${mediaHtml}</div>
        <div style="display:flex;gap:6px;flex-wrap:wrap;">
          <button class="btn-primary btn-sm" style="flex:1;" data-clip="${escapeHtml(clip.id)}" onclick="runEngine('render_clips', {clip_id:this.dataset.clip})">${t("render_clip")}</button>
          ${clip.output_file ? `<a href="${baseUrl}/${clip.output_file.split("/").map(encodeURIComponent).join("/")}?download=1" style="text-decoration:none;"><button class="btn-success btn-sm" type="button">${t("dl_clip")}</button></a>` : ""}
          <button class="btn-sm" onclick="switchTab('studio');seekTo(${Number(clip.start)})">${t("jump_master")}</button>
        </div>
      </div>`;
  };

  document.getElementById("socialClipsGrid").innerHTML = social.map(renderCard).join("");
  document.getElementById("storyClipsGrid").innerHTML = story.map(renderCard).join("");
}

// ---------------- Running Engine Jobs ----------------

async function runEngine(cmd, extra = {}) {
  if (!currentSession) {
    toast(uiLang === "he" ? "בחר קודם הקלטה" : "Select a session first");
    return;
  }
  const edit = currentSession.edit || {};
  try {
    const body = {
      cmd,
      session: currentSession.name,
      provider: edit.ai_provider || "claude",
      lang: edit.lang || "he",
      layout: edit.layout || "loom",
      ...extra,
    };
    const res = await api("/api/run", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    startJobPolling(res.id, cmd);
  } catch (err) {
    toast(err.message);
  }
}

function runAiInstruction() {
  const instr = document.getElementById("aiInstruction").value.trim();
  if (!instr) return toast(uiLang === "he" ? "כתוב הוראה קצרה" : "Enter an AI instruction");
  runEngine("ai_edit", { instruction: instr });
}

function runAiAutoClean() {
  runEngine("ai_edit", { auto: true });
}

function startJobPolling(jobId, cmd) {
  activeJobId = jobId;
  clearInterval(jobPollTimer);
  const badge = document.getElementById("jobBadge");
  badge.style.display = "inline-flex";
  badge.className = "badge badge-amber";
  badge.textContent = `⏳ ${cmd}...`;
  document.getElementById("jobLogBox").textContent = `Starting ${cmd}...\n`;

  const poll = async () => {
    try {
      const st = await api(`/api/job/${encodeURIComponent(jobId)}`);
      const box = document.getElementById("jobLogBox");
      box.textContent = (st.log || []).join("\n") || `Running ${cmd}...`;
      box.scrollTop = box.scrollHeight;
      document.getElementById("jobElapsed").textContent = `${st.elapsed_s}s`;
      if (!st.running) {
        clearInterval(jobPollTimer);
        jobPollTimer = null;
        if (st.ok) {
          badge.className = "badge badge-green";
          badge.textContent = `✓ ${cmd} done`;
          toast(`✓ ${cmd}`);
          await loadSession(currentSessionId);
          await refreshSessions(false);
        } else {
          badge.className = "badge badge-red";
          badge.textContent = `✕ ${cmd} failed`;
          toast(st.error || "Engine failed");
        }
      }
    } catch (err) {
      clearInterval(jobPollTimer);
    }
  };
  poll();
  jobPollTimer = setInterval(poll, 700);
}

// ---------------- Tab 4: Settings & 4 AI Accounts ----------------

async function loadAiStatus(showToast = false) {
  try {
    aiStatusCache = await api("/api/ai-status");
    renderAiCards();
    updateTopAiBadge(currentSession?.edit?.ai_provider || "claude");
    if (showToast) toast(uiLang === "he" ? "סטטוס 4 כלי AI רוענן" : "AI status refreshed");
  } catch (err) {
    toast(err.message);
  }
}

function updateTopAiBadge(providerId) {
  const row = aiStatusCache?.providers?.find((p) => p.id === providerId);
  const dot = document.getElementById("topAiDot");
  const lbl = document.getElementById("topAiLabel");
  lbl.textContent = row ? row.name : providerId;
  dot.className = "dot " + (row ? (row.authenticated ? "ok" : row.installed ? "warn" : "err") : "");
}

function renderAiCards() {
  const grid = document.getElementById("aiCardsGrid");
  const providers = aiStatusCache?.providers || [];
  const activeProv = currentSession?.edit?.ai_provider || "claude";
  grid.innerHTML = providers.map((p) => {
    const dotCls = p.authenticated ? "ok" : p.installed ? "warn" : "err";
    const statusLabel = p.authenticated ? t("connected") : p.installed ? t("signin_req") : t("not_installed");
    const isSelected = activeProv === p.id;
    return `
      <div class="ai-card ${isSelected ? "active-provider" : ""}">
        <div style="display:flex;align-items:center;justify-content:space-between;gap:8px;">
          <div style="display:flex;align-items:center;gap:8px;">
            <span class="dot ${dotCls}"></span>
            <strong style="font-size:15px;">${escapeHtml(p.name)}</strong>
            <span class="badge">${escapeHtml(p.cli)}</span>
          </div>
          <span class="badge ${p.authenticated ? "badge-green" : p.installed ? "badge-amber" : "badge-red"}">${statusLabel}</span>
        </div>
        <div style="color:var(--muted);font-size:12px;min-height:18px;">${escapeHtml(p.detail)}</div>
        <div class="cmd-box">
          <span>$ ${escapeHtml(p.login_command)}</span>
          <button class="btn-sm" data-copy="${escapeHtml(p.login_command)}" onclick="copyText(this.dataset.copy)">${t("copy_cmd")}</button>
        </div>
        <div style="font-size:11px;color:var(--dim);font-family:var(--mono);word-break:break-all;">
          Install: ${escapeHtml(p.install_hint)}
        </div>
        <div style="display:flex;gap:8px;margin-top:auto;">
          <button class="${isSelected ? "btn-primary" : ""} btn-sm" style="flex:1;" onclick="selectAiProvider('${p.id}')">
            ${isSelected ? "✓ " + t("active_provider") : t("use_provider")}
          </button>
          <button class="btn-sm" data-copy="${escapeHtml(p.install_hint)}" onclick="copyText(this.dataset.copy)">📋 Install</button>
        </div>
      </div>`;
  }).join("");
}

async function selectAiProvider(providerId) {
  if (currentSession) {
    await saveEditPatch({ ai_provider: providerId });
  }
  updateTopAiBadge(providerId);
  renderAiCards();
  toast(`${providerId} active`);
}

function copyText(txt) {
  navigator.clipboard?.writeText(txt).then(() => toast(t("copied"))).catch(() => toast(txt));
}

async function loadSystemStatus() {
  try {
    systemStatusCache = await api("/api/system-status");
    renderSystemCards();
  } catch (err) {
    toast(err.message);
  }
}

function kvRow(name, ok, detail = "") {
  return `
    <div class="kv-row">
      <div>
        <strong>${escapeHtml(name)}</strong>
        ${detail ? `<div style="font-size:11px;color:var(--muted);font-family:var(--mono);">${escapeHtml(detail)}</div>` : ""}
      </div>
      <span class="badge ${ok ? "badge-green" : "badge-amber"}">${ok ? "✓ " + t("ready") : t("missing")}</span>
    </div>`;
}

function renderSystemCards() {
  if (!systemStatusCache) return;
  const s = systemStatusCache;
  document.getElementById("sysAudioRows").innerHTML = [
    kvRow("Spotify Pedalboard (C++ Vocal Chain)", s.audio?.pedalboard, "HPF, Gate, EQ, Dual Comp, Limiter"),
    kvRow("NoiseReduce (Adaptive Studio Spectral)", s.audio?.noisereduce, "Non-stationary noise reduction"),
    kvRow("Procedural Studio SFX Pack (SciPy/SF)", s.audio?.sfx_ready, "whoosh_in/out, pop_callout, chapter_chime, hook_riser"),
    kvRow("DeepFilterNet (Optional Neural Denoise)", s.audio?.deepfilter),
    kvRow("FFmpeg + libass + loudnorm (-16 LUFS)", s.ffmpeg?.installed && s.ffmpeg?.libass, s.ffmpeg?.version || ""),
  ].join("");

  const hm = s.whisper?.models?.he || {};
  const em = s.whisper?.models?.en || {};
  document.getElementById("sysWhisperRows").innerHTML = [
    kvRow("whisper-cli (whisper.cpp)", s.whisper?.cli_installed, s.whisper?.cli_path || ""),
    kvRow("ivrit.ai Hebrew Turbo", hm.installed, hm.installed ? `${hm.name} (${hm.size_mb} MB)` : hm.name),
    kvRow("Whisper Large-v3-Turbo (English)", em.installed, em.installed ? `${em.name} (${em.size_mb} MB)` : em.name),
    kvRow("Sessions Folder", true, s.sessions_root),
  ].join("");
}

// ---------------- Tab 1: Live WebRTC Recorder & Upload ----------------

async function loadDevices() {
  if (!navigator.mediaDevices?.enumerateDevices) return;
  try {
    const devs = await navigator.mediaDevices.enumerateDevices();
    const cams = devs.filter((d) => d.kind === "videoinput");
    const mics = devs.filter((d) => d.kind === "audioinput");
    const camSel = document.getElementById("camDevice");
    const micSel = document.getElementById("micDevice");
    camSel.innerHTML = cams.map((c, i) => `<option value="${escapeHtml(c.deviceId)}">${escapeHtml(c.label || `Camera ${i + 1}`)}</option>`).join("") || `<option value="">Default Camera</option>`;
    micSel.innerHTML = mics.map((m, i) => `<option value="${escapeHtml(m.deviceId)}">${escapeHtml(m.label || `Microphone ${i + 1}`)}</option>`).join("") || `<option value="">Default Mic</option>`;
  } catch {}
}

function stopCaptureStreams() {
  [screenStream, camStream, micStream].forEach((st) => {
    if (st) st.getTracks().forEach((tr) => tr.stop());
  });
  screenStream = camStream = micStream = null;
  if (analyserCtx) { try { analyserCtx.close(); } catch {} analyserCtx = null; }
  if (previewRaf) { cancelAnimationFrame(previewRaf); previewRaf = null; }
}

async function armDevices() {
  stopCaptureStreams();
  const mode = document.getElementById("recMode").value;
  const camId = document.getElementById("camDevice").value;
  const micId = document.getElementById("micDevice").value;

  try {
    if (mode === "screen+cam" || mode === "screen") {
      screenStream = await navigator.mediaDevices.getDisplayMedia({
        video: { frameRate: { ideal: 30 } },
        audio: true,
      });
      screenVidEl = document.createElement("video");
      screenVidEl.muted = true;
      screenVidEl.playsInline = true;
      screenVidEl.srcObject = screenStream;
      await screenVidEl.play().catch(() => {});
    }
    if (mode === "screen+cam" || mode === "cam") {
      camStream = await navigator.mediaDevices.getUserMedia({
        video: camId ? { deviceId: { exact: camId }, width: { ideal: 1280 }, height: { ideal: 720 } } : { width: { ideal: 1280 }, height: { ideal: 720 } },
        audio: false,
      });
      camVidEl = document.createElement("video");
      camVidEl.muted = true;
      camVidEl.playsInline = true;
      camVidEl.srcObject = camStream;
      await camVidEl.play().catch(() => {});
    }
    micStream = await navigator.mediaDevices.getUserMedia({
      audio: micId ? { deviceId: { exact: micId }, echoCancellation: true, noiseSuppression: true } : { echoCancellation: true, noiseSuppression: true },
      video: false,
    });
    await loadDevices();
    startVuMeter(micStream);
    startCanvasLoop();
  } catch (err) {
    toast(err.message || "Could not access media devices");
    throw err;
  }
}

function startVuMeter(stream) {
  try {
    const AudioCtx = window.AudioContext || window.webkitAudioContext;
    analyserCtx = new AudioCtx();
    const src = analyserCtx.createMediaStreamSource(stream);
    analyserNode = analyserCtx.createAnalyser();
    analyserNode.fftSize = 256;
    src.connect(analyserNode);
    const buf = new Uint8Array(analyserNode.frequencyBinCount);
    const tick = () => {
      if (!analyserNode) return;
      analyserNode.getByteTimeDomainData(buf);
      let peak = 0;
      for (let i = 0; i < buf.length; i++) {
        const v = Math.abs(buf[i] - 128) / 128;
        if (v > peak) peak = v;
      }
      document.getElementById("vuFill").style.width = Math.min(100, Math.round(peak * 220)) + "%";
      if (analyserCtx) requestAnimationFrame(tick);
    };
    tick();
  } catch {}
}

function drawPreviewFrame() {
  const canvas = document.getElementById("recCanvas");
  const ctx = canvas.getContext("2d");
  const W = canvas.width, H = canvas.height;
  const g = ctx.createLinearGradient(0, 0, W, H);
  g.addColorStop(0, "#0b1020");
  g.addColorStop(1, "#161d34");
  ctx.fillStyle = g;
  ctx.fillRect(0, 0, W, H);

  const layout = document.getElementById("recLayout").value;
  const pos = document.getElementById("recBubblePos").value;
  const hasScreen = screenVidEl && screenVidEl.readyState >= 2;
  const hasCam = camVidEl && camVidEl.readyState >= 2;

  if (!hasScreen && !hasCam) {
    ctx.fillStyle = "#8b95ad";
    ctx.font = "600 22px system-ui, sans-serif";
    ctx.textAlign = "center";
    ctx.fillText(uiLang === "he" ? "לחץ 'תצוגה מקדימה' או 'התחל הקלטה' להפעלת מסך ומצלמה" : "Click 'Arm Preview' or 'Start Recording' to preview live sources", W / 2, H / 2);
    return;
  }

  if (layout === "podcast" && hasCam) {
    ctx.drawImage(camVidEl, 0, 0, W, H);
    return;
  }
  if (layout === "side" && hasScreen && hasCam) {
    ctx.drawImage(screenVidEl, 0, 0, W / 2 - 4, H);
    ctx.drawImage(camVidEl, W / 2 + 4, 0, W / 2 - 4, H);
    return;
  }
  if (hasScreen) {
    const pad = layout === "studio" ? 28 : 0;
    ctx.drawImage(screenVidEl, pad, pad, W - pad * 2, H - pad * 2);
  }
  if (hasCam) {
    const size = hasScreen ? 210 : 420;
    const margin = 28;
    const x = !hasScreen ? (W - size) / 2 : (pos.endsWith("r") ? W - size - margin : margin);
    const y = !hasScreen ? (H - size) / 2 : (pos.startsWith("b") ? H - size - margin : margin);
    ctx.save();
    ctx.beginPath();
    ctx.arc(x + size / 2, y + size / 2, size / 2, 0, Math.PI * 2);
    ctx.clip();
    ctx.drawImage(camVidEl, x, y, size, size);
    ctx.restore();
    ctx.lineWidth = 4;
    ctx.strokeStyle = "rgba(255,255,255,0.9)";
    ctx.beginPath();
    ctx.arc(x + size / 2, y + size / 2, size / 2, 0, Math.PI * 2);
    ctx.stroke();
  }
}

function startCanvasLoop() {
  const loop = () => {
    drawPreviewFrame();
    previewRaf = requestAnimationFrame(loop);
  };
  loop();
}

function pickMime(candidates) {
  return candidates.find((m) => window.MediaRecorder?.isTypeSupported(m)) || "";
}

async function startRecording() {
  if (recState !== "idle") return;
  if (!screenStream && !camStream) {
    await armDevices();
  }
  screenChunks = [];
  camChunks = [];
  micChunks = [];
  recMarkers = [];
  recSceneChanges = [];

  const vMime = pickMime(["video/webm;codecs=vp9,opus", "video/webm;codecs=vp8,opus", "video/webm", "video/mp4"]);
  const aMime = pickMime(["audio/webm;codecs=opus", "audio/webm", "audio/mp4"]);

  if (screenStream) {
    recScreenMR = vMime ? new MediaRecorder(screenStream, { mimeType: vMime }) : new MediaRecorder(screenStream);
    recScreenMR.ondataavailable = (e) => { if (e.data?.size) screenChunks.push(e.data); };
    recScreenMR.start(500);
  }
  if (camStream) {
    recCamMR = vMime ? new MediaRecorder(camStream, { mimeType: vMime }) : new MediaRecorder(camStream);
    recCamMR.ondataavailable = (e) => { if (e.data?.size) camChunks.push(e.data); };
    recCamMR.start(500);
  }
  if (micStream) {
    recMicMR = aMime ? new MediaRecorder(micStream, { mimeType: aMime }) : new MediaRecorder(micStream);
    recMicMR.ondataavailable = (e) => { if (e.data?.size) micChunks.push(e.data); };
    recMicMR.start(500);
  }

  recState = "recording";
  recStartTs = Date.now();
  recPausedAccum = 0;
  document.getElementById("recDot").classList.add("live");
  document.getElementById("btnStartRec").disabled = true;
  document.getElementById("btnPauseRec").disabled = false;
  document.getElementById("btnMarkCut").disabled = false;
  document.getElementById("btnStopRec").disabled = false;

  recTickHandle = setInterval(() => {
    const elapsed = getElapsedRecSeconds();
    document.getElementById("recTimer").textContent = fmtTime(elapsed);
  }, 250);
}

function getElapsedRecSeconds() {
  if (recState === "idle") return 0;
  const end = recState === "paused" ? recPauseStarted : Date.now();
  return Math.max(0, (end - recStartTs - recPausedAccum) / 1000);
}

function togglePauseRecording() {
  const btn = document.getElementById("btnPauseRec");
  const list = [recScreenMR, recCamMR, recMicMR].filter(Boolean);
  if (recState === "recording") {
    list.forEach((m) => { if (m.state === "recording") m.pause(); });
    recState = "paused";
    recPauseStarted = Date.now();
    document.getElementById("recDot").classList.remove("live");
    btn.textContent = t("rec_resume");
  } else if (recState === "paused") {
    recPausedAccum += Date.now() - recPauseStarted;
    list.forEach((m) => { if (m.state === "paused") m.resume(); });
    recState = "recording";
    document.getElementById("recDot").classList.add("live");
    btn.textContent = t("rec_pause");
  }
}

function markCutLastSentence() {
  const ts = Number(getElapsedRecSeconds().toFixed(2));
  recMarkers.push({ type: "cut_prev", time: ts });
  toast(uiLang === "he" ? `✂️ סומן חיתוך ב-${fmtTime(ts)}` : `✂️ Marked cut at ${fmtTime(ts)}`);
}

async function stopAndSaveRecording() {
  if (recState === "idle") return;
  clearInterval(recTickHandle);
  const stopOne = (mr) => new Promise((resolve) => {
    if (!mr || mr.state === "inactive") return resolve();
    mr.onstop = () => resolve();
    mr.stop();
  });
  await Promise.all([stopOne(recScreenMR), stopOne(recCamMR), stopOne(recMicMR)]);
  recState = "idle";
  document.getElementById("recDot").classList.remove("live");
  document.getElementById("btnStartRec").disabled = false;
  document.getElementById("btnPauseRec").disabled = true;
  document.getElementById("btnPauseRec").textContent = t("rec_pause");
  document.getElementById("btnMarkCut").disabled = true;
  document.getElementById("btnStopRec").disabled = true;
  stopCaptureStreams();

  const fd = new FormData();
  fd.append("mode", "record");
  fd.append("layout", document.getElementById("recLayout").value || "loom");
  fd.append("lang", uiLang);
  if (recMarkers.length) fd.append("markers", JSON.stringify(recMarkers));
  if (recSceneChanges.length) fd.append("scene_changes", JSON.stringify(recSceneChanges));
  if (screenChunks.length) fd.append("screen", new Blob(screenChunks, { type: "video/webm" }), "screen.webm");
  if (camChunks.length) fd.append("camera", new Blob(camChunks, { type: "video/webm" }), "camera.webm");
  if (micChunks.length) fd.append("mic", new Blob(micChunks, { type: "audio/webm" }), "mic.webm");

  await uploadFormData(fd);
}

async function handleImportVideo(input) {
  const file = input.files?.[0];
  if (!file) return;
  const fd = new FormData();
  fd.append("mode", "import");
  fd.append("lang", uiLang);
  fd.append("import", file, file.name);
  input.value = "";
  await uploadFormData(fd);
}

function uploadFormData(fd) {
  return new Promise((resolve, reject) => {
    const bar = document.getElementById("uploadBar");
    const fill = document.getElementById("uploadFill");
    const pct = document.getElementById("uploadPct");
    const st = document.getElementById("uploadStatus");
    bar.classList.add("show");
    fill.style.width = "0%";
    pct.textContent = "0%";
    st.textContent = uiLang === "he" ? "מעלה קבצים..." : "Uploading recording...";

    const xhr = new XMLHttpRequest();
    xhr.open("POST", "/api/upload");
    xhr.upload.onprogress = (ev) => {
      if (ev.lengthComputable) {
        const p = Math.round((ev.loaded / ev.total) * 100);
        fill.style.width = p + "%";
        pct.textContent = p + "%";
        if (p >= 100) {
          st.textContent = uiLang === "he" ? "ממיר באמצעות FFmpeg ומכין סשן..." : "Converting via FFmpeg & preparing session...";
        }
      }
    };
    xhr.onload = async () => {
      bar.classList.remove("show");
      try {
        const resp = JSON.parse(xhr.responseText || "{}");
        if (xhr.status >= 400 || !resp.ok) {
          toast(resp.error || `Upload failed (${xhr.status})`);
          return reject(new Error(resp.error || "Upload failed"));
        }
        currentSessionId = resp.session;
        localStorage.setItem("studiorec_session", currentSessionId);
        await refreshSessions(false);
        switchTab("studio");
        toast(uiLang === "he" ? "ההקלטה נשמרה בהצלחה!" : "Session ready!");
        resolve(resp);
      } catch (err) {
        reject(err);
      }
    };
    xhr.onerror = () => {
      bar.classList.remove("show");
      toast("Network error during upload");
      reject(new Error("Network error"));
    };
    xhr.send(fd);
  });
}

// ---------------- Boot ----------------

(async function init() {
  if (window.studiorecDesktop?.isElectron) {
    document.getElementById("envBadge").textContent = "Desktop App";
  }
  applyI18n();
  drawPreviewFrame();
  loadDevices();
  await Promise.all([refreshSessions(false), loadAiStatus(false), loadSystemStatus()]);
})();
</script>
</body>
</html>
"""


def main():
    add_tool_paths()
    parser = argparse.ArgumentParser(description="StudioRec Cross-Platform Local Web Studio")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"HTTP port (default {DEFAULT_PORT})")
    parser.add_argument("--open", action="store_true", help="Open StudioRec in the default browser")
    parser.add_argument("--ai-status", action="store_true", help="Print status table for all 4 AI CLI accounts and exit")
    args = parser.parse_args()

    if args.ai_status:
        print_ai_status_table()
        return

    root = sessions_root()
    server = StudioServer(args.port, root)
    url = f"http://{HOST}:{server.port}"
    print(f"StudioRec Web Studio listening at {url} (sessions: {root})", flush=True)
    if args.open:
        threading.Timer(0.35, lambda: webbrowser.open(url)).start()
    def stop(_signum, _frame):
        raise KeyboardInterrupt

    for name in ("SIGTERM", "SIGHUP", "SIGBREAK"):
        if hasattr(signal, name):
            try:
                signal.signal(getattr(signal, name), stop)
            except (ValueError, OSError):
                pass
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down StudioRec Web Studio.")
    finally:
        server.shutdown_jobs()  # never leave an engine/ffmpeg running without a server
        server.server_close()


if __name__ == "__main__":
    main()
