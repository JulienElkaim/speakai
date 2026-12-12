"""Long-lived Ming-3.0 synthesis worker (runs in .venv-tts). Reads one JSON request per line on stdin,
writes one JSON answer per line on stdout.  Request: {id, text, lang, ref_wav, ref_txt, out}"""
import json, os, sys, time
import numpy as np
from scipy.io import wavfile

MODEL = "mlx-community/Ming-3.0-tts-0.5B-8bit"

def out(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n"); sys.stdout.flush()

def main():
    from mlx_audio.tts.utils import load_model
    t = time.time()
    import mlx.core as mx
    (getattr(mx, "set_cache_limit", None) or mx.metal.set_cache_limit)(160 * 1024 * 1024)   # don't hoard freed GPU buffers
    model = load_model(MODEL)
    out({"ready": True, "load_s": round(time.time() - t, 1)})
    for line in sys.stdin:
        line = line.strip()
        if not line: continue
        req = json.loads(line)
        try:
            t = time.time(); chunks, sr = [], 24000
            for r in model.generate(text=req["text"], ref_audio=req["ref_wav"], ref_text=req["ref_txt"], lang_code=req["lang"], speed=float(req.get("speed", 1.0))):
                chunks.append(np.array(r.audio, dtype=np.float32).reshape(-1)); sr = r.sample_rate
            a = np.concatenate(chunks); dt = time.time() - t
            (getattr(mx, "clear_cache", None) or mx.metal.clear_cache)()
            os.makedirs(os.path.dirname(req["out"]), exist_ok=True)
            wavfile.write(req["out"], int(sr), (np.clip(a, -1, 1) * 32767).astype(np.int16))
            out({"id": req["id"], "ok": True, "audio_s": round(len(a) / sr, 2), "synth_s": round(dt, 2)})
        except Exception as e:  # noqa: BLE001
            out({"id": req.get("id"), "ok": False, "error": repr(e)[:300]})

if __name__ == "__main__":
    main()
