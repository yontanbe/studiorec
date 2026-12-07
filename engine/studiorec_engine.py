#!/usr/bin/env python3
"""StudioRec engine: enhance, transcribe, silence, render. Everything runs locally."""
import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path.home() / ".studiorec"
os.environ["PATH"] = f"{ROOT / 'venv' / 'bin'}:/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")
MODEL_HE = ROOT / "models" / "ggml-ivrit-turbo.bin"
MODEL_EN = ROOT / "models" / "ggml-large-v3-turbo.bin"

# שרשרת סאונד אולפן: פילטר נמוכים, EQ לקול, דה-אסר, קומפרסור, נירמול עוצמה
STUDIO_CHAIN = ",".join([
    "highpass=f=80",
    "equalizer=f=200:t=q:w=1:g=-2",     # פחות עכירות
    "equalizer=f=3500:t=q:w=1:g=2",     # בהירות ונוכחות
    "equalizer=f=10000:t=h:w=0.7:g=1.5",  # אוויר
    "deesser=i=0.4",
    "acompressor=threshold=-20dB:ratio=3:attack=10:release=120:makeup=3",
    "loudnorm=I=-16:TP=-1.5:LRA=9",
    "alimiter=limit=0.95",
])


def run(cmd, **kw):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    return subprocess.run([str(c) for c in cmd], check=True, **kw)


def have(tool):
    return shutil.which(tool) is not None


def enhance(session: Path):
    src = session / "mic.wav"
    out = session / "mic_clean.wav"
    work = src
    if have("deepFilter"):
        tmp = session / "_df"
        tmp.mkdir(exist_ok=True)
        run(["deepFilter", "-o", tmp, src])
        produced = next(tmp.glob("*.wav"), None)
        if produced:
            work = produced
    else:
        print("deepFilter לא מותקן, מדלג על ניקוי רעשים נוירוני", file=sys.stderr)
    run(["ffmpeg", "-y", "-i", work, "-af", STUDIO_CHAIN, "-ar", "48000", "-c:a", "pcm_s24le", out])
    shutil.rmtree(session / "_df", ignore_errors=True)
    return out


def transcribe(session: Path, lang: str):
    audio = session / "mic_clean.wav"
    if not audio.exists():
        audio = session / "mic.wav"
    wav16 = session / "_16k.wav"
    run(["ffmpeg", "-y", "-i", audio, "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav16])
    model = MODEL_HE if lang == "he" else MODEL_EN
    cli = shutil.which("whisper-cli") or shutil.which("whisper-cpp")
    if not cli:
        raise SystemExit("whisper-cli לא נמצא. התקן: brew install whisper-cpp")
    if not model.exists():
        raise SystemExit(f"מודל חסר: {model}. הרץ install.sh")
    base = session / "transcript"
    run([cli, "-m", model, "-l", lang, "-f", wav16, "-osrt", "-oj", "-of", base])
    wav16.unlink(missing_ok=True)
    return base.with_suffix(".srt")


def find_silences(audio: Path, noise_db=-35, min_len=0.8):
    p = subprocess.run(
        ["ffmpeg", "-i", str(audio), "-af", f"silencedetect=noise={noise_db}dB:d={min_len}", "-f", "null", "-"],
        capture_output=True, text=True)
    starts, ends = [], []
    for line in p.stderr.splitlines():
        if "silence_start:" in line:
            starts.append(float(line.split("silence_start:")[1].strip()))
        elif "silence_end:" in line:
            ends.append(float(line.split("silence_end:")[1].split("|")[0].strip()))
    return list(zip(starts, ends))


def keep_segments(audio: Path, duration: float, pad=0.25):
    """החזר קטעים לשמירה: שתיקות ארוכות נחתכות, משאירים שוליים כדי לשמור קצב טבעי."""
    keep, cursor = [], 0.0
    for s, e in find_silences(audio):
        a, b = s + pad, e - pad
        if b - a < 0.2:
            continue
        keep.append((cursor, a))
        cursor = b
    keep.append((cursor, duration))
    return [(a, b) for a, b in keep if b - a > 0.05]


def duration_of(path: Path) -> float:
    out = subprocess.check_output(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path)])
    return float(out.decode().strip())


