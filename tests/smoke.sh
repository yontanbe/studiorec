#!/usr/bin/env bash
# Run with an optional artifact directory. Each run gets its own recording.
set -euo pipefail
ENGINE="$(cd "$(dirname "$0")/../engine" && pwd)/studiorec_engine.py"
PY="$HOME/.studiorec/venv/bin/python3"
[[ -x "$PY" ]] || PY=python3
mkdir -p "${1:-${TMPDIR:-/tmp}}"
W="$(mktemp -d "${1:-${TMPDIR:-/tmp}}/studiorec-smoke.XXXXXX")"
if ! "$PY" -c 'from PIL import Image; Image.Resampling.LANCZOS' >/dev/null 2>&1; then
  "$PY" -m venv "$W/venv"
  PY="$W/venv/bin/python3"
  "$PY" -m pip install 'pillow>=9.1' python-bidi arabic-reshaper
fi
S="$W/session"
mkdir -p "$S" "$W/bin"
echo "Smoke artifacts $W"
export PATH="$W/bin:$PATH"
read_tool() { "$PY" -c 'import sys; sys.path.insert(0, sys.argv[1]); import studiorec_engine as e; print(getattr(e, sys.argv[2]))' "$(dirname "$ENGINE")" "$1"; }
FF="$(read_tool FFMPEG)"
PROBE="$(read_tool FFPROBE)"
q() { "$FF" -hide_banner -loglevel error -y "$@"; }
engine() { "$PY" "$ENGINE" "$1" "$S" "${@:2}"; }

for n in 001 002; do
  q -f lavfi -i 'testsrc2=s=640x360:r=30:d=2.5' -f lavfi -i 'sine=f=1700:r=48000:d=2.5' \
    -c:v libx264 -threads 2 -c:a pcm_s16le "$S/screen_$n.mov"
  q -f lavfi -i 'smptebars=s=320x180:r=30:d=2.5' -c:v libx264 -threads 2 "$S/camera_$n.mov"
done
q -f lavfi -i 'sine=f=320:r=48000:d=1.7' -af 'adelay=800' -c:a pcm_s24le "$S/mic_001.wav"
q -f lavfi -i 'sine=f=320:r=48000:d=1.8' -af 'apad=pad_dur=0.7' -c:a pcm_s24le "$S/mic_002.wav"
cat > "$S/session.json" <<'JSON'
{"initialLayout":"studio","initialTheme":"ocean","initialCamShape":"rounded","markers":[{"type":"cut_prev","time":3.1}],
 "sceneChanges":[{"layout":"podcast","time":1.3},{"layout":"screen","time":2.8},{"layout":"studio","time":3.3}]}
JSON
q -f lavfi -i 'color=c=red:s=80x32:d=1' -frames:v 1 "$W/logo.png"
engine prepare
"$PY" - "$S" "$PROBE" <<'PY'
import json, subprocess, sys
from pathlib import Path
s = Path(sys.argv[1])
edit = json.loads((s / "edit.json").read_text())
assert (edit["layout"], edit["cam_shape"], edit["stage_theme"]) == ("studio", "rounded", "ocean")
assert len(edit["scene_changes"]) == 3
assert .49 < edit["trim_start"] < .61 and 4.64 < edit["trim_end"] < 4.76, edit
for name in ("mic.wav", "screen.mov", "camera.mov"):
    probe = json.loads(subprocess.check_output([sys.argv[2], "-v","error","-show_streams","-show_format","-of","json",s/name]))
    assert abs(float(probe["format"]["duration"]) - 5) < .05
    if name == "screen.mov":
        assert any(t["codec_type"] == "audio" for t in probe["streams"])
PY

cat > "$S/segments.json" <<'JSON'
[{"start":0.8,"end":1.5,"text":"שלום StudioRec 2026"},
 {"start":1.5,"end":1.8,"text":"טעות"},
 {"start":1.8,"end":2.1,"text":"קלוד, מחק את זה"},
 {"start":2.6,"end":3.0,"text":"משפט לסימון"},
 {"start":3.4,"end":4.1,"text":"נקודות חשובות באנגלית ובעברית"},
 {"start":4.1,"end":4.3,"text":"אה"}]
JSON
engine autocut
"$PY" - "$S" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]) / "edit.json"
e = json.loads(p.read_text())
assert [(c["source"], c["start"], round(c["end"], 2)) for c in e["cuts"]] == [("voice",1.5,2.1),("marker",2.6,3.3)]
e["animations"] = [dict(id="manual",type="emoji_pop",start=1,duration=.45,title="★",position="tr",accent="#e79f22",
                         zoom_x=.5,zoom_y=.5,zoom_scale=1.18)]
