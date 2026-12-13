#!/usr/bin/env bash
# Offline engine test-suite (stdlib unittest, no extra dependencies, about 1 minute).
#   tests/run_engine_tests.sh            run everything
#   tests/run_engine_tests.sh -v         verbose
#   tests/run_engine_tests.sh test_pure  one module (any unittest argument works)
# Media tests need ffmpeg + Pillow (the app's venv has it) and skip themselves with a reason otherwise.
# tests/smoke.sh is the separate end-to-end check of the AI-provider fixtures and all seven layouts.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PY="${STUDIOREC_PYTHON:-$HOME/.studiorec/venv/bin/python3}"
[[ -x "$PY" ]] || PY=python3
export PYTHONDONTWRITEBYTECODE=1 PYTHONWARNINGS=ignore
cd "$HERE"
if [[ $# -gt 0 && "$1" != -* ]]; then
  exec "$PY" -m unittest "$@"
fi
exec "$PY" -m unittest discover -s "$HERE" -p 'test_*.py' "$@"