def render(session: Path, layout: str, captions: bool = True, remove_silence: bool = True,
           intro: Path | None = None, outro: Path | None = None):
    screen = session / "screen.mov"
    cam = session / "camera.mov"
    audio = session / "mic_clean.wav"
    if not audio.exists():
        audio = session / "mic.wav"
    srt = session / "transcript.srt"
    out = session / "final.mp4"

    dur = duration_of(audio)
    inputs = ["-i", str(screen)]
    has_cam = cam.exists()
    if has_cam:
        inputs += ["-i", str(cam)]
    inputs += ["-i", str(audio)]
    a_idx = 2 if has_cam else 1

    if layout == "loom" and has_cam:
        vf = ("[0:v]scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2[bg];"
              "[1:v]scale=360:360:force_original_aspect_ratio=increase,crop=360:360,format=yuva420p,"
              "geq=lum='p(X,Y)':a='if(lte(hypot(X-180,Y-180),180),255,0)'[cam];"
              "[bg][cam]overlay=W-w-48:H-h-48[v]")
    elif layout == "podcast" and has_cam:
        vf = "[1:v]scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080[v]"
    elif layout == "split" and has_cam:
        vf = ("[0:v]scale=1080:960:force_original_aspect_ratio=decrease,pad=1080:960:(ow-iw)/2:(oh-ih)/2[top];"
              "[1:v]scale=1080:960:force_original_aspect_ratio=increase,crop=1080:960[bot];"
              "[top][bot]vstack[v]")
    else:
        vf = "[0:v]scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2[v]"

    if captions and srt.exists():
        style = "FontName=Arial,FontSize=28,Bold=1,Outline=3,Shadow=0,Alignment=2,MarginV=60"
        vf += f";[v]subtitles='{srt}':force_style='{style}'[vout]"
        vmap = "[vout]"
    else:
        vf = vf.replace("[v]", "[vout]") if vf.endswith("[v]") else vf + ";[v]null[vout]"
        vmap = "[vout]"

    tmp = session / "_body.mp4"
    run(["ffmpeg", "-y", *inputs, "-filter_complex", vf, "-map", vmap, "-map", f"{a_idx}:a",
         "-c:v", "libx264", "-preset", "slow", "-crf", "16", "-pix_fmt", "yuv420p",
         "-c:a", "aac", "-b:a", "256k", "-shortest", tmp])

    if remove_silence:
        segs = keep_segments(audio, dur)
        if len(segs) > 1:
            parts = []
            for i, (a, b) in enumerate(segs):
                parts.append(f"[0:v]trim={a}:{b},setpts=PTS-STARTPTS[v{i}];"
                             f"[0:a]atrim={a}:{b},asetpts=PTS-STARTPTS[a{i}]")
            cat = "".join(f"[v{i}][a{i}]" for i in range(len(segs)))
            fc = ";".join(parts) + f";{cat}concat=n={len(segs)}:v=1:a=1[v][a]"
            cut = session / "_cut.mp4"
            run(["ffmpeg", "-y", "-i", tmp, "-filter_complex", fc, "-map", "[v]", "-map", "[a]",
                 "-c:v", "libx264", "-preset", "slow", "-crf", "16", "-c:a", "aac", "-b:a", "256k", cut])
            tmp.unlink()
            cut.rename(tmp)

    pieces = [p for p in (intro, tmp, outro) if p and Path(p).exists()]
    if len(pieces) > 1:
        lst = session / "_list.txt"
        lst.write_text("".join(f"file '{Path(p).resolve()}'\n" for p in pieces))
        run(["ffmpeg", "-y", "-f", "concat", "-safe", "0", "-i", lst, "-c", "copy", out])
        lst.unlink()
        tmp.unlink(missing_ok=True)
    else:
        tmp.rename(out)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["enhance", "transcribe", "render", "all"])
    ap.add_argument("session")
    ap.add_argument("--layout", default="loom", choices=["loom", "podcast", "split"])
    ap.add_argument("--lang", default="he", choices=["he", "en"])
    ap.add_argument("--no-captions", action="store_true")
    ap.add_argument("--keep-silence", action="store_true")
    ap.add_argument("--intro")
    ap.add_argument("--outro")
    a = ap.parse_args()
    s = Path(a.session)

    if a.cmd in ("enhance", "all"):
        enhance(s)
    if a.cmd in ("transcribe", "all") and not a.no_captions:
        transcribe(s, a.lang)
    if a.cmd in ("render", "all"):
        out = render(s, a.layout, captions=not a.no_captions, remove_silence=not a.keep_silence,
                     intro=Path(a.intro) if a.intro else None, outro=Path(a.outro) if a.outro else None)
        print("הסרטון המוכן:", out)


if __name__ == "__main__":
    main()