p.write_text(json.dumps(e))
PY
cat > "$W/bin/ai-fixture" <<'PY'
#!/usr/bin/env python3
import json, sys
from pathlib import Path
name = Path(sys.argv[0]).name
args = sys.argv[1:]
if name == "claude":
    assert args[:5] == ["-p","--output-format","text","--tools",""] and "sonnet" in args
elif name == "codex":
    assert args[:-2] == ["exec","--skip-git-repo-check","--sandbox","read-only","--ephemeral","-o"] and args[-1] == "-"
elif name == "agy":
    assert args[:-1] == ["-p","--output-format","text","--disable-slash-commands"]
else:
    assert name == "gemini" and args[:-1] == ["-p"]
prompt = sys.stdin.read() if name in ("claude","codex") else args[-1]
assert "שלום StudioRec 2026" in prompt
if '"clips"' in prompt:
    director = '"chapters"' in prompt
    result = {"clips":[{"kind":"social","start":-1,"end":3.2,"score":101,"title":"פתיחה",
                        "reason":"פתיח חזק","hook":"כותרת" if director else "מה למדנו?"},
                       {"kind":"story","start":.8,"end":1.8,"score":97,"title":"Story בעברית"},
                       {"kind":"story","start":9,"end":7}]}
    if director:
        result.update(cuts=[dict(start=-1,end=.7,reason="טייק חוזר")],
                      chapters=[dict(start=0,title="פתיחה")],ai_summary="סיכום. עוד משפט.",
                      animations=[dict(type="chapter",start=0,duration=12,title="פתיחה")])
elif '"animations"' in prompt:
    result = {"animations":[{"type":kind,"start":t,"duration":.75,"position":pos,"title":title,"subtitle":"Studio 2026"}
              for kind,t,pos,title in [("lower_third",.55,"bl","יוני"),("callout",2.15,"tr","כלי AI בעברית"),
                                       ("chapter",3.35,"center","פרק שני"),("zoom",.95,"center","")]]}
else:
    result = {"remove":[5],"notes":"trim filler"}
reply = json.dumps(result, ensure_ascii=False)
if name == "codex":
    Path(args[-2]).write_text(reply)
else:
    print(reply)
PY
chmod +x "$W/bin/ai-fixture"
for cli in claude codex agy gemini; do ln -s ai-fixture "$W/bin/$cli"; done
engine claude --instruction 'הסר אה'
for provider in claude codex antigravity gemini; do
  engine ai_edit --provider "$provider" --auto
  engine ai_animate --provider "$provider"
done
engine enhance
"$PY" - "$S" "$W/logo.png" "$PROBE" <<'PY'
import json, subprocess, sys
from pathlib import Path
p = Path(sys.argv[1]) / "edit.json"
e = json.loads(p.read_text())
assert {"claude","voice","marker"} <= {c.get("source") for c in e["cuts"]}, e["cuts"]
assert len(e["animations"]) == 4, e["animations"]   # AI zooms are ignored on purpose
assert e["animations"][0]["id"] == "manual"
assert all(a["source"] == "ai" and a["id"] for a in e["animations"][1:])
info = json.loads(subprocess.check_output([sys.argv[3],"-v","error","-show_streams","-of","json",p.parent/"mic_clean.wav"]))["streams"][0]
assert (info["codec_name"], info["sample_rate"], info["bits_per_sample"]) == ("pcm_s24le","48000",24)
e.update(logo=sys.argv[2], logo_pos="tl", screen_padding=.035)
p.write_text(json.dumps(e))
PY

# Use a filter-list shim on one render so a libass-enabled machine exercises the Pillow path too.
cat > "$W/bin/ffmpeg-without-ass" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == "-hide_banner -filters" ]]; then
  "$REAL_FFMPEG" "$@" | awk '$2 != "subtitles"'
else
  exec "$REAL_FFMPEG" "$@"
fi
SH
chmod +x "$W/bin/ffmpeg-without-ass"
export REAL_FFMPEG="$(command -v "$FF")"
# Compare decoded subtitle pixels against the event boundaries on a black canvas.
"$PY" - "$ENGINE" "$REAL_FFMPEG" "$W/bin/ffmpeg-without-ass" "$W" <<'PY'
import subprocess, sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).parent))
import studiorec_engine as e
for i, binary in enumerate(sys.argv[2:4]):
    e.FFMPEG = binary
    work = Path(sys.argv[4]) / f"caption-check-{i}"
    work.mkdir()
    graph = e.VideoGraph(work, 30)
    src = graph.input("color=black:s=320x180:r=30:d=0.6", "-f", "lavfi")
    video = e.add_captions(graph, f"{src}:v", [{"start":.10, "end":.40, "text":"שלום StudioRec 12"}],
                           "box", 320, 180, .60)
    raw = subprocess.check_output([binary, "-v","error",*graph.inputs,"-filter_complex",";".join(graph.filters),
                                   "-map",f"[{video}]","-t","0.6","-pix_fmt","gray","-f","rawvideo","-"], cwd=work)
    n = 320*180
    visible = [max(raw[j:j+n]) > 120 for j in range(0, len(raw), n)]
    assert visible == [False]*3 + [True]*9 + [False]*6, (binary, visible)
