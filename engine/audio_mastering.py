#!/usr/bin/env python3
"""StudioRec Broadcast Audio Mastering, Procedural SFX Pack & Smart Tutorial Zoom Focus.

Uses the strongest local studio audio stack available:
  1. Neural/spectral denoise: DeepFilterNet (if installed) -> noisereduce adaptive studio mode -> FFmpeg afftdn
  2. Spotify Pedalboard C++ broadcast vocal chain (HPF, surgical EQ, optical-style vocal compression,
     noise gate, gentle room polish, true-peak limiter) + FFmpeg de-esser & 2-pass EBU R128 loudnorm (-16 LUFS)
  3. Procedural 48kHz stereo broadcast SFX pack (whoosh_in, whoosh_out, pop_callout, chapter_chime, hook_riser)
  4. Visual screen-change focus detector for Smart Auto-Zoom during software/tool tutorials.
"""
from __future__ import annotations

import json
import math
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

try:
    import numpy as np
except Exception:
    np = None

try:
    import soundfile as sf
except Exception:
    sf = None

try:
    import noisereduce as nr
except Exception:
    nr = None

try:
    from pedalboard import (
        Compressor,
        Gain,
        HighShelfFilter,
        HighpassFilter,
        Limiter,
        LowShelfFilter,
        NoiseGate,
        PeakFilter,
        Pedalboard,
    )
    HAS_PEDALBOARD = True
except Exception:
    HAS_PEDALBOARD = False

try:
    from PIL import Image
except Exception:
    Image = None


FALLBACK_FFMPEG_CHAIN = [
    "highpass=f=75",
    "equalizer=f=240:t=q:w=1.2:g=-2.5",
    "equalizer=f=3200:t=q:w=1.0:g=2.8",
    "equalizer=f=11000:t=h:w=0.7:g=2.0",
    "agate=threshold=0.012:ratio=1.8:attack=8:release=250:range=0.35",
    "deesser=i=0.45",
    "acompressor=threshold=-21dB:ratio=3.5:attack=8:release=150:makeup=3",
    "loudnorm=I=-16:TP=-1.5:LRA=8",
    "alimiter=limit=0.95",
]


