"""Integration tests on synthetic media: every post-recording stage that can run offline.

Not run here (needs large downloads or accounts): the real whisper.cpp models (a fake whisper-cli
stands in for it) and the AI provider CLIs (fake scripts stand in for them in tests/smoke.sh).
"""
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

import _support as S
from _support import engine as e

ROOT = None
ODD_NAME = "יוני's rec \"q\" $HOME `x` & (1); עברית" if os.name != "nt" else "יוני's rec (1) עברית"
SESSIONS = {}
RESULTS = {}
CLIP = {"id": "social_1", "kind": "social", "start": 0.5, "end": 7.5, "title": "כותרת", "hook": "מה למדנו? 🚀",
        "reason": "r", "layout": "podcast", "caption_style": "graffiti", "score": 90, "output_file": None}
BASE = dict(captions=False, enhance=False, remove_silence=False, cuts=[], trim_start=0.0, trim_end=None,
            include_system_audio=False, sfx_enabled=False, music_bed=False)


def render(session, **changes):
    S.write_edit(session, **changes)
    result = S.run_engine("render", session)
    if result.returncode:
        raise AssertionError(f"render failed:\n{result.stdout}\n{result.stderr}")
    return Path(session) / "final.mp4"


def job_dir(name, base):
    # every session lives under a path with spaces, quotes, shell characters and Hebrew
    d = ROOT / ODD_NAME / name
    shutil.copytree(SESSIONS[base], d)
    return d


def job_sync():
    d = job_dir("sync", "both_cam")
    return {"session": d, "final": render(d, **{**BASE, "layout": "podcast", "remove_silence": True})}


def job_cuts():
    d = job_dir("cuts", "both_cam")
    changes = {**BASE, "layout": "podcast", "trim_start": 1.0, "trim_end": 7.0,
               "cuts": [{"start": 3.0, "end": 4.0, "accepted": True}, {"start": 6.0, "end": 6.5, "accepted": False}]}
    first = render(d, **changes)
    d1 = float(S.probe(first)["format"]["duration"])
    listing = sorted(p.name for p in d.iterdir())
    second = render(d, **changes)
    return {"session": d, "final": second, "d1": d1, "listing": listing}


def job_captions():
    d = job_dir("captions", "both_cam")
    S.write_segments(d)
    return {"session": d, "final": render(d, **{**BASE, "layout": "podcast", "captions": True,
                                                 "caption_style": "graffiti", "remove_silence": True})}


def job_layout(layout):
    def run():
        d = job_dir(f"layout_{layout}", "both")
        S.write_segments(d)
        anim = [{"id": "a", "type": "callout", "start": 0.5, "duration": 1.0, "title": "כותרת",
                 "subtitle": "StudioRec", "position": "tr", "accent": "#ff5533"}]
        return {"session": d, "final": render(d, **{**BASE, "layout": layout, "captions": True,
                                                    "remove_silence": True, "sfx_enabled": True, "animations": anim})}
    return run


def job_screen_only():
    d = job_dir("screen_only", "screen")
    return {"session": d, "final": render(d, **{**BASE, "layout": "screen"})}


def job_camera_only():
    d = job_dir("camera_only", "cam")
    return {"session": d, "final": render(d, **{**BASE, "layout": "loom"})}


def job_overlays():
    d = job_dir("overlays", "both")
    logo, intro = d / "logo.png", d / "intro.mp4"
    S.ffmpeg("-f", "lavfi", "-i", "color=c=red:s=80x32:d=1", "-frames:v", "1", logo)
    S.ffmpeg("-f", "lavfi", "-i", "testsrc=s=640x360:r=25:d=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", intro)
    return {"session": d, "final": render(d, **{**BASE, "layout": "studio", "trim_end": 2.0, "logo": str(logo),
                                                "intro": str(intro), "fps": 60})}