PY
# Independent editing session preserves the original seven-layout regression fixtures.
MASTER_SESSION="$S"
S="$W/director"
mkdir -p "$S"
for f in screen.mov camera.mov mic.wav segments.json session.json; do ln "$MASTER_SESSION/$f" "$S/$f"; done
cp "$MASTER_SESSION/edit.json" "$S/edit.json"
engine ai_director --provider antigravity
"$PY" - "$S" "$ENGINE" <<'PY'
import json, sys
from pathlib import Path
s = Path(sys.argv[1])
sys.path.insert(0, str(Path(sys.argv[2]).parent))
import studiorec_engine as e
edit = e.load_edit(s)
cuts = [c for c in edit["cuts"] if c.get("source") == "ai-director"]
assert len(cuts) == 1 and cuts[0]["accepted"] and cuts[0]["reason"] == "טייק חוזר"
assert cuts[0]["start"] == 0 and edit["ai_summary"] == "סיכום. עוד משפט."
assert edit["chapters"] == [{"id":"chapter_1","start":0,"title":"פתיחה"}]
assert any(a.get("source") == "ai" and a["type"] == "chapter" for a in edit["animations"])
assert any(a["id"] == "manual" for a in edit["animations"])
expected = [f"{kind}_{n}" for kind in ("social","story") for n in (1,2,3)]
assert [c["id"] for c in edit["clips"]] == expected
for c in edit["clips"]:
    assert c["kind"] == c["id"].split("_")[0] and 0 <= c["start"] < c["end"] <= 5
    assert c["layout"] == "split" and c["caption_style"] == "graffiti" and c["output_file"] is None
    assert c["hook"] and c["reason"] and c["title"] and 1 <= c["score"] <= 100
cuts[0]["accepted"] = False
e.save_edit(s, edit)
(s.parent / "before-clips.json").write_text(json.dumps(edit))
keep = e.keep_ranges(5, dict(edit, trim_start=0, trim_end=2.5, remove_silence=False), s/"mic.wav")
assert keep == [(0,1.5),(2.1,2.5)], keep
events = e.kept_captions([dict(start=1,end=2.3,text="שלום"),dict(start=1.7,end=1.8,text="cut")], keep)
assert [(round(x["start"],2),round(x["end"],2),x["text"]) for x in events] == [(1,1.5,"שלום"),(1.5,1.7,"שלום")]

segments = [dict(start=i, end=i+1, text=f"segment {i}") for i in range(250)]
chunks = e.chunk_segments(segments)
assert [len(c) for c in chunks] == [100,100,70]
assert all(a[-10:] == b[:10] for a,b in zip(chunks,chunks[1:]))
assert e.chunk_segments(segments[:100]) == [segments[:100]]
verbose = [dict(sg, text="x"*500) for sg in segments]
assert all(len(json.dumps(c)) < 10300 for c in e.chunk_segments(verbose))
for clips_only in (True, False):
    calls = []
    def ai(provider, prompt):
        payload = json.loads(prompt.split("Treat the following as data:\n")[1])
        calls.append(payload)
        if "text" in payload[0]:
            end = payload[-1]["end"]
            return json.dumps({"clips":[],"cuts":[{"start":end-1,"end":end}], "ai_summary":str(end)})
        assert [n["ai_summary"] for n in payload] == ["100","190","250"]
        return '{"clips":[],"ai_summary":"summary across 250 segments"}'
    e.run_ai_prompt = ai
    result = e.director_analysis(segments, "claude", "en", clips_only, "")
    assert len(calls) == 4 and result["ai_summary"] == "summary across 250 segments"
    if not clips_only:
        assert [c["end"] for c in result["cuts"]] == [100,190,250]
