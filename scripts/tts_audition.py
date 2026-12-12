"""Generate the same sentences with each TTS engine. Run with the *bench* venv (mlx-audio + supertonic).
Usage: tts_audition.py <engine>          engines: supertonic kokoro voxtral ming pocket"""
import ctypes, ctypes.util, json, os, subprocess, sys, threading, time
import numpy as np
from scipy.io import wavfile

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tts_samples")
SENTENCES = {
    "fr1": ("fr", "Bonjour, j'ai bien reçu votre message. Je vous rappelle demain à quinze heures pour finaliser le rapport."),
    "fr2": ("fr", "Pour déployer le nouveau workflow en production, il faut d'abord valider la pull request et lancer le build."),
    "fr3": ("fr", "Il était une fois, dans un petit village de Provence, un vieil horloger qui réparait le temps."),
    "en1": ("en", "Hello, I received your message. I'll call you back tomorrow at three o'clock to finalize the report."),
    "en2": ("en", "To deploy the new workflow to production, first review the pull request, then run the build."),
}
# engine → { language: [voices to audition] }
VOICES = {
    "supertonic": {"fr": ["F1", "M1"], "en": ["F1", "M1"]},
    "kokoro": {"fr": ["ff_siwis"], "en": ["af_heart", "am_michael"]},
    "voxtral": {"fr": ["fr_female", "fr_male"], "en": ["casual_female", "neutral_male"]},
    "ming": {"fr": ["US_James"], "en": ["US_James"]},
    "pocket": {"en": ["alba"]},
}
def clone_voices():
    """Clips recorded in Voice Lab: voices/clips/<id>/{audio.wav, meta.json}  →  {clip_id: (lang, wav, transcript)}.
    Restrict with the CLIPS env var, e.g. CLIPS=c01,c03"""
    import glob
    only = {c.strip() for c in os.environ.get("CLIPS", "").split(",") if c.strip()}
    out = {}
    for d in sorted(glob.glob(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "voices", "clips", "c*"))):
        try: meta = json.load(open(os.path.join(d, "meta.json")))
        except Exception: continue
        if only and meta["id"] not in only: continue
        out[meta["id"]] = (meta["lang"], os.path.join(d, "audio.wav"), meta["transcript"].strip())
    return out

MODELS = {"kokoro": "mlx-community/Kokoro-82M-bf16", "voxtral": "mlx-community/Voxtral-4B-TTS-2603-mlx-4bit",
          "ming": "mlx-community/Ming-3.0-tts-0.5B-8bit", "pocket": "mlx-community/pocket-tts"}

libc = ctypes.CDLL(ctypes.util.find_library("c"))
class RU(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in ("user", "system", "pkg", "intr", "pageins", "wired", "resident", "footprint", "start", "exit")]
def fp():
    r = RU(); libc.proc_pid_rusage(os.getpid(), 0, ctypes.byref(r)); return r.footprint / 1048576
class Peak(threading.Thread):
    def __init__(s): super().__init__(daemon=True); s.peak = 0; s.stop_ = False
    def run(s):
        while not s.stop_: s.peak = max(s.peak, fp()); time.sleep(0.02)

def save(path, audio, sr):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    a = np.asarray(audio, dtype=np.float32).reshape(-1)
    wavfile.write(path, int(sr), (np.clip(a, -1, 1) * 32767).astype(np.int16))
    return len(a) / sr

def main(engine):
    cv = {}
    if engine == "mingclone":
        cv = clone_voices()
        VOICES["mingclone"] = {}
        for label in cv:                                    # each clip speaks both languages (cross-lingual test)
            for lang in ("fr", "en"): VOICES["mingclone"].setdefault(lang, []).append(label)
        MODELS["mingclone"] = MODELS["ming"]
    base = fp(); pk = Peak(); pk.start()
    t0 = time.time()
    if engine == "supertonic":
        from supertonic import TTS
        tts = TTS(auto_download=True)
        def synth(text, lang, voice):
            wav, _ = tts.synthesize(text, voice_style=tts.get_voice_style(voice), lang=lang)
            a = np.asarray(wav, dtype=np.float32).reshape(-1)
            return a, getattr(tts, "sample_rate", 44100)
    else:
        from mlx_audio.tts.utils import load_model
        model = load_model(MODELS[engine])
        def synth(text, lang, voice):
            kw = {"text": text, "voice": voice}
            if engine == "mingclone":
                _, ref_wav, ref_txt = cv[voice]
                kw = {"text": text, "ref_audio": ref_wav, "ref_text": ref_txt}
            if engine == "kokoro": kw["lang_code"] = "f" if lang == "fr" else "a"
            if engine in ("ming", "mingclone"): kw["lang_code"] = lang
            chunks, sr = [], 24000
            for r in model.generate(**kw):
                chunks.append(np.array(r.audio, dtype=np.float32).reshape(-1)); sr = r.sample_rate
            return np.concatenate(chunks), sr
    load_s = time.time() - t0; after_load = fp() - base
    items = []
    for lang, voices in VOICES[engine].items():
        for voice in voices:
            for sid, (l, text) in SENTENCES.items():
                if l != lang: continue
                path = os.path.join(OUT, f"{engine}_{voice}", f"{sid}.wav")
                try:
                    t = time.time(); a, sr = synth(text, lang, voice); dt = time.time() - t
                    dur = save(path, a, sr)
                    items.append({"id": sid, "lang": lang, "voice": voice, "audio_s": round(dur, 2), "synth_s": round(dt, 2), "rtf": round(dt / max(dur, 1e-6), 2)})
                except Exception as e:
                    items.append({"id": sid, "lang": lang, "voice": voice, "error": repr(e)[:160]})
    pk.stop_ = True; time.sleep(0.1)
    print(json.dumps({"engine": engine, "load_s": round(load_s, 1), "after_load_mb": round(after_load), "peak_mb": round(pk.peak - base), "items": items}))

if __name__ == "__main__":
    main(sys.argv[1])