def job_clip():
    d = job_dir("clip", "both_cam")
    S.write_segments(d)
    S.write_edit(d, **{**BASE, "layout": "podcast", "sfx_enabled": True, "cuts": [{"start": 2.1, "end": 4.9, "accepted": True}],
                       "clips": [dict(CLIP)]})
    result = S.run_engine("render_clips", d, "--clip-id", "social_1")
    if result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    return {"session": d, "final": d / "clips" / "social_1.mp4"}


def job_enhance():
    d = job_dir("enhance", "both")
    result = S.run_engine("enhance", d)
    if result.returncode:
        raise AssertionError(result.stdout + result.stderr)
    return {"session": d}


def job_mp3():
    d = job_dir("mp3", "both_cam")
    S.write_edit(d, **{**BASE, "remove_silence": True})
    out = {"session": d}
    for name, extra in (("stereo", []), ("mono", ["--mono"])):
        r = S.run_engine("export_audio", d, "--title", "פרק 1: StudioRec", *extra)
        if r.returncode:
            raise AssertionError(r.stdout + r.stderr)
        out[name] = d / f"{name}.mp3"
        shutil.copy(d / "podcast.mp3", out[name])
    return out


JOBS = {"mp3": job_mp3, "sync": job_sync, "cuts": job_cuts, "captions": job_captions, "loom": job_layout("loom"),
        "split": job_layout("split"), "screen_only": job_screen_only, "camera_only": job_camera_only,
        "overlays": job_overlays, "clip": job_clip, "enhance": job_enhance}


def setUpModule():
    global ROOT
    if not (S.HAVE_FFMPEG and S.HAVE_PIL):
        return
    ROOT = S.tmpdir("studiorec-media-")
    SESSIONS["both"] = S.make_session(ROOT / "src_both")
    SESSIONS["both_cam"] = S.make_session(ROOT / "src_cam_mic", with_screen=False)   # camera + mic: sync probe
    SESSIONS["cam"] = SESSIONS["both_cam"]
    SESSIONS["screen"] = S.make_session(ROOT / "src_screen", with_camera=False)
    # The renders are independent processes; run them side by side to keep the suite fast.
    def run(name):
        try:
            RESULTS[name] = JOBS[name]()
        except BaseException as exc:  # reported by the test that needs it
            RESULTS[name] = exc
    with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 2)) as pool:
        list(pool.map(run, JOBS))


def tearDownModule():
    if ROOT:
        shutil.rmtree(ROOT, ignore_errors=True)


def result(name):
    value = RESULTS[name]
    if isinstance(value, BaseException):
        raise AssertionError(f"job {name!r} failed: {value}")
    return value


def first_index(frames, predicate):
    return next((i for i, f in enumerate(frames) if predicate(f)), None)


def onset(samples, rate=8000, threshold=0.05, after=0.0):
    for i in range(int(after * rate), len(samples)):
        if abs(samples[i]) > threshold:
            return i / rate
    return None


