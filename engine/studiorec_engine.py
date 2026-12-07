#!/usr/bin/env python3
"""StudioRec engine. Everything runs locally.

Commands (session = a recording folder):
  enhance     studio audio chain  -> mic_clean.wav
  transcribe  whisper.cpp (ivrit.ai for Hebrew) -> segments.json, transcript.srt
  render      layout + burned captions + cuts + silence removal -> final.mp4
  all         enhance (if enabled) + transcribe (if no segments yet) + render

Settings come from edit.json written by the app editor.
"""
import argparse
import json
import re
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path.home() / ".studiorec"
os.environ["PATH"] = f"{ROOT / 'venv' / 'bin'}:/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")
def _pick_ffmpeg():
    """ffmpeg-full includes libass (burned captions); plain Homebrew ffmpeg no longer does."""
    for d in ("/opt/homebrew/opt/ffmpeg-full/bin", "/usr/local/opt/ffmpeg-full/bin"):
        if os.path.exists(os.path.join(d, "ffmpeg")):
            return os.path.join(d, "ffmpeg"), os.path.join(d, "ffprobe")
    return "ffmpeg", "ffprobe"


FFMPEG, FFPROBE = _pick_ffmpeg()


def _ffmpeg_major():
    try:
        out = subprocess.run([FFMPEG, "-version"], capture_output=True, text=True).stdout
        m = re.search(r"ffmpeg version n?(\d+)", out)
        return int(m.group(1)) if m else 0
    except Exception:
        return 0


def filter_script_args(path):
    """ffmpeg 7+ reads a filter graph from a file with -/filter_complex; older versions use -filter_complex_script."""
    return ["-/filter_complex", str(path)] if _ffmpeg_major() >= 7 else ["-filter_complex_script", str(path)]
MODELS = {"he": ROOT / "models" / "ggml-ivrit-turbo.bin", "en": ROOT / "models" / "ggml-large-v3-turbo.bin"}

DEFAULT_EDIT = {
    "layout": "loom", "lang": "he", "captions": True, "caption_style": "graffiti",
    "remove_silence": True, "enhance": True, "cam_x": 0.86, "cam_y": 0.78, "cam_size": 0.26,
    "trim_start": 0.0, "trim_end": None, "cuts": [], "intro": None, "outro": None,
    "voice_commands": True, "claude_auto": False,
    "logo": None, "logo_pos": "tr", "logo_size": 0.12, "logo_opacity": 0.85,
    "background": "none", "background_image": None,
}

# שרשרת סאונד אולפן
STUDIO_CHAIN = [
    "highpass=f=80",                          # רעמים ורעש נמוך
    "equalizer=f=250:t=q:w=1.2:g=-2.5",       # פחות עכירות בוקסית
    "equalizer=f=3200:t=q:w=1:g=2.5",         # נוכחות ובהירות
    "equalizer=f=11000:t=h:w=0.7:g=2",        # אוויר
    "agate=threshold=0.012:ratio=1.8:attack=8:release=250:range=0.35",  # מנמיך רעש רקע בין משפטים
    "deesser=i=0.45",                         # ס' חדות
    "acompressor=threshold=-21dB:ratio=3.5:attack=8:release=150:makeup=3",
    "loudnorm=I=-16:TP=-1.5:LRA=8",          # עוצמה סטנדרטית לרשתות וליוטיוב
    "alimiter=limit=0.95",
]

CAPTION_STYLES = {
    "graffiti": "FontName=Arial,Bold=1,FontSize={fs},PrimaryColour=&H00000000,OutlineColour=&H0000E5FF,"
                "BackColour=&H0000E5FF,BorderStyle=3,Outline=4,Shadow=0,Alignment=2,MarginV={mv}",
    "box": "FontName=Arial,Bold=1,FontSize={fs},PrimaryColour=&H00FFFFFF,OutlineColour=&H80000000,"
           "BackColour=&H80000000,BorderStyle=3,Outline=5,Shadow=0,Alignment=2,MarginV={mv}",
    "clean": "FontName=Arial,Bold=1,FontSize={fs},PrimaryColour=&H00FFFFFF,OutlineColour=&H00000000,"
             "BorderStyle=1,Outline=2.5,Shadow=1,Alignment=2,MarginV={mv}",
}


