"""STT benchmark. Usage: bench_stt.py gen            (synthesize clips)
                       bench_stt.py run <model>... (each model in a fresh subprocess)"""
import json, os, re, resource, subprocess, sys, tempfile, time, unicodedata
import numpy as np

DIR = os.path.join(tempfile.gettempdir(), "speakai_stt_clips")
CLIPS = [  # (lang, voice, reference)
 ("fr","Eddy (French (France))","Peux-tu checker la pull request de Thomas et me faire un feedback rapide sur le backend ?"),
 ("fr","Flo (French (France))","On doit déployer le nouveau workflow en production avant le meeting de demain matin."),
 ("fr","Eddy (French (France))","Je voudrais que l'agent relise le prompt et corrige les bugs dans le frontend avant la deadline."),
 ("fr","Flo (French (France))","Est-ce que tu peux m'envoyer le lien du repository et me dire si le build passe sur la CI ?"),
 ("fr","Eddy (French (France))","Ce week-end on va faire un petit tour à la campagne avec les enfants si le temps le permet."),
 ("en","Daniel","Can you refactor the login function and add some unit tests before we merge the pull request?"),
 ("en","Samantha","I think we should ship the new onboarding flow on Tuesday and write the release notes afterwards."),
 ("en","Daniel","Write a Python script that reads a CSV file and prints the average of the second column."),
]

def norm(t):
    t = unicodedata.normalize("NFKD", t.lower()); t = "".join(c for c in t if not unicodedata.combining(c))
    return re.sub(r"[^a-z0-9' ]+", " ", t.replace("-", " ")).split()

def wer(ref, hyp):
    r, h = norm(ref), norm(hyp)
    d = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(h) + 1):
            cur = d[j]; d[j] = min(d[j] + 1, d[j-1] + 1, prev + (r[i-1] != h[j-1])); prev = cur
    return d[len(h)] / max(len(r), 1)

def gen():
    os.makedirs(DIR, exist_ok=True)
    rng = np.random.default_rng(0)
    for i, (lang, voice, text) in enumerate(CLIPS):
        with tempfile.NamedTemporaryFile(suffix=".wav") as f:
            subprocess.run(["say","-v",voice,"-o",f.name,"--data-format=LEF32@16000",text], check=True)
            raw = open(f.name,"rb").read()
        a = np.frombuffer(raw[raw.index(b"data")+8:], dtype="<f4").copy()
        if i % 2 == 1:  # every other clip: add ~20 dB SNR noise
            a += rng.normal(0, np.sqrt(np.mean(a**2)) / 10, a.shape).astype("<f4")
        np.save(f"{DIR}/{i}.npy", a.astype("<f4"))
    print("generated", len(CLIPS))

def run_one(model):
    import mlx_whisper, mlx.core as mx
    mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=model, verbose=None)  # load + warm
    load_mem = mx.get_active_memory() / 1e6
    ws, ts, outs = [], [], []
    for i, (lang, voice, ref) in enumerate(CLIPS):
        a = np.load(f"{DIR}/{i}.npy")
        t = time.time()
        r = mlx_whisper.transcribe(a, path_or_hf_repo=model, language=lang, temperature=0.0,
                                   condition_on_previous_text=False, verbose=None)
        ts.append(time.time() - t); txt = r["text"].strip(); outs.append(txt); ws.append(wer(ref, txt))
    print(json.dumps({"model": model, "weights_MB": round(load_mem), "peak_MB": round(mx.get_peak_memory()/1e6),
        "rss_MB": round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1e6),
        "wer_fr": round(float(np.mean(ws[:5]))*100,1), "wer_en": round(float(np.mean(ws[5:]))*100,1),
        "avg_s": round(float(np.mean(ts)),2), "outs": outs}, ensure_ascii=False))

if __name__ == "__main__":
    if sys.argv[1] == "gen": gen()
    elif sys.argv[1] == "one": run_one(sys.argv[2])
    else:
        for m in sys.argv[2:]:
            p = subprocess.run([sys.executable, __file__, "one", m], capture_output=True, text=True)
            line = [l for l in p.stdout.splitlines() if l.startswith("{")]
            if not line: print("FAILED", m, p.stderr[-400:]); continue
            r = json.loads(line[-1])
            print(f"\n{m}\n  weights {r['weights_MB']} MB | peak {r['peak_MB']} MB | RSS {r['rss_MB']} MB | WER fr {r['wer_fr']}% en {r['wer_en']}% | {r['avg_s']} s/clip")
            if "-v" in sys.argv:
                for (lang,_,ref),o in zip(CLIPS, r["outs"]): print(f"   [{lang}] {o}")