@S.NEEDS_MEDIA
class FinalExport(unittest.TestCase):
    def check_container(self, path, width, height, expected_duration, fps="30/1"):
        """Spotify / YouTube upload profile."""
        info = S.probe(path)
        kinds = [s["codec_type"] for s in info["streams"]]
        self.assertEqual(sorted(kinds), ["audio", "video"], "exactly one video and one audio stream")
        video, audio, fmt = S.streams(path)
        self.assertEqual((video["codec_name"], video["profile"], video["pix_fmt"]), ("h264", "High", "yuv420p"))
        self.assertEqual((video["width"], video["height"]), (width, height))
        self.assertEqual((video["width"] % 2, video["height"] % 2), (0, 0))
        self.assertEqual((video["r_frame_rate"], video["avg_frame_rate"]), (fps, fps), "constant frame rate")
        self.assertEqual((video["color_space"], video["color_primaries"], video["color_transfer"], video["color_range"]),
                         ("bt709", "bt709", "bt709", "tv"))
        self.assertEqual(video.get("field_order", "progressive"), "progressive")
        self.assertEqual((audio["codec_name"], audio["profile"], audio["sample_rate"], audio["channels"]),
                         ("aac", "LC", "48000", 2))
        self.assertGreaterEqual(int(audio["bit_rate"]), 120_000)  # 320k requested; AAC spends less on synthetic tones
        rate = int(fps.split("/")[0])
        cap = e.recommended_mbps(width, height, rate) * 1.5e6
        self.assertLessEqual(int(fmt["bit_rate"]), cap * 1.1)
        self.assertAlmostEqual(float(fmt["duration"]), expected_duration, delta=0.15)
        frame = 1 / rate
        self.assertLessEqual(abs(float(video["duration"]) - float(audio["duration"])), frame + 0.001, "A/V length")
        self.assertLessEqual(max(float(video["start_time"]), float(audio["start_time"])), 0.04, "stream start")
        self.assertLessEqual(abs(float(video["start_time"]) - float(audio["start_time"])), 0.04)
        self.assertTrue(S.has_faststart(path), "moov atom must precede mdat (+faststart)")
        keys = S.keyframe_times(path)
        gaps = [b - a for a, b in zip(keys, keys[1:])]
        self.assertTrue(not gaps or max(gaps) <= 2.05, f"keyframe gap {max(gaps) if gaps else 0}")
        self.assertGreaterEqual(video.get("has_b_frames", 0), 2)
        lufs, peak = S.loudness_and_peak(path)
        self.assertAlmostEqual(lufs, -14.0, delta=1.0)
        self.assertLessEqual(peak, -1.0)
        return video, audio

    def test_silence_removal_keeps_audio_and_video_in_sync_across_the_cut(self):
        out = result("sync")
        self.check_container(out["final"], 1920, 1080, 5.6)  # 8s - (2.3s..4.7s)
        # the camera turns bright and the voice resumes at the same source instant (5.0s)
        frames = S.raw_gray_frames(out["final"], 0, 170)
        flash = first_index(frames, lambda f: sum(f) / len(f) > 150) / 30
        tone = onset(S.audio_samples(out["final"]), after=2.2)
        self.assertAlmostEqual(flash, 2.6, delta=0.1)
        self.assertAlmostEqual(tone, 2.6, delta=0.1)
        self.assertLess(abs(flash - tone), 0.05, f"video flash {flash:.3f}s vs audio onset {tone:.3f}s")
        self.assertEqual([p.name for p in out["session"].glob(".render-*")], [])
        self.assertIn("'", str(out["session"]), "this session path is deliberately hostile")

    def test_manual_cuts_and_trim_are_applied_and_rerendering_is_idempotent(self):
        out = result("cuts")
        d2 = float(S.probe(out["final"])["format"]["duration"])
        self.assertAlmostEqual(out["d1"], 5.0, delta=0.12)
        self.assertAlmostEqual(out["d1"], d2, delta=0.02)
        self.assertEqual(out["listing"], sorted(p.name for p in out["session"].iterdir()))
        self.assertTrue(S.has_faststart(out["final"]))

    def test_burned_in_hebrew_english_captions_appear_only_while_spoken(self):
        final = result("captions")["final"]
        width, height = 320, 180
        def region(t, top):
            frame = S.raw_gray_frames(final, t, 1, width, height)[0]
            return frame[:int(height * .4) * width] if top else frame[int(height * .6) * width:]
        spoken, quiet = 1.0, 2.0   # 0.2-1.8s is captioned, 1.8-2.3s is not
        n = len(region(spoken, False))
        diff = sum(abs(a - b) for a, b in zip(region(spoken, False), region(quiet, False))) / n
        self.assertGreater(diff, 8, "caption box not visible while speaking")
        self.assertEqual(region(spoken, True), region(quiet, True), "captions leaked outside the bottom area")
        # second caption (English + Hebrew + brackets) lands after the cut: source 5.2-7.5 -> output 2.8-5.1
        diff2 = sum(abs(a - b) for a, b in zip(region(3.5, False), region(quiet, False))) / n
        self.assertGreater(diff2, 8)

    def test_layouts_export_with_both_cameras_and_animations(self):
        self.check_container(result("loom")["final"], 1920, 1080, 5.6)
        self.check_container(result("split")["final"], 1080, 1920, 5.6)

    def test_screen_only_and_camera_only_sessions(self):
        self.check_container(result("screen_only")["final"], 1920, 1080, 8.0)
        self.check_container(result("camera_only")["final"], 1920, 1080, 8.0)

    def test_logo_intro_without_audio_and_60fps(self):
        self.check_container(result("overlays")["final"], 1920, 1080, 3.0, fps="60/1")  # 1s intro + 2s body


