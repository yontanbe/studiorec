"""Shared helpers for the engine test-suite (stdlib only).

The media tests need ffmpeg/ffprobe and Pillow; they skip, with a clear reason, when either is
missing. Everything is generated synthetically at test time under a temporary directory.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
ENGINE_DIR = REPO / "engine"
ENGINE = ENGINE_DIR / "studiorec_engine.py"
if str(ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(ENGINE_DIR))

try:
    import studiorec_engine as engine  # noqa: E402
except Exception as exc:  # pragma: no cover - import problems fail the pure tests loudly
    raise SystemExit(f"cannot import the engine: {exc}")

try:
    import PIL  # noqa: F401
    HAVE_PIL = True
except ImportError:
    HAVE_PIL = False

engine.log = lambda message: None  # keep test output readable
FFMPEG, FFPROBE = engine.FFMPEG, engine.FFPROBE
HAVE_FFMPEG = bool(shutil.which(FFMPEG) or Path(FFMPEG).is_file()) and bool(shutil.which(FFPROBE) or Path(FFPROBE).is_file())

NEEDS_MEDIA = unittest.skipUnless(HAVE_FFMPEG and HAVE_PIL,
                                  "needs ffmpeg + ffprobe on PATH and Pillow (use ~/.studiorec/venv)")
NEEDS_FFMPEG = unittest.skipUnless(HAVE_FFMPEG, "needs ffmpeg + ffprobe on PATH")
POSIX = unittest.skipIf(os.name == "nt", "POSIX process semantics")


def tmpdir(prefix="studiorec-test-"):
    return Path(tempfile.mkdtemp(prefix=prefix))


def ffmpeg(*args):
    subprocess.run([FFMPEG, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", *map(str, args)],
                   check=True)


def probe(path):
    out = subprocess.check_output([FFPROBE, "-v", "error", "-show_streams", "-show_format", "-of", "json",
                                   str(path)])
    return json.loads(out)


def streams(path):
    info = probe(path)
    video = next((s for s in info["streams"] if s["codec_type"] == "video"), None)
    audio = next((s for s in info["streams"] if s["codec_type"] == "audio"), None)
    return video, audio, info["format"]


def integrated_loudness(path):
    """EBU R128 integrated loudness in LUFS (None for digital silence)."""
    p = subprocess.run([FFMPEG, "-hide_banner", "-nostats", "-i", str(path), "-af", "ebur128", "-f", "null", "-"],
                       capture_output=True, text=True)
    marker = p.stderr.rfind("Integrated loudness:")
    if marker < 0:
        return None
    line = p.stderr[marker:].split("I:")[1].split("LUFS")[0].strip()
    try:
        value = float(line)
    except ValueError:
        return None
    return value if value > -69 else None


def has_faststart(path):
    """True when the moov atom precedes mdat, so the file can start playing while downloading."""
    with open(path, "rb") as fh:
        offset = 0
        seen = []
        while len(seen) < 8:
            header = fh.read(8)
            if len(header) < 8:
                break
            size = int.from_bytes(header[:4], "big")
            kind = header[4:].decode("latin-1")
            seen.append(kind)
            if size == 1:
                size = int.from_bytes(fh.read(8), "big")
                fh.seek(offset + size)
            elif size == 0:
                break
            else:
                fh.seek(offset + size)
            offset += size
    return "moov" in seen and ("mdat" not in seen or seen.index("moov") < seen.index("mdat"))


def raw_gray_frames(path, start, count, width=64, height=36, fps=30):
    """Decode `count` frames starting at `start` as 8-bit gray bytes."""
    out = subprocess.check_output([FFMPEG, "-v", "error", "-ss", str(start), "-i", str(path), "-frames:v",
                                   str(count), "-vf", f"scale={width}:{height},fps={fps}", "-pix_fmt", "gray",
                                   "-f", "rawvideo", "-"])
    size = width * height
    return [out[i:i + size] for i in range(0, len(out), size)]


def audio_samples(path, rate=8000):
    import array
    raw = subprocess.check_output([FFMPEG, "-v", "error", "-i", str(path), "-map", "0:a:0", "-ac", "1",
                                  "-ar", str(rate), "-f", "f32le", "-"])
    samples = array.array("f")
    samples.frombytes(raw)
    return samples


def run_engine(*args, env=None, timeout=300, python=None):
    """Run the engine CLI in an isolated interpreter (`-I`) and return the CompletedProcess."""
    full_env = {**os.environ, **(env or {})}
    return subprocess.run([python or sys.executable, "-I", str(ENGINE), *map(str, args)], capture_output=True,
                          text=True, errors="replace", timeout=timeout, env=full_env)


# --------------------------------------------------------------------------- media fixtures

DURATION = 8.0
SILENCE = (2.0, 5.0)           # digital silence in the microphone track
FLASH_AT = 5.0                 # the camera turns bright exactly when the voice resumes
SEGMENTS = [
    {"start": 0.2, "end": 1.8, "text": "שלום וברוכים הבאים ל-StudioRec 2026"},
    {"start": 5.2, "end": 7.5, "text": "Hello עולם (world) — 50% הנחה!"},
]


def make_session(directory, with_screen=True, with_camera=True, with_mic=True, duration=DURATION):
    """Create a recording folder: screen (with its own tone), camera (dark, then bright at FLASH_AT), mic."""
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    if with_screen:
        ffmpeg("-f", "lavfi", "-i", f"testsrc2=s=1280x720:r=30:d={duration}", "-f", "lavfi", "-i",
               f"sine=f=700:r=48000:d={duration}", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac",
               directory / "screen.mov")
    if with_camera:
        ffmpeg("-f", "lavfi", "-i", f"color=c=0x202020:s=640x480:r=30:d={FLASH_AT}", "-f", "lavfi", "-i",
               f"color=c=0xEBEBEB:s=640x480:r=30:d={duration - FLASH_AT}", "-filter_complex",
               "[0:v][1:v]concat=n=2:v=1[v]", "-map", "[v]", "-c:v", "libx264", "-pix_fmt", "yuv420p",
               directory / "camera.mov")
    if with_mic:
        ffmpeg("-f", "lavfi", "-i", f"sine=f=440:r=48000:d={duration}", "-af",
               f"volume=enable='between(t,{SILENCE[0]},{SILENCE[1]})':volume=0", "-ac", "1", "-c:a", "pcm_s24le",
               directory / "mic.wav")
    return directory


def write_segments(directory, segments=SEGMENTS):
    Path(directory, "segments.json").write_text(json.dumps(segments, ensure_ascii=False), encoding="utf-8")


def write_edit(directory, **changes):
    edit = engine.load_edit(Path(directory)) if (Path(directory) / "edit.json").exists() else engine.clean_edit({})
    edit.update(changes)
    engine.save_edit(Path(directory), edit)
    return edit


def loudness_and_peak(path):
    """(integrated LUFS, true peak dBTP) via ebur128."""
    p = subprocess.run([FFMPEG, "-hide_banner", "-nostats", "-i", str(path), "-af", "ebur128=peak=true", "-f", "null", "-"],
                       capture_output=True, text=True)
    summary = p.stderr[p.stderr.rfind("Summary:"):]
    lufs = float(summary.split("I:")[1].split("LUFS")[0])
    peak = float(summary.split("True peak:")[1].split("Peak:")[1].split("dBFS")[0])
    return lufs, peak


def keyframe_times(path):
    out = subprocess.check_output([FFPROBE, "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time,flags",
                                   "-of", "csv=p=0", str(path)], text=True)
    return sorted(float(line.split(",")[0]) for line in out.splitlines() if line.split(",")[1].startswith("K"))