def _run_ff(ffmpeg_bin: str, *args):
    subprocess.run([ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y", *[str(a) for a in args]], check=True)


def _measure_loudnorm(ffmpeg_bin: str, src: Path) -> dict | None:
    """First pass of EBU R128 two-pass loudness measurement for broadcast -16 LUFS."""
    cmd = [
        ffmpeg_bin, "-hide_banner", "-i", str(src),
        "-af", "loudnorm=I=-16:TP=-1.5:LRA=9:print_format=json",
        "-f", "null", "-",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    m = re.search(r"\{\s*\"input_i\".*?\}", res.stderr, re.S)
    if not m:
        return None
    try:
        data = json.loads(m.group(0))
        for k in ("input_i", "input_tp", "input_lra", "input_thresh", "target_offset"):
            v = float(data.get(k, "nan"))
            if not math.isfinite(v):
                return None
        return data
    except Exception:
        return None


def _spectral_denoise(audio: "np.ndarray", sr: int) -> "np.ndarray":
    """Adaptive studio spectral noise reduction preserving vocal warmth & transients."""
    if nr is None or np is None or audio.size < sr // 4:
        return audio
    try:
        # Gentle non-stationary + stationary hybrid studio denoise (prop_decrease=0.72 avoids robotic artifacts)
        cleaned = nr.reduce_noise(
            y=audio.astype(np.float32),
            sr=sr,
            stationary=False,
            prop_decrease=0.72,
            time_constant_s=1.5,
            freq_mask_smooth_hz=600,
            time_mask_smooth_ms=64,
        )
        return cleaned.astype(np.float32)
    except Exception:
        return audio


def _apply_pedalboard_chain(audio: "np.ndarray", sr: int) -> "np.ndarray":
    """Spotify Pedalboard C++ broadcast vocal mastering chain."""
    if not HAS_PEDALBOARD or np is None:
        return audio
    board = Pedalboard([
        HighpassFilter(cutoff_frequency_hz=78.0),                     # remove rumble/desk thumps
        NoiseGate(threshold_db=-44.0, ratio=2.2, attack_ms=6.0, release_ms=220.0),
        LowShelfFilter(cutoff_frequency_hz=115.0, gain_db=1.6, q=0.7),   # subtle podcast chest warmth
        PeakFilter(cutoff_frequency_hz=260.0, gain_db=-2.8, q=1.3),      # remove boxy room mud
        PeakFilter(cutoff_frequency_hz=3100.0, gain_db=2.6, q=1.1),      # crisp vocal intelligibility
        HighShelfFilter(cutoff_frequency_hz=10500.0, gain_db=1.8, q=0.7), # broadcast studio air
        Compressor(threshold_db=-22.0, ratio=3.2, attack_ms=8.0, release_ms=140.0),
        Gain(gain_db=3.5),
        Compressor(threshold_db=-14.0, ratio=2.0, attack_ms=15.0, release_ms=180.0), # gentle glue stage
        Limiter(threshold_db=-1.5, release_ms=60.0),
    ])
    processed = board(audio.astype(np.float32), sr)
    return processed.astype(np.float32)


def master_studio_voice(src: Path, dst: Path, ffmpeg_bin: str = "ffmpeg", log=print) -> str:
    """Enhance raw mic WAV into broadcast-grade studio voice (-16 LUFS, 48kHz 24-bit WAV).

    Returns a short description of which studio stack ran.
    """
    with tempfile.TemporaryDirectory(dir=src.parent) as td:
        tmp = Path(td)
        work = src
        stack_notes: list[str] = []

        # Step 1: DeepFilterNet (if installed)
        if shutil.which("deepFilter"):
            df_dir = tmp / "df"
            df_dir.mkdir(exist_ok=True)
            st = subprocess.run(["deepFilter", "-o", str(df_dir), str(src)])
            if st.returncode == 0:
                produced = next(df_dir.glob("*.wav"), None)
                if produced:
                    work = produced
                    stack_notes.append("DeepFilterNet")

        # Step 2: Python studio DSP (noisereduce + Spotify Pedalboard) when available
        used_pedalboard = False
        if sf is not None and np is not None and (HAS_PEDALBOARD or (not stack_notes and nr is not None)):
            wav48 = tmp / "in48.wav"
            _run_ff(ffmpeg_bin, "-i", work, "-ar", "48000", "-ac", "1", "-c:a", "pcm_f32le", wav48)
            samples, sr = sf.read(str(wav48), dtype="float32", always_2d=False)
            if samples.ndim > 1:
                samples = samples.mean(axis=1)
            peak = float(np.max(np.abs(samples))) if samples.size else 0.0
            if peak > 1e-5:
                if not stack_notes and nr is not None:
                    samples = _spectral_denoise(samples, sr)
                    stack_notes.append("NoiseReduce")
                if HAS_PEDALBOARD:
                    samples = _apply_pedalboard_chain(samples, sr)
                    used_pedalboard = True
                    stack_notes.append("Spotify Pedalboard")
                dsp_out = tmp / "dsp.wav"
                sf.write(str(dsp_out), samples, sr, subtype="PCM_24")
                work = dsp_out

        # Step 3: De-esser + Broadcast 2-pass EBU R128 loudness normalization (-16 LUFS)
        if used_pedalboard:
            deessed = tmp / "deessed.wav"
            _run_ff(ffmpeg_bin, "-i", work, "-af", "deesser=i=0.40", "-ar", "48000", "-ac", "1", "-c:a", "pcm_s24le", deessed)
            stats = _measure_loudnorm(ffmpeg_bin, deessed)
            if stats:
                ln = (
                    f"loudnorm=I=-16:TP=-1.5:LRA=9:measured_I={stats['input_i']}:"
                    f"measured_TP={stats['input_tp']}:measured_LRA={stats['input_lra']}:"
                    f"measured_thresh={stats['input_thresh']}:offset={stats['target_offset']}:linear=true,"
                    "alimiter=limit=0.95"
                )
                stack_notes.append("2-Pass EBU R128 (-16 LUFS)")
            else:
                ln = "loudnorm=I=-16:TP=-1.5:LRA=9,alimiter=limit=0.95"
            out_wav = tmp / "master.wav"
            _run_ff(ffmpeg_bin, "-i", deessed, "-af", ln, "-ar", "48000", "-ac", "1", "-c:a", "pcm_s24le", out_wav)
            out_wav.replace(dst)
        else:
            chain = list(FALLBACK_FFMPEG_CHAIN)
            if not stack_notes:
                chain.insert(0, "afftdn=nf=-25:tn=1")
                stack_notes.append("FFmpeg Studio Chain")
            out_wav = tmp / "master.wav"
            _run_ff(ffmpeg_bin, "-i", work, "-af", ",".join(chain), "-ar", "48000", "-ac", "1", "-c:a", "pcm_s24le", out_wav)
            out_wav.replace(dst)

    summary = " + ".join(stack_notes) or "Studio Chain"
    log(f"Studio audio mastered with: {summary}")
    return summary


# ---------------- Procedural Studio SFX Pack ----------------

def _write_stereo_wav(path: Path, left: "np.ndarray", right: "np.ndarray", sr: int = 48000):
    stereo = np.stack([left, right], axis=1).astype(np.float32)
    stereo = np.clip(stereo, -0.95, 0.95)
    sf.write(str(path), stereo, sr, subtype="PCM_16")


def _bandpass(sig: "np.ndarray", low: float, high: float, sr: int) -> "np.ndarray":
    try:
        from scipy.signal import butter, sosfilt
        sos = butter(3, [max(20.0, low), min(sr * 0.45, high)], btype="bandpass", fs=sr, output="sos")
        return sosfilt(sos, sig).astype(np.float32)
    except Exception:
        return sig.astype(np.float32)


def generate_sfx_pack(out_dir: Path, sr: int = 48000) -> dict[str, Path]:
    """Generate clean, subtle studio SFX WAV files procedurally (48kHz stereo)."""
    out_dir.mkdir(parents=True, exist_ok=True)
    if np is None or sf is None:
        return {}

    rng = np.random.default_rng(42)
    files: dict[str, Path] = {}

    # 1. Soft Air Whoosh In (0.34s) - for zoom-in / lower third entrance
    p_in = out_dir / "sfx_whoosh_in.wav"
    if not p_in.exists():
        n = int(sr * 0.34)
        t = np.linspace(0, 0.34, n, dtype=np.float32)
        noise = rng.standard_normal(n).astype(np.float32)
        env = np.maximum(0.0, np.sin(np.pi * (t / 0.34))) ** 1.7
        l_sig = _bandpass(noise, 320, 2400, sr) * env * 0.24
        r_sig = _bandpass(np.roll(noise, 18), 360, 2600, sr) * env * 0.24
        # subtle warm sub body
        sub = np.sin(2 * np.pi * (95 + 110 * (t / 0.34)) * t) * env * 0.08
        _write_stereo_wav(p_in, l_sig + sub, r_sig + sub, sr)
    files["whoosh_in"] = p_in

    # 2. Gentle Whoosh Out (0.28s) - for zoom-out
    p_out = out_dir / "sfx_whoosh_out.wav"
    if not p_out.exists():
        n = int(sr * 0.28)
        t = np.linspace(0, 0.28, n, dtype=np.float32)
        noise = rng.standard_normal(n).astype(np.float32)
        env = np.maximum(0.0, np.sin(np.pi * (t / 0.28))) ** 1.9
        l_sig = _bandpass(noise, 260, 1800, sr) * env * 0.18
        r_sig = _bandpass(np.roll(noise, -14), 280, 1900, sr) * env * 0.18
        sub = np.sin(2 * np.pi * (160 - 70 * (t / 0.28)) * t) * env * 0.06
        _write_stereo_wav(p_out, l_sig + sub, r_sig + sub, sr)
    files["whoosh_out"] = p_out

    # 3. Crisp Pop Callout (0.18s) - for callouts & pop badges
    p_pop = out_dir / "sfx_pop_callout.wav"
    if not p_pop.exists():
        n = int(sr * 0.18)
        t = np.linspace(0, 0.18, n, dtype=np.float32)
        env = np.exp(-t * 28.0) * np.minimum(1.0, t / 0.005)
        freq = 520.0 + 360.0 * np.exp(-t * 45.0)
        tone = (0.7 * np.sin(2 * np.pi * freq * t) + 0.3 * np.sin(2 * np.pi * freq * 2.0 * t)) * env * 0.26
        _write_stereo_wav(p_pop, tone, tone * 0.96, sr)
    files["pop_callout"] = p_pop

    # 4. Sleek Broadcast Chapter Chime (0.55s) - for chapter banners
    p_ch = out_dir / "sfx_chapter_chime.wav"
    if not p_ch.exists():
        n = int(sr * 0.55)
        t = np.linspace(0, 0.55, n, dtype=np.float32)
        e1 = np.exp(-t * 6.5) * np.minimum(1.0, t / 0.012)
        t2 = np.maximum(0.0, t - 0.09)
        e2 = np.where(t >= 0.09, np.exp(-t2 * 7.0) * np.minimum(1.0, t2 / 0.012), 0.0)
        s1 = np.sin(2 * np.pi * 523.25 * t) * e1 * 0.16   # C5
        s2 = np.sin(2 * np.pi * 659.25 * t2) * e2 * 0.14  # E5
        s3 = np.sin(2 * np.pi * 1046.5 * t2) * e2 * 0.05  # C6 air
        l_sig = s1 + s2 * 0.92 + s3
        r_sig = s1 * 0.92 + s2 + s3
        _write_stereo_wav(p_ch, l_sig, r_sig, sr)
    files["chapter_chime"] = p_ch

    # 5. Subtle Hook Riser (0.42s) - for Social & Story clip openings
    p_hook = out_dir / "sfx_hook_riser.wav"
    if not p_hook.exists():
        n = int(sr * 0.42)
        t = np.linspace(0, 0.42, n, dtype=np.float32)
        noise = rng.standard_normal(n).astype(np.float32)
        env = ((t / 0.42) ** 1.6) * np.exp(-np.maximum(0.0, t - 0.34) * 35.0)
        air = _bandpass(noise, 500, 4200, sr) * env * 0.20
        hit_t = np.maximum(0.0, t - 0.30)
        hit = np.where(t >= 0.30, np.sin(2 * np.pi * 140 * hit_t) * np.exp(-hit_t * 24.0) * 0.22, 0.0)
        _write_stereo_wav(p_hook, air + hit, np.roll(air, 12) + hit, sr)
    files["hook_riser"] = p_hook

    return files


def sfx_events_for_animations(animations: list[dict]) -> list[tuple[float, str, float]]:
    """Map animation list to (timestamp_sec, sfx_key, volume) tuples."""
    events: list[tuple[float, str, float]] = []
    for anim in animations or []:
        t = max(0.0, float(anim.get("start", 0.0)))
        dur = max(0.5, float(anim.get("duration", 3.0)))
        kind = str(anim.get("type", "callout"))
        if kind == "zoom":
            events.append((t, "whoosh_in", 0.42))
            events.append((max(t + 0.4, t + dur - 0.32), "whoosh_out", 0.34))
        elif kind == "chapter":
            events.append((t, "chapter_chime", 0.40))
        elif kind == "lower_third":
            events.append((t, "whoosh_in", 0.32))
        elif kind in ("callout", "emoji_pop"):
            events.append((t, "pop_callout", 0.38))
    events.sort(key=lambda item: item[0])
    return events


# ---------------- Smart Tutorial Zoom Focus Detector ----------------

def detect_zoom_focus(screen_video: Path, timestamp: float, ffmpeg_bin: str = "ffmpeg") -> tuple[float, float]:
    """Inspect screen frames around `timestamp` to find where UI/cursor activity happens.

    Returns normalized (zoom_x, zoom_y) clamped to [0.22, 0.78] so zoom-ins frame cleanly
    on the tool/button/slide area being demonstrated.
    """
    if not screen_video.exists() or Image is None or np is None:
        return 0.5, 0.5
    try:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            times = [max(0.0, timestamp - 0.8), max(0.0, timestamp), max(0.0, timestamp + 0.8)]
            frames = []
            for idx, ts in enumerate(times):
                out = tmp / f"f{idx}.png"
                subprocess.run(
                    [
                        ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y",
                        "-ss", f"{ts:.3f}", "-i", str(screen_video),
                        "-frames:v", "1", "-vf", "scale=320:180", str(out),
                    ],
                    capture_output=True,
                    timeout=10,
                )
                if out.exists():
                    arr = np.asarray(Image.open(out).convert("L"), dtype=np.float32)
                    frames.append(arr)
            if len(frames) < 2:
                return 0.5, 0.5
            diff = np.abs(frames[1] - frames[0])
            if len(frames) >= 3:
                diff = diff + np.abs(frames[2] - frames[1])
            # Ignore tiny compression noise
            thresh = max(12.0, float(np.percentile(diff, 92)))
            mask = np.where(diff >= thresh, diff, 0.0)
            total = float(mask.sum())
            if total < 200.0:
                return 0.5, 0.48
            h, w = mask.shape
            ys, xs = np.mgrid[0:h, 0:w]
            cx = float((mask * xs).sum() / total) / float(w)
            cy = float((mask * ys).sum() / total) / float(h)
            return round(min(max(cx, 0.22), 0.78), 3), round(min(max(cy, 0.22), 0.78), 3)
    except Exception:
        return 0.5, 0.5
