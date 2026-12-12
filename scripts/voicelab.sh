#!/bin/zsh
# Voice Lab: record voice clips and hear Ming-3.0 clones. Opens in your browser; Ctrl-C to quit (frees the memory).
cd "$(dirname "$0")/.." && exec .venv/bin/python voicelab/server.py --open "$@"
