#!/bin/zsh
# Runs the same 5 test sentences with cloned voices, scores them (Whisper round-trip) and rebuilds the listening page.
# Usage: scripts/run_clone_test.sh c01,c03,c04
set -euo pipefail
cd "$(dirname "$0")/.."
[ $# -ge 1 ] || { echo "usage: $0 c01,c03,..."; exit 1; }
export HF_HUB_DISABLE_XET=1
rm -rf tts_samples/mingclone_*
CLIPS="$1" .venv-tts/bin/python scripts/tts_audition.py mingclone 2>&1 | grep '^{'
.venv/bin/python scripts/tts_score.py 2>&1 | grep mingclone || true
.venv/bin/python scripts/tts_page.py && open tts_samples/index.html
