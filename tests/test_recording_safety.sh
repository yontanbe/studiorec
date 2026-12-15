#!/usr/bin/env bash
# The WAV writer used while recording: readable at any moment, and correct beyond 4 GB (RF64).
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
cat > "$DIR/main.swift" <<'S'
import AVFoundation
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: \(what)"); exit(1) } }
let url = folder.appendingPathComponent("a.wav")
let writer = try WaveWriter(url: url, sampleRate: 48_000)
let tone = (0..<4800).map { 0.5 * sinf(Float($0) * 2 * .pi * 100 / 48_000) }
for _ in 0..<25 { try writer.write(tone, count: tone.count) }
// Still open, as after a crash: Apple's reader must see at least the first two seconds.
let unfinished = try AVAudioFile(forReading: url)
check(unfinished.length >= 96_000 && unfinished.length <= 120_000, "open file length \(unfinished.length)")
try writer.writeHeader()
let file = try AVAudioFile(forReading: url)
check(file.length == 120_000, "length \(file.length)")
let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800)!
try file.read(into: buffer)
for i in 0..<4800 { check(abs(buffer.floatChannelData![0][i] - tone[i]) < 1e-5, "sample \(i)") }
check(WaveWriter.header(dataBytes: 3, sampleRate: 48_000).count == 80, "header size")
// A sparse file stands in for nine hours of sound.
let big = folder.appendingPathComponent("big.wav")
let bytes: UInt64 = 9 * 3600 * 144_000
do {
    let large = try WaveWriter(url: big, sampleRate: 48_000, startingBytes: bytes)
    try large.write(tone, count: tone.count)
}
let long = try AVAudioFile(forReading: big)
check(long.length == 9 * 3600 * 48_000 + 4800, "nine hours: \(long.length)")
print("wave writer ok")
S
# Only the writer is needed here; the rest of that file depends on the app.
awk '/^\/\/\/ Measures how long the main thread/{exit} {print}' Sources/StudioRec/RecordingSafety.swift > "$DIR/safety.swift"
swiftc -O -o "$DIR/run" "$DIR/main.swift" "$DIR/safety.swift"
"$DIR/run" "$DIR"
if command -v ffprobe >/dev/null; then
  seconds="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$DIR/big.wav")"
  [ "${seconds%.*}" = 32400 ] || { echo "FAILED: ffprobe says $seconds"; exit 1; }
  echo "ffprobe reads the 9 hour file"
fi