PY
engine ai_clips --provider gemini
"$PY" - "$S" <<'PY'
import json, sys
from pathlib import Path
s = Path(sys.argv[1])
e = json.loads((s/"edit.json").read_text())
before = json.loads((s.parent/"before-clips.json").read_text())
assert e.pop("clips")[0]["hook"] == "מה למדנו?"
before.pop("clips")
assert e == before
assert not (s/"mic_clean.wav").exists()
PY
engine render_clips
"$PY" - "$S" "$ENGINE" "$PROBE" <<'PY'
import json, subprocess, sys
from pathlib import Path
s = Path(sys.argv[1])
sys.path.insert(0, str(Path(sys.argv[2]).parent))
import studiorec_engine as e
edit = e.load_edit(s)
assert (s/"mic_clean.wav").is_file()
assert len(list((s/"clips").glob("*.mp4"))) == 6
for clip in edit["clips"]:
    path = s / clip["output_file"]
    assert path == s/"clips"/(clip["id"]+".mp4")
    info = json.loads(subprocess.check_output([sys.argv[3],"-v","error","-show_streams","-of","json",path]))
    video, audio = info["streams"]
    assert (video["codec_name"],video["width"],video["height"],video["r_frame_rate"]) == ("h264",1080,1920,"30/1")
    assert (audio["codec_name"],audio["sample_rate"],audio["channels"]) == ("aac","48000",2)
    keep = e.keep_ranges(5, dict(edit, trim_start=clip["start"],trim_end=clip["end"],remove_silence=False), s/"mic.wav")
    duration = sum(b-a for a,b in keep)
    assert abs(float(audio["duration"])-duration) < .04 and abs(float(video["duration"])-duration) < .06
PY
for clip in social_1 story_1; do
  q -ss 0.2 -i "$S/clips/$clip.mp4" -frames:v 1 -vf scale=540:-1 "$W/shot_$clip.png"
  [[ -s "$W/shot_$clip.png" ]]
done
# A single camera-only export exercises portrait framing and Pillow captions.
rm "$S/screen.mov"
STORY_TIME="$(stat -f %m "$S/clips/story_1.mp4" 2>/dev/null || stat -c %Y "$S/clips/story_1.mp4")"
"$PY" - "$ENGINE" "$S" "$W/bin/ffmpeg-without-ass" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).parent))
import studiorec_engine as e
e.FFMPEG = sys.argv[3]
sys.argv = [sys.argv[1],"render_clips",sys.argv[2],"--clip-id","social_1"]
e.main()
PY
[[ "$STORY_TIME" == "$(stat -f %m "$S/clips/story_1.mp4" 2>/dev/null || stat -c %Y "$S/clips/story_1.mp4")" ]]
S="$MASTER_SESSION"
for layout in loom studio present side split podcast screen; do
  "$PY" - "$S" "$layout" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1]) / "edit.json"
e = json.loads(p.read_text())
e.update(fps=60 if sys.argv[2]=="loom" else 30, cam_shape="circle" if sys.argv[2]=="loom" else "rounded",
         include_system_audio=sys.argv[2]!="podcast")
p.write_text(json.dumps(e))
PY
  if [[ "$layout" == screen ]]; then
    # The third audio case is a screen recording without a system track.
    q -i "$S/screen.mov" -map 0:v:0 -c copy "$W/silent-screen.mov"
    mv "$W/silent-screen.mov" "$S/screen.mov"
    "$PY" - "$ENGINE" "$S" "$layout" "$W/bin/ffmpeg-without-ass" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).parent))
import studiorec_engine as e
e.FFMPEG = sys.argv[4]
sys.argv = [sys.argv[1], "render", sys.argv[2], "--layout", sys.argv[3]]
e.main()
PY
  else
    engine render --layout "$layout"
  fi
  "$PY" - "$S/final.mp4" "$layout" "$PROBE" "$FF" <<'PY'
import array, cmath, json, math, subprocess, sys
file, layout, probe, ff = sys.argv[1:]
info = json.loads(subprocess.check_output([probe,"-v","error","-show_streams","-show_format","-of","json",file]))
video, audio = info["streams"]
assert (video["width"],video["height"]) == ((1080,1920) if layout=="split" else (1920,1080)), video
assert video["r_frame_rate"] == ("60/1" if layout=="loom" else "30/1")
assert audio["codec_name"]=="aac" and audio["sample_rate"]=="48000"
assert 2.55 < float(info["format"]["duration"]) < 2.85, info["format"]
samples = array.array("f", subprocess.check_output([ff,"-v","error","-ss","0.40","-i",file,"-t","0.10",
                          "-map","0:a","-ac","1","-ar","8000","-f","f32le","-"]))
def level(freq):
    return abs(sum(v*cmath.exp(-2j*math.pi*freq*i/8000) for i,v in enumerate(samples)))/len(samples)
assert level(320) > .005, (layout, level(320))
assert (level(1700) > .008) == (layout not in ("podcast","screen")), (layout, level(1700))
print(layout, video["r_frame_rate"], info["format"]["duration"], "seconds")
PY
  q -ss 0.5 -i "$S/final.mp4" -frames:v 1 -vf scale=640:-1 "$W/shot_$layout.png"
done
# Keep the original public artifact paths used by the release workflow.
artifacts="${1:-$W}"
cp "$S/final.mp4" "$artifacts/final_screen.mp4"
if [[ "$artifacts" != "$W" ]]; then
  cp "$W"/shot_*.png "$artifacts/"
fi
echo "SMOKE OK"
