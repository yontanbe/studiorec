#!/usr/bin/env bash
# End-to-end engine test: paused recording in 2 parts, leading silence, voice command, panel marker,
# fake Claude Code, logo, every template. Usage: tests/smoke.sh [workdir]
set -euo pipefail
ENGINE="$(cd "$(dirname "$0")/.." && pwd)/engine/studiorec_engine.py"
W="${1:-/tmp/studiorec-smoke}"
rm -rf "$W" && mkdir -p "$W/s" "$W/bin"
S="$W/s"
FF=ffmpeg
q() { $FF -hide_banner -loglevel error -y "$@"; }

# two recorded parts (pause in the middle). part 1 starts with 2s of silence.
for n in 001 002; do
  q -f lavfi -i testsrc=size=1920x1080:rate=30:duration=5 -c:v libx264 "$S/screen_$n.mov"
  q -f lavfi -i smptebars=size=1280x720:rate=30:duration=5 -c:v libx264 "$S/camera_$n.mov"
done
q -f lavfi -i "anullsrc=r=48000:cl=mono:d=2" -f lavfi -i "sine=f=300:d=3" -filter_complex "[0][1]concat=n=2:v=0:a=1" -c:a pcm_s24le "$S/mic_001.wav"
q -f lavfi -i "sine=f=400:d=5" -ar 48000 -c:a pcm_s24le "$S/mic_002.wav"
echo '{"markers":[{"type":"cut_prev","time":9.0},{"type":"mark","time":3.0}]}' > "$S/session.json"
q -f lavfi -i "color=c=white:s=300x120:d=1" -vf "format=rgba,geq=r=255:g='if(lt(X,150),40,255)':b=40:a='if(gt(X,8)*lt(X,292)*gt(Y,8)*lt(Y,112),235,0)'" -frames:v 1 "$W/logo.png"

python3 "$ENGINE" prepare "$S"
test -f "$S/screen.mov" && test -f "$S/mic.wav" && test -f "$S/camera.mov"
python3 - "$S" <<'PY'
import json,sys; e=json.load(open(sys.argv[1]+"/edit.json"))
assert 1.5 <= e["trim_start"] <= 2.0, e["trim_start"]; print("leading silence trimmed:", e["trim_start"])
PY

# transcript with a voice command
cat > "$S/segments.json" <<'J'
[{"start":2.0,"end":3.5,"text":"שלום, אני יוני"},
 {"start":3.5,"end":5.0,"text":"זה משפט עם טעות"},
 {"start":5.0,"end":6.0,"text":"קלוד, מחק את זה"},
 {"start":6.0,"end":8.0,"text":"זה המשפט הנכון"},
 {"start":8.0,"end":8.9,"text":"משפט שנמחק מהפאנל"},
 {"start":9.2,"end":10.0,"text":"סוף"}]
J
python3 "$ENGINE" autocut "$S"
python3 - "$S" <<'PY'
import json,sys; e=json.load(open(sys.argv[1]+"/edit.json")); src=sorted(c["source"] for c in e["cuts"])
assert src==["marker","voice"], e["cuts"]; print("auto cuts:", e["cuts"])
PY

# fake Claude Code on PATH
cat > "$W/bin/claude" <<'C'
#!/usr/bin/env bash
cat > /dev/null
echo 'Sure. {"remove": [5], "notes": "הסרתי את הסוף"}'
C
chmod +x "$W/bin/claude"
PATH="$W/bin:$PATH" python3 "$ENGINE" claude "$S" --instruction "תמחק את המילה סוף"
python3 - "$S" <<'PY'
import json,sys; e=json.load(open(sys.argv[1]+"/edit.json"))
assert any(c["source"]=="claude" for c in e["cuts"]), e["cuts"]; print("claude cut ok")
PY

python3 "$ENGINE" enhance "$S"
for L in loom side split podcast screen; do
  python3 - "$S" "$L" "$W/logo.png" <<'PY'
import json,sys; p=sys.argv[1]+"/edit.json"; e=json.load(open(p))
e.update(layout=sys.argv[2], logo=sys.argv[3], logo_pos="tl", caption_style="graffiti")
json.dump(e,open(p,"w"),ensure_ascii=False)
PY
  python3 "$ENGINE" render "$S" | tail -2
  $FF -hide_banner -loglevel error -y -ss 1 -i "$S/final.mp4" -frames:v 1 -vf scale=640:-1 "$W/shot_$L.png"
  ffprobe -v error -show_entries stream=codec_name,width,height:format=duration -of csv=p=0 "$S/final.mp4" | tr '\n' ' '; echo " <- $L"
done
cp "$S/final.mp4" "$W/final_screen.mp4"
echo "SMOKE OK"
