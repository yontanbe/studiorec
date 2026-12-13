#!/usr/bin/env bash
# Builds build/StudioRec.app (signed with a stable identity) and logs to build.log.
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
set -o pipefail
{
  echo "=== BUILD $(date) ==="
  sw_vers; uname -m
  xcode-select -p || echo "NO_CLT"
  swift --version
  ./scripts/build_app.sh
  rc=$?
  echo "EXIT=$rc"
  exit "$rc"
} 2>&1 | tee build.log
status=${PIPESTATUS[0]}
echo "done, see build.log"
exit "$status"