@S.NEEDS_MEDIA
class AudioExport(unittest.TestCase):
    def check(self, path, channels, kbps):
        _, audio, fmt = S.streams(path)
        self.assertEqual((audio["codec_name"], audio["sample_rate"], audio["channels"]), ("mp3", "44100", channels))
        self.assertAlmostEqual(int(audio["bit_rate"]), kbps * 1000, delta=2000)  # CBR
        self.assertAlmostEqual(float(fmt["duration"]), 5.6, delta=0.1)
        lufs, peak = S.loudness_and_peak(path)
        self.assertAlmostEqual(lufs, -14.0, delta=1.0)
        self.assertLessEqual(peak, -1.0)
        tags = {k.lower(): v for k, v in S.probe(path)["format"].get("tags", {}).items()}
        self.assertEqual(tags.get("title"), "פרק 1: StudioRec")

    def test_mp3_for_spotify_audio_podcasts(self):
        out = result("mp3")
        self.check(out["stereo"], 2, 192)
        self.check(out["mono"], 1, 128)
        self.assertEqual(list(out["session"].glob(".audio-*")), [])


@S.NEEDS_MEDIA
class Clips(unittest.TestCase):
    def test_portrait_clip_with_a_cut_stays_in_sync(self):
        out = result("clip")
        video, audio, fmt = S.streams(out["final"])
        FinalExport.check_container(self, out["final"], 1080, 1920, 4.2)  # 1.6s + 2.6s, full upload profile
        # flash (source 5.0s) and tone resume (source 5.0s) share one instant: 1.6 + 0.1 = 1.7s
        frames = S.raw_gray_frames(out["final"], 0, 130, 36, 64)
        flash = first_index(frames, lambda f: sum(f) / len(f) > 150) / 30
        tone = onset(S.audio_samples(out["final"]), after=1.58)
        self.assertAlmostEqual(flash, 1.7, delta=0.1)
        self.assertLess(abs(flash - tone), 0.05, f"flash {flash:.3f}s tone {tone:.3f}s")
        self.assertEqual(e.load_edit(out["session"])["clips"][0]["output_file"], "clips/social_1.mp4")
        self.assertEqual([p.name for p in out["session"].glob(".clip-*")], [])

    def test_unknown_clip_and_empty_selection_fail_with_messages(self):
        d = ROOT / "noclips"
        shutil.copytree(SESSIONS["both"], d)
        S.write_edit(d, clips=[])
        out = S.run_engine("render_clips", d)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("No clips selected", out.stderr)
        self.assertNotIn("Traceback", out.stderr)


