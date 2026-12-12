"""Objective intelligibility check: transcribe each generated wav with Whisper and compute the word error rate.
Run with the production venv.  Usage: tts_score.py [samples_dir]"""
import glob, json, os, sys, re, unicodedata
import numpy as np
from scipy.io import wavfile  # noqa  (installed in production venv via mlx-lm deps? falls back to wave)
import mlx_whisper
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_stt import wer
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
REF = {"fr1": "Bonjour, j'ai bien reçu votre message. Je vous rappelle demain à quinze heures pour finaliser le rapport.",
       "fr2": "Pour déployer le nouveau workflow en production, il faut d'abord valider la pull request et lancer le build.",
       "fr3": "Il était une fois, dans un petit village de Provence, un vieil horloger qui réparait le temps.",
       "en1": "Hello, I received your message. I'll call you back tomorrow at three o'clock to finalize the report.",
       "en2": "To deploy the new workflow to production, first review the pull request, then run the build."}
d = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tts_samples")
res = {}
for p in sorted(glob.glob(f"{d}/*/*.wav")):
    voice, sid = os.path.basename(os.path.dirname(p)), os.path.basename(p)[:-4]
    sr, a = wavfile.read(p); a = a.astype(np.float32) / 32768 if a.dtype == np.int16 else a.astype(np.float32)
    if a.ndim > 1: a = a.mean(axis=1)
    a16 = np.interp(np.linspace(0, len(a) - 1, int(len(a) * 16000 / sr)), np.arange(len(a)), a).astype(np.float32)
    lang = sid[:2]
    txt = mlx_whisper.transcribe(a16, path_or_hf_repo="mlx-community/whisper-large-v3-turbo-q4", language=lang, temperature=0.0, verbose=None)["text"].strip()
    res.setdefault(voice, {})[sid] = {"wer": round(wer(REF[sid], txt) * 100, 1), "heard": txt}
json.dump(res, open(f"{d}/scores.json", "w"), ensure_ascii=False, indent=1)
for v, items in res.items():
    fr = [x["wer"] for k, x in items.items() if k.startswith("fr")]; en = [x["wer"] for k, x in items.items() if k.startswith("en")]
    print(f"{v:26s} WER fr {np.mean(fr):5.1f}%  en {np.mean(en) if en else float('nan'):5.1f}%")
