"""End-to-end test of the inference server using macOS `say` voices.
Usage: .venv/bin/python scripts/test_pipeline.py   (server must be running)"""
import json, subprocess, sys, tempfile, time, urllib.request
import numpy as np

PORT = 47615
H = {"X-SpeakAI": "1"}

CASES = [
    ("fr", "Eddy (French (France))", "Hmm, alors euh je voudrais que tu checkes la pull request de Thomas, euh non attends, de Marie, et que tu me fasses un feedback sur le backend."),
    ("fr", "Eddy (French (France))", "Peux-tu déployer le nouveau workflow en prod avant le meeting de demain ?"),
    ("en", "Daniel", "So, um, can you refactor the login function, uh, oh no wait I meant the signup function, and add some tests?"),
    ("en", "Daniel", "Write a Python script that reads a CSV file and prints the average of the second column."),
]

def call(path, data=None, ctype="application/json"):
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data=data, headers={**H, "Content-Type": ctype})
    return json.loads(urllib.request.urlopen(req, timeout=120).read())

def synth(voice, text):
    with tempfile.NamedTemporaryFile(suffix=".wav") as f:
        subprocess.run(["say", "-v", voice, "-o", f.name, "--data-format=LEF32@16000", text], check=True)
        raw = open(f.name, "rb").read()
    # strip WAV header (find 'data' chunk)
    i = raw.index(b"data") + 8
    return np.frombuffer(raw[i:], dtype="<f4")

t0 = time.time()
print("warmup:", call("/warmup", b"{}"))
for _ in range(120):
    h = json.loads(urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{PORT}/health", headers=H)).read())
    if h["stt_loaded"] and h["llm_loaded"]:
        break
    time.sleep(1)
print(f"models loaded after {time.time()-t0:.1f}s\n")

for lang, voice, text in CASES:
    audio = synth(voice, text)
    r = call(f"/transcribe?lang={lang}", audio.astype("<f4").tobytes(), "application/octet-stream")
    r2 = call("/refine", json.dumps({"text": r["text"], "lang": lang}).encode())
    print(f"[{lang}] said : {text}\n     heard: {r['text']}  ({r['ms']} ms, {len(audio)/16000:.1f}s audio)\n     clean: {r2['text']}  ({r2['ms']} ms){' FALLBACK' if r2.get('fallback') else ''}\n")