@S.NEEDS_MEDIA
class Audio(unittest.TestCase):
    def test_enhance_produces_broadcast_wav_near_minus_16_lufs(self):
        session = result("enhance")["session"]
        _, audio, fmt = S.streams(session / "mic_clean.wav")
        self.assertEqual((audio["codec_name"], audio["sample_rate"], audio["channels"]), ("pcm_s24le", "48000", 1))
        self.assertAlmostEqual(float(fmt["duration"]), 8.0, delta=0.05)
        loudness = S.integrated_loudness(session / "mic_clean.wav")
        self.assertIsNotNone(loudness)
        self.assertTrue(-19.5 < loudness < -12.5, loudness)

    def test_enhance_falls_back_to_the_ffmpeg_chain_when_the_dsp_modules_are_missing(self):
        session = S.make_session(ROOT / "fallback", with_screen=False, with_camera=False)
        with mock.patch.dict(sys.modules, {"audio_mastering": None}):  # import raises ImportError
            e.enhance(session)
        _, audio, fmt = S.streams(session / "mic_clean.wav")
        self.assertEqual((audio["sample_rate"], audio["channels"]), ("48000", 1))
        self.assertAlmostEqual(float(fmt["duration"]), 8.0, delta=0.05)
        self.assertEqual([p.name for p in session.iterdir() if p.name.startswith("tmp")], [])

    def test_silence_detection_finds_the_gap(self):
        silences = e.find_silences(SESSIONS["both"] / "mic.wav", min_len=1.0)
        self.assertEqual(len(silences), 1)
        self.assertAlmostEqual(silences[0][0], 2.0, delta=0.05)
        self.assertAlmostEqual(silences[0][1], 5.0, delta=0.05)

    def test_silence_that_runs_to_the_end_is_reported(self):
        wav = ROOT / "tail.wav"
        S.ffmpeg("-f", "lavfi", "-i", "sine=f=440:d=1", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono:d=3",
                 "-filter_complex", "[0][1]concat=n=2:v=0:a=1", wav)
        (start, end), = e.find_silences(wav)
        self.assertAlmostEqual(start, 1.0, delta=0.05)
        self.assertAlmostEqual(end, 4.0, delta=0.05)