def log(msg):
    print(msg, flush=True)


def run(cmd, cwd=None):
    cmd = [str(c) for c in cmd]
    log("$ " + " ".join(cmd[:6]) + (" ..." if len(cmd) > 6 else ""))
    subprocess.run(cmd, check=True, cwd=cwd)


def ff(*args, cwd=None):
    run([FFMPEG, "-hide_banner", "-loglevel", "error", "-y", *args], cwd=cwd)


def have(tool):
    return shutil.which(tool) is not None


def load_edit(s: Path) -> dict:
    d = dict(DEFAULT_EDIT)
    f = s / "edit.json"
    if f.exists():
        d.update(json.loads(f.read_text(encoding="utf-8")))
    return d


def save_edit(s: Path, edit: dict):
    (s / "edit.json").write_text(json.dumps(edit, ensure_ascii=False, indent=2, sort_keys=True), encoding="utf-8")


def load_segments(s: Path):
    f = s / "segments.json"
    return json.loads(f.read_text(encoding="utf-8")) if f.exists() else []


def load_markers(s: Path):
    f = s / "session.json"
    if not f.exists():
        return []
    try:
        return json.loads(f.read_text(encoding="utf-8")).get("markers", []) or []
    except Exception:
        return []


def duration_of(path: Path) -> float:
    out = subprocess.check_output(
        [FFPROBE, "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path)])
    return float(out.decode().strip())


def video_codec_args():
    enc = subprocess.run([FFMPEG, "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    if "h264_videotoolbox" in enc and sys.platform == "darwin":
        return ["-c:v", "h264_videotoolbox", "-b:v", "14M", "-maxrate", "20M", "-pix_fmt", "yuv420p"]
    return ["-c:v", "libx264", "-preset", "medium", "-crf", "17", "-pix_fmt", "yuv420p"]


# ---------------- סאונד ----------------

def enhance(s: Path):
    log("STEP ניקוי סאונד")
    src = s / "mic.wav"
    if not src.exists():
        raise SystemExit("אין mic.wav בהקלטה")
    work, chain = src, list(STUDIO_CHAIN)
    if have("deepFilter"):
        tmp = s / "_df"
        tmp.mkdir(exist_ok=True)
        run(["deepFilter", "-o", tmp, src])
        produced = next(tmp.glob("*.wav"), None)
        if produced:
            work = produced
    else:
        log("deepFilter לא מותקן, משתמש בניקוי רעשים של ffmpeg")
        chain.insert(1, "afftdn=nf=-25:tn=1")
    ff("-i", work, "-af", ",".join(chain), "-ar", "48000", "-ac", "1", "-c:a", "pcm_s24le", s / "mic_clean.wav")
    shutil.rmtree(s / "_df", ignore_errors=True)
    log("מוכן: mic_clean.wav")


# ---------------- תמלול ----------------

def whisper_json_to_segments(data: dict):
    segs = []
    for t in data.get("transcription", []):
        text = (t.get("text") or "").strip()
        if not text:
            continue
        o = t.get("offsets", {})
        segs.append({"start": o.get("from", 0) / 1000.0, "end": o.get("to", 0) / 1000.0, "text": text})
    return segs


def srt_time(t: float) -> str:
    ms = int(round(t * 1000))
    h, ms = divmod(ms, 3600000)
    m, ms = divmod(ms, 60000)
    sec, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{sec:02d},{ms:03d}"


def write_srt(segs, path: Path):
    lines = []
    for i, sg in enumerate(segs, 1):
        lines += [str(i), f"{srt_time(sg['start'])} --> {srt_time(sg['end'])}", sg["text"], ""]
    path.write_text("\n".join(lines), encoding="utf-8")


def transcribe(s: Path, lang: str):
    log("STEP תמלול")
    audio = s / "mic_clean.wav" if (s / "mic_clean.wav").exists() else s / "mic.wav"
    wav16 = s / "_16k.wav"
    ff("-i", audio, "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", wav16)
    cli = shutil.which("whisper-cli") or shutil.which("whisper-cpp")
    if not cli:
        raise SystemExit("whisper-cli לא נמצא. הרץ: brew install whisper-cpp")
    model = MODELS.get(lang, MODELS["en"])
    if not model.exists():
        raise SystemExit(f"מודל חסר: {model}. הרץ install.sh")
    base = s / "transcript"
    run([cli, "-m", model, "-l", lang, "-f", wav16, "-oj", "-of", base, "-ml", "42", "-sow", "-np"])
    wav16.unlink(missing_ok=True)
    raw = (s / "transcript.json").read_bytes().decode("utf-8", errors="replace")
    segs = whisper_json_to_segments(json.loads(raw))
    (s / "segments.json").write_text(json.dumps(segs, ensure_ascii=False, indent=1), encoding="utf-8")
    write_srt(segs, s / "transcript.srt")
    log(f"מוכן: {len(segs)} קטעי תמלול")


# ---------------- הכנה ----------------

def prepare(s: Path):
    """מחבר חלקים של הקלטה עם השהיות, ובפעם הראשונה חותך את השקט בהתחלה ובסוף."""
    log("STEP הכנה")
    for kind, ext in (("screen", "mov"), ("camera", "mov"), ("mic", "wav")):
        base = s / f"{kind}.{ext}"
        parts = sorted(s.glob(f"{kind}_[0-9][0-9][0-9].{ext}"))
        if base.exists() or not parts:
            continue
        if len(parts) == 1:
            parts[0].rename(base)
            continue
        lst = s / f"_{kind}_list.txt"
        lst.write_text("".join(f"file '{p.name}'\n" for p in parts))
        ff("-f", "concat", "-safe", "0", "-i", lst.name, "-c", "copy", base.name, cwd=s)
        lst.unlink()
        log(f"חיברתי {len(parts)} חלקים של {kind}")
    if not (s / "edit.json").exists():
        e = dict(DEFAULT_EDIT)
        if os.environ.get("STUDIOREC_UI_LANG") == "en":
            e["lang"] = "en"
        mic = s / "mic.wav"
        if mic.exists():
            dur = duration_of(mic)
            sil = find_silences(mic, min_len=0.6)
            if sil and sil[0][0] < 0.15:
                e["trim_start"] = round(max(0.0, sil[0][1] - 0.25), 2)
            if sil and sil[-1][1] >= dur - 0.15 and sil[-1][0] > e["trim_start"] + 1:
                e["trim_end"] = round(min(dur, sil[-1][0] + 0.4), 2)
            log(f"שקט בהתחלה נחתך: {e['trim_start']} שניות")
        save_edit(s, e)


# ---------------- פקודות מחיקה ----------------

VOICE_CMDS = ["קלוד מחק", "קלוד תמחק", "קלאוד מחק", "קלאוד תמחק", "קלוד תוריד", "מחק את זה", "תמחק את זה",
              "תמחק את המשפט", "מחק את המשפט", "מחק מחק", "claude delete", "claude cut", "cloud delete",
              "delete that", "cut that"]


def norm(t: str) -> str:
    return " ".join(re.sub(r"[^\w\s]", " ", t.lower()).split())


NORM_CMDS = [norm(c) for c in VOICE_CMDS]


def apply_auto_cuts(s: Path, edit: dict):
    """פקודות קוליות (קלוד מחק) וכפתור המספריים בפאנל: מוחקים את הפקודה ואת המשפט שלפניה."""
    log("STEP פקודות מחיקה")
    segs = load_segments(s)
    cuts = [c for c in edit.get("cuts", []) if c.get("source") not in ("voice", "marker")]
    n_voice = n_marker = 0
    if edit.get("voice_commands", True):
        for i, sg in enumerate(segs):
            if any(cmd in norm(sg["text"]) for cmd in NORM_CMDS):
                start = segs[i - 1]["start"] if i > 0 else sg["start"]
                cuts.append({"start": start, "end": sg["end"], "source": "voice"})
                n_voice += 1
    for m in load_markers(s):
        if m.get("type") != "cut_prev":
            continue
        t = float(m["time"])
        before = [sg for sg in segs if sg["start"] < t - 0.2]
        start = before[-1]["start"] if before else max(0.0, t - 4.0)
        cuts.append({"start": start, "end": t + 0.2, "source": "marker"})
        n_marker += 1
    cuts.sort(key=lambda c: c["start"])
    edit["cuts"] = cuts
    save_edit(s, edit)
    log(f"פקודות קוליות: {n_voice}, סימונים מהפאנל: {n_marker}")


# ---------------- עריכה עם Claude Code ----------------

CLAUDE_AUTO_TASK = ("Clean this recording like a professional editor: remove false starts and repeated takes "
                    "(keep the last complete take), stumbles, segments that are only filler words, and chatter "
                    "before the real start or after the real end. Do not remove real content.")


def find_claude():
    home = Path.home()
    for c in (shutil.which("claude"), home / ".local/bin/claude", home / ".claude/local/claude",
              Path("/opt/homebrew/bin/claude"), Path("/usr/local/bin/claude")):
        if c and Path(c).exists():
            return str(c)
    return None


def claude_edit(s: Path, edit: dict, instruction: str, auto: bool):
    log("STEP עריכה עם Claude")
    segs = load_segments(s)
    if not segs:
        raise SystemExit("צריך תמלול לפני עריכה עם Claude")
    cli = find_claude()
    if not cli:
        raise SystemExit("Claude Code לא נמצא במחשב. התקן: npm install -g @anthropic-ai/claude-code")
    lines = "\n".join(f'{i}\t{sg["start"]:.1f}-{sg["end"]:.1f}\t{sg["text"]}' for i, sg in enumerate(segs))
    lang = "Hebrew" if edit.get("lang") == "he" else "English"
    task = CLAUDE_AUTO_TASK if auto else instruction.strip()
    prompt = f"""You are a professional video editor. This is the transcript of a {lang} talking-head recording,
one segment per line: index, seconds, text.

{lines}

Task: {task}

Rules: you can only remove whole segments, by index. Remove only what the task asks for. If a sentence was said
twice, keep the last complete take. Reply with ONLY a JSON object and nothing else:
{{"remove": [list of indices], "notes": "one short sentence in {lang} describing what you removed"}}"""
    log("שולח ל Claude Code...")
    p = subprocess.run([cli, "-p", "--output-format", "text"], input=prompt, capture_output=True, text=True, timeout=900)
    if p.returncode != 0:
        raise SystemExit(f"Claude Code נכשל: {p.stderr.strip()[:400]}")
    m = re.search(r"\{.*\}", p.stdout, re.S)
    if not m:
        raise SystemExit("לא קיבלתי JSON מ Claude: " + p.stdout.strip()[:300])
    data = json.loads(m.group(0))
    remove = sorted({int(i) for i in data.get("remove", []) if str(i).lstrip("-").isdigit() and 0 <= int(i) < len(segs)})
    src = "claude-auto" if auto else "claude"
    cuts = [c for c in edit.get("cuts", []) if not (auto and c.get("source") == "claude-auto")]
    cuts += [{"start": segs[i]["start"], "end": segs[i]["end"], "source": src} for i in remove]
    cuts.sort(key=lambda c: c["start"])
    edit["cuts"] = cuts
    save_edit(s, edit)
    notes = data.get("notes", "")
    with open(s / "claude_notes.txt", "a", encoding="utf-8") as f:
        f.write(f"[{task}]\n{notes}\nremoved: {remove}\n\n")
    log(f"Claude הסיר {len(remove)} קטעים. {notes}")


# ---------------- עריכה ----------------

def find_silences(audio: Path, noise_db=-38, min_len=1.0):
    """Returns (start, end) pairs, including a silence that runs to the end of the file."""
    p = subprocess.run(
        [FFMPEG, "-hide_banner", "-i", str(audio), "-af", f"silencedetect=noise={noise_db}dB:d={min_len}",
         "-f", "null", "-"], capture_output=True, text=True)
    starts, ends = [], []
    for line in p.stderr.splitlines():
        if "silence_start:" in line:
            starts.append(float(line.split("silence_start:")[1].strip()))
        elif "silence_end:" in line:
            ends.append(float(line.split("silence_end:")[1].split("|")[0].strip()))
    if len(starts) > len(ends):
        ends.append(duration_of(audio))
    return list(zip(starts, ends))


def keep_ranges(dur: float, edit: dict, audio: Path, pad=0.3):
    """מה נשאר בסרטון: חיתוך התחלה וסוף, פחות חיתוכים ידניים, פחות שתיקות ארוכות (עם שוליים לקצב טבעי)."""
    start = max(0.0, float(edit.get("trim_start") or 0))
    end = float(edit["trim_end"]) if edit.get("trim_end") else dur
    end = min(end, dur)
    removed = [(float(c["start"]), float(c["end"])) for c in edit.get("cuts", [])]
    if edit.get("remove_silence"):
        removed += [(a + pad, b - pad) for a, b in find_silences(audio) if (b - pad) - (a + pad) > 0.2]
    removed.sort()
    merged = []
    for a, b in removed:
        if merged and a <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], b))
        else:
            merged.append((a, b))
    keep, cur = [], start
    for a, b in merged:
        if b <= cur:
            continue
        if a >= end:
            break
        if a > cur:
            keep.append((cur, a))
        cur = max(cur, b)
    if cur < end:
        keep.append((cur, end))
    return [(a, b) for a, b in keep if b - a > 0.05]


def even(n):
    n = int(n)
    return n - (n % 2)


def make_masks(s: Path, d: int):
    mask, ring = s / "_mask.png", s / "_ring.png"
    r = d + 12
    ff("-f", "lavfi", "-i", f"color=c=black:s={d}x{d}:d=1", "-vf",
       f"format=gray,geq=lum='if(lte(hypot(X-{d / 2},Y-{d / 2}),{d / 2 - 1}),255,0)'", "-frames:v", "1", mask)
    ff("-f", "lavfi", "-i", f"color=c=white:s={r}x{r}:d=1", "-vf",
       f"format=rgba,geq=r=255:g=255:b=255:a='if(lte(hypot(X-{r / 2},Y-{r / 2}),{r / 2 - 1}),255,0)'",
       "-frames:v", "1", ring)
    return mask, ring


def build_video(s: Path, edit: dict, W: int, H: int):
    screen, cam = s / "screen.mov", s / "camera.mov"
    if edit.get("background", "none") != "none" and (s / "camera_bg.mov").exists():
        cam = s / "camera_bg.mov"
    has_screen, has_cam = screen.exists(), cam.exists()
    layout = edit["layout"]
    bg = f"scale={W}:{H}:force_original_aspect_ratio=decrease,pad={W}:{H}:(ow-iw)/2:(oh-ih)/2:color=0x101014,setsar=1,fps=30"
    inputs, fc = [], []
    if not has_screen:
        layout = "podcast"
    if has_screen:
        inputs += ["-i", screen]
    if has_cam:
        inputs += ["-i", cam]
    si, ci = 0, (1 if has_screen else 0)

    if layout == "loom" and has_cam:
        d = even(float(edit["cam_size"]) * H)
        mask, ring = make_masks(s, d)
        inputs += ["-loop", "1", "-i", mask, "-loop", "1", "-i", ring]
        x = min(max(int(float(edit["cam_x"]) * W - d / 2), 0), W - d)
        y = min(max(int(float(edit["cam_y"]) * H - d / 2), 0), H - d)
        fc += [f"[{si}:v]{bg}[bg]",
               f"[{ci}:v]scale={d}:{d}:force_original_aspect_ratio=increase,crop={d}:{d},fps=30,format=rgba[c]",
               f"[{ci + 1}:v]format=gray,scale={d}:{d}[m]",
               "[c][m]alphamerge[cm]",
               f"[bg][{ci + 2}:v]overlay={x - 6}:{y - 6}:shortest=1[b1]",
               f"[b1][cm]overlay={x}:{y}:eof_action=repeat[v]"]
    elif layout == "podcast" and has_cam:
        fc += [f"[{ci}:v]scale={W}:{H}:force_original_aspect_ratio=increase,crop={W}:{H},setsar=1,fps=30[v]"]
    elif layout == "split" and has_cam:
        h2 = H // 2
        fc += [f"[{si}:v]scale={W}:{h2}:force_original_aspect_ratio=decrease,pad={W}:{h2}:(ow-iw)/2:(oh-ih)/2:color=0x101014,setsar=1,fps=30[top]",
               f"[{ci}:v]scale={W}:{h2}:force_original_aspect_ratio=increase,crop={W}:{h2},setsar=1,fps=30[bot]",
               "[top][bot]vstack[v]"]
    elif layout == "side" and has_cam:
        w2 = W // 2
        fc += [f"[{si}:v]scale={w2}:{H}:force_original_aspect_ratio=decrease,pad={w2}:{H}:(ow-iw)/2:(oh-ih)/2:color=0x101014,setsar=1,fps=30[l]",
               f"[{ci}:v]scale={w2}:{H}:force_original_aspect_ratio=increase,crop={w2}:{H},setsar=1,fps=30[r]",
               "[l][r]hstack[v]"]
    else:
        fc += [f"[{si}:v]{bg}[v]"]
    return inputs, fc


def render(s: Path, edit: dict):
    log("STEP ייצוא")
    layout = edit["layout"]
    W, H = (1080, 1920) if layout == "split" else (1920, 1080)
    audio = s / "mic_clean.wav" if (s / "mic_clean.wav").exists() else s / "mic.wav"
    dur = duration_of(audio)

    inputs, fc = build_video(s, edit, W, H)
    vlabel = "v"
    logo = edit.get("logo")
    if logo and Path(logo).exists():
        li = sum(1 for x in inputs if x == "-i")
        inputs += ["-i", logo]
        lh = even(float(edit.get("logo_size", 0.12)) * H)
        m = int(0.035 * H)
        pos = {"tl": (f"{m}", f"{m}"), "tr": (f"W-w-{m}", f"{m}"),
               "bl": (f"{m}", f"H-h-{m}"), "br": (f"W-w-{m}", f"H-h-{m}")}.get(edit.get("logo_pos", "tr"))
        fc += [f"[{li}:v]format=rgba,scale=-2:{lh},colorchannelmixer=aa={float(edit.get('logo_opacity', 0.85)):.2f}[lg]",
               f"[v][lg]overlay={pos[0]}:{pos[1]}[vl]"]
        vlabel = "vl"
    a_idx = sum(1 for x in inputs if x == "-i")
    inputs += ["-i", audio]

    segs_file = s / "segments.json"
    has_ass = "subtitles" in subprocess.run([FFMPEG, "-hide_banner", "-filters"], capture_output=True, text=True).stdout
    if edit.get("captions") and segs_file.exists() and not has_ass:
        log("אזהרה: ה ffmpeg המותקן בלי libass, מייצא בלי כתוביות. הרץ: brew install ffmpeg-full")
    if edit.get("captions") and segs_file.exists() and has_ass:
        segs = json.loads(segs_file.read_text(encoding="utf-8"))
        cut_ranges = [(float(c["start"]), float(c["end"])) for c in edit.get("cuts", [])]
        segs = [sg for sg in segs if not any(a <= sg["start"] + 0.05 and b >= sg["end"] - 0.05 for a, b in cut_ranges)]
        write_srt(segs, s / "transcript.srt")
        fs, mv = (17, 40) if layout == "split" else (22, 20)
        style = CAPTION_STYLES.get(edit.get("caption_style"), CAPTION_STYLES["graffiti"]).format(fs=fs, mv=mv)
        fc.append(f"[{vlabel}]subtitles=transcript.srt:force_style='{style}'[vout]")
    else:
        fc.append(f"[{vlabel}]null[vout]")

    body = s / "_body.mp4"
    vc = video_codec_args()
    ff(*inputs, "-filter_complex", ";".join(fc), "-map", "[vout]", "-map", f"{a_idx}:a",
       *vc, "-c:a", "aac", "-b:a", "256k", "-ar", "48000", "-ac", "2", "-t", f"{dur:.3f}", body, cwd=s)

    keep = keep_ranges(dur, edit, audio)
    whole = len(keep) == 1 and keep[0][0] < 0.05 and keep[0][1] > dur - 0.05
    if keep and not whole:
        log(f"חותך: נשארים {len(keep)} קטעים, {sum(b - a for a, b in keep):.1f} שניות מתוך {dur:.1f}")
        parts = [f"[0:v]trim={a:.3f}:{b:.3f},setpts=PTS-STARTPTS[v{i}];[0:a]atrim={a:.3f}:{b:.3f},asetpts=PTS-STARTPTS[a{i}]"
                 for i, (a, b) in enumerate(keep)]
        cat = "".join(f"[v{i}][a{i}]" for i in range(len(keep)))
        script = s / "_cut.txt"
        script.write_text(";".join(parts) + f";{cat}concat=n={len(keep)}:v=1:a=1[v][a]")
        cut = s / "_cut.mp4"
        ff("-i", body, *filter_script_args(script), "-map", "[v]", "-map", "[a]",
           *vc, "-c:a", "aac", "-b:a", "256k", cut)
        body.unlink()
        script.unlink()
        cut.rename(body)

    pieces = []
    for key in ("intro", "outro"):
        p = edit.get(key)
        if p and Path(p).exists():
            norm = s / f"_{key}.mp4"
            ff("-i", p, "-vf", f"scale={W}:{H}:force_original_aspect_ratio=decrease,pad={W}:{H}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30",
               "-af", "aresample=48000", "-ac", "2", *vc, "-c:a", "aac", "-b:a", "256k", norm)
            pieces.append((key, norm))
    final = s / "final.mp4"
    if pieces:
        order = [p for k, p in pieces if k == "intro"] + [body] + [p for k, p in pieces if k == "outro"]
        ins = []
        for p in order:
            ins += ["-i", p]
        cat = "".join(f"[{i}:v][{i}:a]" for i in range(len(order)))
        ff(*ins, "-filter_complex", f"{cat}concat=n={len(order)}:v=1:a=1[v][a]", "-map", "[v]", "-map", "[a]",
           *vc, "-c:a", "aac", "-b:a", "256k", "-movflags", "+faststart", final)
        for _, p in pieces:
            p.unlink(missing_ok=True)
        body.unlink()
    else:
        ff("-i", body, "-c", "copy", "-movflags", "+faststart", final)
        body.unlink()
    for tmp in ("_mask.png", "_ring.png"):
        (s / tmp).unlink(missing_ok=True)
    log(f"OUTPUT {final}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["prepare", "enhance", "transcribe", "autocut", "claude", "render", "all"])
    ap.add_argument("session")
    ap.add_argument("--layout", choices=["loom", "podcast", "split"])
    ap.add_argument("--lang", choices=["he", "en"])
    ap.add_argument("--instruction", default="")
    ap.add_argument("--auto", action="store_true")
    a = ap.parse_args()
    s = Path(a.session).expanduser().resolve()
    edit = load_edit(s)
    if a.layout:
        edit["layout"] = a.layout
    if a.lang:
        edit["lang"] = a.lang

    if a.cmd in ("prepare", "all") or (s / "screen_001.mov").exists() or (s / "mic_001.wav").exists():
        prepare(s)
        edit = load_edit(s)
    if a.cmd == "enhance" or (a.cmd == "all" and edit.get("enhance")):
        enhance(s)
    if a.cmd == "transcribe" or (a.cmd == "all" and edit.get("captions", True) and not (s / "segments.json").exists()):
        transcribe(s, edit["lang"])
        edit = load_edit(s)
        apply_auto_cuts(s, edit)
    if a.cmd == "autocut" or (a.cmd == "all" and (s / "segments.json").exists()):
        apply_auto_cuts(s, load_edit(s))
    if a.cmd == "claude":
        claude_edit(s, load_edit(s), a.instruction, auto=a.auto or not a.instruction.strip())
    if a.cmd == "all" and edit.get("claude_auto") and (s / "segments.json").exists():
        claude_edit(s, load_edit(s), "", auto=True)
    if a.cmd in ("render", "all"):
        render(s, load_edit(s))

if __name__ == "__main__":
    main()
