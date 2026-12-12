"""Pre-download the models so the first dictation is instant."""
import sys
from huggingface_hub import snapshot_download

MODELS = sys.argv[1:] or [
    "mlx-community/whisper-large-v3-turbo-q4",
    "mlx-community/Qwen3-4B-Instruct-2507-4bit",
]
for m in MODELS:
    print("->", m, flush=True)
    print(snapshot_download(m), flush=True)