@S.NEEDS_MEDIA
class PrepareAndTranscribe(unittest.TestCase):
    def test_prepare_repairs_a_wav_cut_short_by_a_crash(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            d = Path(directory)
            wav = d / "mic_001.wav"
            samples = bytes(range(1, 241)) * 600   # 1 s of 48 kHz 24-bit mono
            header = (b"RIFF\xf8\x0f\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00" + (48000).to_bytes(4, "little")
                      + (144000).to_bytes(4, "little") + b"\x03\x00\x18\x00data\x00\x00\x00\x00")
            wav.write_bytes(header + samples)
            e.prepare(d)
            data = (d / "mic.wav").read_bytes()
            at = data.index(b"data")
            self.assertEqual(int.from_bytes(data[at + 4:at + 8], "little"), len(samples))
            self.assertEqual(data[at + 8:at + 8 + len(samples)], samples)
            e.repair_wav(d / "mic.wav")
            self.assertEqual((d / "mic.wav").read_bytes(), data, "a healthy file must not be touched")

    def test_prepare_joins_parts_trims_leading_silence_and_is_idempotent(self):
        session = ROOT / "parts"
        session.mkdir()
        for n, (dur, delay) in enumerate(((2.5, 0.8), (2.5, 0.0)), 1):
            S.ffmpeg("-f", "lavfi", "-i", f"sine=f=320:r=48000:d={dur - delay}", "-af", f"adelay={int(delay * 1000)}",
                     "-c:a", "pcm_s24le", session / f"mic_00{n}.wav")
            S.ffmpeg("-f", "lavfi", "-i", f"testsrc2=s=320x180:r=30:d={dur}", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                     session / f"camera_00{n}.mov")
        self.assertEqual(S.run_engine("prepare", session).returncode, 0)
        _, _, fmt = S.streams(session / "mic.wav")
        self.assertAlmostEqual(float(fmt["duration"]), 5.0, delta=0.05)
        _, _, fmt = S.streams(session / "camera.mov")
        self.assertAlmostEqual(float(fmt["duration"]), 5.0, delta=0.1)
        edit = json.loads((session / "edit.json").read_text())
        self.assertTrue(0.4 < edit["trim_start"] < 0.7, edit["trim_start"])
        before = (session / "edit.json").read_bytes()
        self.assertEqual(S.run_engine("prepare", session).returncode, 0)
        self.assertEqual((session / "edit.json").read_bytes(), before)

    def test_prepare_keeps_tracks_in_sync_after_a_capture_failure(self):
        """Part 1: the screen died a second early. Part 2: the camera is missing and the sound is short."""
        session = ROOT / "recovered"
        session.mkdir()
        video = ["-c:v", "libx264", "-pix_fmt", "yuv420p"]
        for name, length in (("screen_001", 2), ("camera_001", 3), ("screen_002", 2), ("screen_003", 2), ("camera_003", 2)):
            S.ffmpeg("-f", "lavfi", "-i", f"testsrc2=s=320x180:r=30:d={length}", *video, session / f"{name}.mov")
        for name, length in (("mic_001", 3), ("mic_002", 1), ("mic_003", 2)):
            S.ffmpeg("-f", "lavfi", "-i", f"sine=f=320:r=48000:d={length}", "-c:a", "pcm_s24le", session / f"{name}.wav")
        result = S.run_engine("prepare", session)
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in ("mic.wav", "screen.mov", "camera.mov"):
            _, _, fmt = S.streams(session / name)
            self.assertAlmostEqual(float(fmt["duration"]), 7.0, delta=0.1, msg=name)

    def fake_whisper(self, directory, fail=False):
        script = directory / "whisper-cli"
        payload = {"transcription": [{"text": " שלום StudioRec 2026 ", "offsets": {"from": 200, "to": 1800}},
                                     {"text": " ", "offsets": {"from": 1800, "to": 1900}},
                                     {"text": " Hello עולם (world) ", "offsets": {"from": 5200, "to": 7500}}]}
        script.write_text("#!/usr/bin/env python3\nimport sys, json\n"
                          "a = sys.argv\nassert '-f' in a and a[a.index('-f') + 1].endswith('_16k.wav')\n"
                          + ("sys.exit(2)\n" if fail else
                             f"open(a[a.index('-of') + 1] + '.json', 'w', encoding='utf-8').write(json.dumps({payload!r}))\n"))
        script.chmod(script.stat().st_mode | stat.S_IEXEC)
        return script

    def test_transcribe_writes_segments_and_srt_and_cleans_up(self):
        session = S.make_session(ROOT / "tr", with_screen=False, with_camera=False)
        tools = ROOT / "tools"
        tools.mkdir(exist_ok=True)
        cli = self.fake_whisper(tools)
        model = ROOT / "model.bin"
        model.write_bytes(b"x")
        with mock.patch.object(e, "MODELS", {"he": model, "en": model}), \
                mock.patch.object(e.shutil, "which", side_effect=lambda n: str(cli) if n == "whisper-cli" else shutil.which(n)):
            e.transcribe(session, "he")
        segs = json.loads((session / "segments.json").read_text(encoding="utf-8"))
        self.assertEqual([s["text"] for s in segs], ["שלום StudioRec 2026", "Hello עולם (world)"])
        self.assertEqual((segs[1]["start"], segs[1]["end"]), (5.2, 7.5))
        self.assertIn("00:00:05,200 --> 00:00:07,500", (session / "transcript.srt").read_text(encoding="utf-8"))
        self.assertFalse((session / "_16k.wav").exists())

    def test_failed_transcription_leaves_no_temp_audio_and_never_reuses_a_stale_result(self):
        session = S.make_session(ROOT / "tr_fail", with_screen=False, with_camera=False)
        (session / "transcript.json").write_text('{"transcription":[{"text":"stale","offsets":{"from":0,"to":1}}]}')
        tools = ROOT / "tools_fail"
        tools.mkdir(exist_ok=True)
        cli = self.fake_whisper(tools, fail=True)
        model = ROOT / "model.bin"
        model.write_bytes(b"x")
        with mock.patch.object(e, "MODELS", {"he": model, "en": model}), \
                mock.patch.object(e.shutil, "which", side_effect=lambda n: str(cli) if n == "whisper-cli" else shutil.which(n)):
            with self.assertRaises(SystemExit) as ctx:
                e.transcribe(session, "en")
        self.assertIn("exit 2", str(ctx.exception))
        self.assertFalse((session / "_16k.wav").exists())
        self.assertFalse((session / "transcript.json").exists())
        self.assertFalse((session / "segments.json").exists())

    def test_missing_whisper_or_model_is_a_clear_error(self):
        session = S.make_session(ROOT / "tr_missing", with_screen=False, with_camera=False)
        with mock.patch.object(e.shutil, "which", return_value=None):
            with self.assertRaises(SystemExit) as ctx:
                e.transcribe(session, "he")
        self.assertIn("whisper-cli", str(ctx.exception))
        with mock.patch.object(e, "MODELS", {"he": ROOT / "nope.bin", "en": ROOT / "nope.bin"}), \
                mock.patch.object(e.shutil, "which", return_value="/bin/echo"):
            with self.assertRaises(SystemExit) as ctx:
                e.transcribe(session, "he")
        self.assertIn("nope.bin", str(ctx.exception))
        self.assertFalse((session / "_16k.wav").exists())


@S.NEEDS_MEDIA
class FailureModes(unittest.TestCase):
    def failing(self, *args, **kwargs):
        result = S.run_engine(*args, **kwargs)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("Traceback", result.stderr, "users must get a message, not a stack trace")
        return result.stderr

    def session_with(self, name, mic_bytes=None):
        d = ROOT / name
        d.mkdir()
        shutil.copy(SESSIONS["screen"] / "screen.mov", d / "screen.mov")
        if mic_bytes is not None:
            (d / "mic.wav").write_bytes(mic_bytes)
        return d

    def test_corrupt_empty_and_zero_length_audio(self):
        garbage = bytes(range(256)) * 20
        for name, data in (("corrupt", garbage), ("empty", b"")):
            for command in ("prepare", "enhance", "render"):
                with self.subTest(case=name, command=command):
                    d = self.session_with(f"{name}_{command}", data)
                    self.assertIn("mic.wav", self.failing(command, d))
        zero = ROOT / "zero"
        zero.mkdir()
        shutil.copy(SESSIONS["screen"] / "screen.mov", zero / "screen.mov")
        S.ffmpeg("-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono", "-t", "0", "-c:a", "pcm_s24le", zero / "mic.wav")
        self.assertIn("mic.wav", self.failing("prepare", zero))

    def test_missing_session_folder_and_missing_recordings(self):
        self.assertIn("not found", self.failing("render", ROOT / "does-not-exist"))
        bare = ROOT / "bare"
        bare.mkdir()
        S.write_edit(bare)
        self.assertIn("mic.wav", self.failing("render", bare))
        only_mic = ROOT / "only_mic"
        only_mic.mkdir()
        shutil.copy(SESSIONS["both"] / "mic.wav", only_mic / "mic.wav")
        S.write_edit(only_mic)
        self.assertIn("recording", self.failing("render", only_mic))

    def test_corrupt_edit_or_segments_json(self):
        d = ROOT / "badjson"
        shutil.copytree(SESSIONS["both"], d)
        (d / "edit.json").write_text("{nope")
        self.assertIn("edit.json", self.failing("render", d))
        (d / "edit.json").unlink()
        S.write_edit(d)
        (d / "segments.json").write_text("{not json")
        self.assertIn("segments.json", self.failing("render", d))

    def test_everything_cut_away_is_reported_not_rendered(self):
        d = ROOT / "allcut"
        shutil.copytree(SESSIONS["both"], d)
        S.write_edit(d, cuts=[{"start": 0, "end": 99, "accepted": True}], enhance=False, remove_silence=False)
        self.assertIn("No footage remains", self.failing("render", d))
        self.assertFalse((d / "final.mp4").exists())
        self.assertEqual(list(d.glob(".render-*")), [])

    def test_unreadable_video_is_reported_with_ffmpegs_reason(self):
        d = ROOT / "badvideo"
        shutil.copytree(SESSIONS["both"], d)
        (d / "screen.mov").write_bytes(b"this is not a video" * 100)
        S.write_edit(d, **BASE)
        err = self.failing("render", d)
        self.assertIn("ffmpeg failed", err)
        self.assertEqual(list(d.glob(".render-*")), [])
        self.assertFalse((d / "final.mp4").exists())

    def test_a_second_engine_on_the_same_session_is_refused(self):
        d = ROOT / "locked"
        shutil.copytree(SESSIONS["both"], d)
        with e.session_lock(d):
            self.assertIn("already running", self.failing("render", d))
        result = S.run_engine("autocut", d)  # released again
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_ffmpeg_is_reported(self):
        d = ROOT / "noffmpeg"
        shutil.copytree(SESSIONS["both"], d)
        with mock.patch.object(e, "FFMPEG", "/nonexistent/ffmpeg"):
            with self.assertRaises(SystemExit):
                e.need_ffmpeg("render")

    @S.POSIX
    def test_disk_full_while_writing_is_explained(self):
        import errno
        d = ROOT / "enospc"
        shutil.copytree(SESSIONS["both"], d)
        with mock.patch.object(sys, "argv", ["engine", "render", str(d)]), \
                mock.patch.object(e, "run_command", side_effect=OSError(errno.ENOSPC, "No space left on device")):
            with self.assertRaises(SystemExit) as ctx:
                e.main()
        self.assertIn("Disk is full", str(ctx.exception))

    @S.POSIX
    def test_cancel_kills_ffmpeg_and_removes_work_files(self):
        d = ROOT / "cancel"
        d.mkdir()
        S.ffmpeg("-f", "lavfi", "-i", "testsrc2=s=1280x720:r=60:d=90", "-f", "lavfi", "-i", "sine=f=500:r=48000:d=90",
                 "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-c:a", "aac", d / "screen.mov")
        S.ffmpeg("-f", "lavfi", "-i", "sine=f=440:r=48000:d=90", "-ac", "1", "-c:a", "pcm_s24le", d / "mic.wav")
        S.write_edit(d, layout="screen", fps=60, captions=False, enhance=False, remove_silence=False,
                     screen_padding=0.05, stage_theme="ocean")
        d = d.resolve()  # the engine reports the resolved path (/private/var on macOS)
        proc = subprocess.Popen([sys.executable, "-I", str(S.ENGINE), "render", str(d)], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
        def children():
            out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
            return [line for line in out.splitlines() if str(d) in line and "ffmpeg" in line and "libx264" in line and "-I" not in line.split()[1:2]]
        deadline = time.time() + 30
        while time.time() < deadline and not (children() and list(d.glob(".render-*"))):
            if proc.poll() is not None:
                self.fail("render finished before it could be cancelled: " + proc.stdout.read() + proc.stderr.read())
            time.sleep(0.2)
        self.assertTrue(children(), "ffmpeg never started")
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            proc.kill()
            self.fail("engine ignored SIGTERM")
        self.assertNotEqual(proc.returncode, 0)
        time.sleep(0.5)
        self.assertEqual(children(), [], "orphaned ffmpeg left running after cancel")
        self.assertEqual(list(d.glob(".render-*")), [], "work folder left behind after cancel")
        self.assertFalse((d / "final.mp4").exists(), "a half-written final.mp4 must never appear")


if __name__ == "__main__":
    unittest.main()
