#!/bin/bash
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
{
echo "=== BUILD $(date) ==="
sw_vers; uname -m
xcode-select -p || echo "NO_CLT"
swift --version
which brew ffmpeg whisper-cli
swift build -c release 2>&1
echo "EXIT=$?"
} > build.log 2>&1
echo "done, see build.log"
