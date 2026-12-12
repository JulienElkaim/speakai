"""Voice Lab: record voice clips in the browser, clean + transcribe them, hear Ming-3.0 cloned voices.
Everything is local (127.0.0.1). Clips live in  voices/clips/<id>/{audio.wav, meta.json, raw.wav}.
Run with the production venv:  .venv/bin/python voicelab/server.py [--open]"""
import argparse, json, os, re, subprocess, sys, tempfile, threading, time, uuid, webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import numpy as np
from scipy.io import wavfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
CLIPS = os.path.join(ROOT, "voices", "clips")
GEN = os.path.join(ROOT, "voices", "generated")
INBOX = os.path.join(ROOT, "voices", "inbox")            # drop audio files here: they are imported automatically
AUDIO_EXT = {".wav", ".mp3", ".m4a", ".aac", ".flac", ".ogg", ".opus", ".aif", ".aiff", ".caf", ".mp4", ".mov", ".webm", ".m4v", ".wma"}
MAX_UPLOAD = 300 * 1024 * 1024
CLIP_LOCK = threading.Lock()
TTS_PY = os.path.join(ROOT, ".venv-tts", "bin", "python")
PORT = 47620
APP_CFG = os.path.expanduser("~/Library/Application Support/SpeakAI/config.json")   # the SpeakAI app's settings file
LOCK = threading.Lock()
STATE = {"last": time.time(), "whisper_loaded": False}
IDLE_EXIT_MIN, WORKER_IDLE_MIN = 45, 10


def log(*a): print(time.strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)


# ------------------------------------------------------------------ clips
def clip_dir(cid): return os.path.join(CLIPS, cid)

def list_clips():
    out = []
    for cid in sorted(os.listdir(CLIPS)) if os.path.isdir(CLIPS) else []:
        try: out.append(json.load(open(os.path.join(clip_dir(cid), "meta.json"))))
        except Exception: pass
    return out

def next_id():
    nums = [int(m.group(1)) for c in list_clips() if (m := re.fullmatch(r"c(\d+)", c["id"]))]
    return f"c{(max(nums) + 1 if nums else 1):02d}"

def analyse(x, sr):
    """Level / noise diagnostics on the 24 kHz mono signal (before normalisation)."""
    win = int(sr * 0.02); n = len(x) // win
    frames = np.sqrt((x[: n * win].reshape(n, win) ** 2).mean(axis=1) + 1e-12)
    db = 20 * np.log10(frames)
    noise, speech = float(np.percentile(db, 10)), float(np.percentile(db, 90))
    return {"peak": round(float(np.abs(x).max()), 3), "clipping_pct": round(float((np.abs(x) >= 0.99).mean() * 100), 2),
            "noise_dbfs": round(noise, 1), "speech_dbfs": round(speech, 1), "snr_db": round(speech - noise, 1)}

def hints(dur, m):
    h = []
    if dur < 5: h.append(("bad", "Too short — aim for 8–15 s."))
    elif dur < 8: h.append(("warn", "A bit short — 8–15 s clones better."))
    elif dur > 16: h.append(("bad", "Too long — over ~16 s the cloned voice stops mid-sentence. Keep 8–15 s."))
    else: h.append(("ok", "Good length."))
    if m["clipping_pct"] > 0.1 or m["peak"] > 0.98: h.append(("bad", "Clipping — move back from the mic or lower the input level."))
    if m["speech_dbfs"] < -38: h.append(("warn", "Quiet — move closer to the mic."))
    if m["snr_db"] < 25: h.append(("warn", f"Noisy room (SNR {m['snr_db']:.0f} dB) — a quieter spot clones better."))
    elif m["snr_db"] >= 35: h.append(("ok", "Clean background."))
    return [{"level": a, "text": b} for a, b in h]

def transcribe(x24, lang):
    """Returns (text, detected_language). `lang` None = let Whisper detect it."""
    import mlx_whisper
    x16 = np.interp(np.linspace(0, len(x24) - 1, int(len(x24) * 16000 / 24000)), np.arange(len(x24)), x24).astype(np.float32)
    with LOCK:
        STATE["whisper_loaded"] = True
        r = mlx_whisper.transcribe(x16, path_or_hf_repo="mlx-community/whisper-large-v3-turbo-q4", language=lang,
                                   temperature=0.0, condition_on_previous_text=False, verbose=None)
    return re.sub(r"\s+", " ", r["text"]).strip(), (lang or r.get("language") or "fr")

def pick_segment(x, sr, target=12.0, hard_max=16.0):
    """Long audio → one clean ~12 s stretch (Ming cuts sentences short when the reference is over ~16 s) for cloning: start at the first speech, end in a pause near the target length."""
    if len(x) / sr <= hard_max: return x, False
    win = int(sr * 0.02); n = len(x) // win
    env = np.sqrt((x[: n * win].reshape(n, win) ** 2).mean(axis=1) + 1e-12)
    quiet = env < max(0.006, 0.12 * np.percentile(env, 90))
    lo, hi = int((target - 5) / 0.02), int((target + 4) / 0.02)
    best, run = None, 0
    for i in range(lo, min(hi, n)):                       # first pause of >= 0.3 s inside the window around the target length
        run = run + 1 if quiet[i] else 0
        if run >= 15: best = i - run // 2; break
    end = int(best * win) if best else int(target * sr)
    seg = x[:end].copy(); f = int(sr * 0.03); seg[-f:] *= np.linspace(1, 0, f)
    return seg, True

def find_ffmpeg() -> str:
    """A GUI-launched app has a bare PATH, so look in the usual Homebrew/MacPorts places too."""
    import shutil
    for c in [shutil.which("ffmpeg"), "/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]:
        if c and os.path.exists(c): return c
    raise ValueError("ffmpeg is not installed — run: brew install ffmpeg")


def add_clip(raw: bytes, lang: str, label: str, start: float = 0.0, source: str = "recording"):
    """lang: 'fr' | 'en' | 'auto'.  start: skip this many seconds of the file (imports)."""
    with CLIP_LOCK:
        cid = next_id(); d = clip_dir(cid); os.makedirs(d)
        try:
            with open(os.path.join(d, "raw.wav"), "wb") as f: f.write(raw)
            with tempfile.TemporaryDirectory() as tmp:
                conv = os.path.join(tmp, "c.wav")
                r = subprocess.run([find_ffmpeg(), "-y", "-loglevel", "error", "-i", os.path.join(d, "raw.wav"), "-ac", "1", "-ar", "24000", "-sample_fmt", "s16", conv],
                                   capture_output=True, text=True)
                if r.returncode != 0 or not os.path.exists(conv):
                    raise ValueError("this file has no readable audio (" + (r.stderr.strip().splitlines() or ["unknown format"])[-1][:120] + ")")
                sr, x = wavfile.read(conv); x = x.astype(np.float32) / 32768
            original_s = len(x) / sr
            if start > 0: x = x[int(start * sr):]
            if len(x) < sr: raise ValueError("nothing left after the start offset")
            win = int(sr * 0.02); env = np.sqrt(np.convolve(x * x, np.ones(win) / win, mode="same"))
            loud = np.where(env > max(0.008, 0.08 * env.max()))[0]
            if len(loud): x = x[max(loud[0] - int(sr * 0.2), 0): loud[-1] + int(sr * 0.25)]      # trim silences, keep a little air
            x, trimmed = pick_segment(x, sr)
            metrics = analyse(x, sr)
            x = x * (0.9 / max(float(np.abs(x).max()), 1e-6))
            wavfile.write(os.path.join(d, "audio.wav"), sr, (np.clip(x, -1, 1) * 32767).astype(np.int16))
            dur = len(x) / sr
            text, detected = transcribe(x, None if lang == "auto" else lang)
            h = hints(dur, metrics)
            if lang == "auto" and detected not in ("fr", "en"):
                h.append({"level": "warn", "text": f"Detected language '{detected}' — only French and English are supported; check the language."}); detected = "fr"
            if trimmed: h.append({"level": "ok", "text": f"Long file ({original_s:.0f} s): kept a ~{dur:.0f} s stretch from the start. Use “start at” to pick another part."})
            meta = {"id": cid, "label": label or "", "lang": detected, "created": time.strftime("%Y-%m-%d %H:%M:%S"), "duration_s": round(dur, 1),
                    **metrics, "hints": h, "transcript": text, "transcript_edited": False, "source": source}
            json.dump(meta, open(os.path.join(d, "meta.json"), "w"), ensure_ascii=False, indent=1)
            log(f"clip {cid} saved ({dur:.1f}s, {detected}, from {source})")
            return meta
        except Exception:
            import shutil; shutil.rmtree(d, ignore_errors=True)            # never leave a half-made clip behind
            raise


# ------------------------------------------------------------------ drop folder
def open_inbox():
    os.makedirs(INBOX, exist_ok=True)
    subprocess.Popen(["open", INBOX])

def inbox_pending():
    return sorted(f for f in (os.listdir(INBOX) if os.path.isdir(INBOX) else []) if os.path.splitext(f)[1].lower() in AUDIO_EXT and not f.startswith("."))

INBOX_LOG = []        # recent import results, shown in the UI

def _lang_hint(name):
    m = re.match(r"(fr|en)[\s_\-.]", name.lower()); return m.group(1) if m else "auto"

def inbox_watcher():
    """Imports files dropped into voices/inbox/ once their size has stopped changing; originals go to inbox/done/ (or failed/)."""
    sizes = {}
    while True:
        time.sleep(2)
        try:
            for name in inbox_pending():
                p = os.path.join(INBOX, name); sz = os.path.getsize(p)
                if sizes.get(name) != sz: sizes[name] = sz; continue            # still being copied
                sizes.pop(name, None)
                stem = os.path.splitext(name)[0]
                try:
                    meta = add_clip(open(p, "rb").read(), _lang_hint(name), re.sub(r"^(fr|en)[\s_\-.]+", "", stem, flags=re.I)[:60], source=name)
                    dest = os.path.join(INBOX, "done"); INBOX_LOG.insert(0, {"file": name, "ok": True, "clip": meta["id"]})
                except Exception as e:  # noqa: BLE001
                    dest = os.path.join(INBOX, "failed"); INBOX_LOG.insert(0, {"file": name, "ok": False, "error": str(e)[:160]})
                    log("inbox import failed", name, repr(e))
                os.makedirs(dest, exist_ok=True); os.replace(p, os.path.join(dest, name))
                del INBOX_LOG[20:]
        except Exception as e:  # noqa: BLE001
            log("inbox watcher", repr(e))


# ------------------------------------------------------------------ Ming worker
class Worker:
    def __init__(self): self.p = None; self.last = time.time(); self.lock = threading.Lock(); self.load_s = None

    def start(self):
        logf = open(os.path.join(ROOT, "voices", "worker.log"), "a")
        self.p = subprocess.Popen([TTS_PY, "-u", os.path.join(HERE, "synth_worker.py")], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=logf, text=True, env={**os.environ, "HF_HUB_DISABLE_XET": "1"})
        while True:
            line = self.p.stdout.readline()
            if not line: raise RuntimeError("synthesis worker died while loading (see voices/worker.log)")
            if line.startswith("{") and json.loads(line).get("ready"): self.load_s = json.loads(line)["load_s"]; return

    def request(self, req):
        with self.lock:
            if self.p is None or self.p.poll() is not None: self.start()
            self.last = time.time()
            self.p.stdin.write(json.dumps(req, ensure_ascii=False) + "\n"); self.p.stdin.flush()
            while True:
                line = self.p.stdout.readline()
                if not line: raise RuntimeError("synthesis worker died (see voices/worker.log)")
                if line.startswith("{"): return json.loads(line)

    def stop(self):
        with self.lock:
            if self.p and self.p.poll() is None: self.p.terminate()
            self.p = None

    @property
    def running(self): return self.p is not None and self.p.poll() is None

WORKER = Worker()


def read_cfg():
    try: return json.load(open(APP_CFG))
    except Exception: return {}

def write_cfg(updates):
    """Read-modify-write the app's config (keeps every other key); the app reloads it within ~2 s."""
    cfg = read_cfg(); cfg.update(updates)
    os.makedirs(os.path.dirname(APP_CFG), exist_ok=True)
    tmp = APP_CFG + ".lab.tmp"
    with open(tmp, "w") as f: json.dump(cfg, f, indent=2, sort_keys=True, ensure_ascii=False)
    os.replace(tmp, APP_CFG)

def app_voices():
    c = read_cfg(); return {"fr": c.get("tts_voice_fr", ""), "en": c.get("tts_voice_en", "")}

def synth_via_app(cid, text, lang, out):
    """Use the SpeakAI server's voice engine when it is running (one Ming in memory instead of two)."""
    import urllib.request, urllib.error
    port = read_cfg().get("port", 47615)
    req = urllib.request.Request(f"http://127.0.0.1:{port}/tts/render", headers={"X-SpeakAI": "1", "Content-Type": "application/json"},
                                 data=json.dumps({"text": text, "lang": lang, "voice": f"clone:{cid}", "out": out}).encode())
    try:
        return json.loads(urllib.request.urlopen(req, timeout=600).read())
    except urllib.error.URLError as e:
        if isinstance(getattr(e, "reason", None), ConnectionRefusedError): return None      # app server not running
        raise

def synth(cid, text, lang):
    d = clip_dir(cid); meta = json.load(open(os.path.join(d, "meta.json")))
    name = f"{time.strftime('%H%M%S')}_{cid}_{uuid.uuid4().hex[:6]}.wav"; out = os.path.join(GEN, name)
    app = synth_via_app(cid, text, lang, out)
    if app is not None:
        if not app.get("ok"): raise RuntimeError(app.get("error", "synthesis failed"))
        return {"url": f"/generated/{name}", "audio_s": app["audio_s"], "synth_s": app["synth_s"], "clip": cid, "lang": lang, "text": text, "engine": "app"}
    r = WORKER.request({"id": name, "text": text, "lang": lang, "ref_wav": os.path.join(d, "audio.wav"), "ref_txt": meta["transcript"], "out": out})
    if not r.get("ok"): raise RuntimeError(r.get("error", "synthesis failed"))
    return {"url": f"/generated/{name}", "audio_s": r["audio_s"], "synth_s": r["synth_s"], "clip": cid, "lang": lang, "text": text}


# ------------------------------------------------------------------ HTTP
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def _allowed_host(self): return self.headers.get("Host", "") in (f"127.0.0.1:{PORT}", f"localhost:{PORT}")

    def _guard(self, write):
        if not self._allowed_host(): self._json({"error": "forbidden host"}, 403); return False
        if write and self.headers.get("Origin") not in (f"http://127.0.0.1:{PORT}", f"http://localhost:{PORT}"):
            self._json({"error": "forbidden origin"}, 403); return False
        STATE["last"] = time.time(); return True

    def _json(self, obj, code=200):
        b = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)

    def _file(self, path, ctype):
        if not os.path.isfile(path): return self._json({"error": "not found"}, 404)
        data = open(path, "rb").read(); rng = self.headers.get("Range"); code = 200; hdr = {}
        if rng and (m := re.match(r"bytes=(\d*)-(\d*)", rng)):
            a = int(m.group(1) or 0); b = int(m.group(2)) if m.group(2) else len(data) - 1
            hdr["Content-Range"] = f"bytes {a}-{b}/{len(data)}"; data = data[a:b + 1]; code = 206
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(len(data))); self.send_header("Cache-Control", "no-store")
        for k, v in hdr.items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(data)

    def _body(self): return self.rfile.read(int(self.headers.get("Content-Length", 0)))

    def do_GET(self):
        if not self._guard(False): return
        u = urlparse(self.path); p = u.path
        if p in ("/", "/index.html"): return self._file(os.path.join(HERE, "static", "index.html"), "text/html; charset=utf-8")
        if p == "/api/clips": return self._json(list_clips())
        if p == "/api/app-voices": return self._json(app_voices())
        if p == "/api/inbox": return self._json({"path": INBOX, "pending": inbox_pending(), "log": INBOX_LOG[:8]})
        if p == "/api/status": return self._json({"worker": WORKER.running, "worker_load_s": WORKER.load_s, "whisper": STATE["whisper_loaded"]})
        if m := re.fullmatch(r"/clips/(c\d+)/(audio|raw)\.wav", p): return self._file(os.path.join(clip_dir(m.group(1)), m.group(2) + ".wav"), "audio/wav")
        if m := re.fullmatch(r"/generated/([\w.\-]+\.wav)", p): return self._file(os.path.join(GEN, m.group(1)), "audio/wav")
        self._json({"error": "not found"}, 404)

    def do_POST(self):
        if not self._guard(True): return
        u = urlparse(self.path); q = parse_qs(u.query)
        try:
            if u.path == "/api/clips":
                lang = q.get("lang", ["fr"])[0]; lang = lang if lang in ("fr", "en") else "fr"
                return self._json(add_clip(self._body(), lang, q.get("label", [""])[0][:60]))
            if u.path == "/api/clips/import":                      # any audio / video file, dropped or picked in the page
                if int(self.headers.get("Content-Length", 0)) > MAX_UPLOAD: return self._json({"error": "file too large (300 MB max)"}, 413)
                lang = q.get("lang", ["auto"])[0]; lang = lang if lang in ("fr", "en", "auto") else "auto"
                name = q.get("name", ["file"])[0][:120]
                try: start = max(0.0, min(float(q.get("start", ["0"])[0]), 3600))
                except ValueError: start = 0.0
                label = q.get("label", [""])[0][:60] or re.sub(r"^(fr|en)[\s_\-.]+", "", os.path.splitext(name)[0], flags=re.I)[:60]
                return self._json(add_clip(self._body(), lang, label, start=start, source=name))
            if u.path == "/api/inbox/open": open_inbox(); return self._json({"ok": True, "path": INBOX})
            if u.path == "/api/quit":                              # lets the SpeakAI app (or the page) stop the Lab, whoever started it
                self._json({"ok": True})
                def bye(): time.sleep(0.4); log("quit requested"); WORKER.stop(); os._exit(0)
                threading.Thread(target=bye, daemon=True).start(); return
            if u.path == "/api/synth":
                d = json.loads(self._body()); lang = d.get("lang", "fr")
                if not re.fullmatch(r"c\d+", d.get("clip", "")): return self._json({"error": "bad clip id"}, 400)
                return self._json(synth(d["clip"], str(d["text"])[:600], lang if lang in ("fr", "en") else "fr"))
            if u.path == "/api/app-voices":
                d = json.loads(self._body()); lang, voice = d.get("lang"), d.get("voice", "")
                if lang not in ("fr", "en") or not (voice == "" or (re.fullmatch(r"clone:c\d+", voice) and os.path.isdir(clip_dir(voice[6:])))):
                    return self._json({"error": "bad voice"}, 400)
                write_cfg({f"tts_voice_{lang}": voice}); return self._json(app_voices())
            if u.path == "/api/worker/stop": WORKER.stop(); return self._json({"ok": True})
            self._json({"error": "not found"}, 404)
        except Exception as e:  # noqa: BLE001
            log("error", u.path, repr(e)); self._json({"error": str(e)[:300]}, 500)

    def do_PATCH(self):
        if not self._guard(True): return
        if m := re.fullmatch(r"/api/clips/(c\d+)", urlparse(self.path).path):
            mp = os.path.join(clip_dir(m.group(1)), "meta.json")
            if not os.path.exists(mp): return self._json({"error": "not found"}, 404)
            meta = json.load(open(mp)); d = json.loads(self._body())
            if "label" in d: meta["label"] = str(d["label"])[:60]
            if "transcript" in d: meta["transcript"] = re.sub(r"\s+", " ", str(d["transcript"])).strip(); meta["transcript_edited"] = True
            json.dump(meta, open(mp, "w"), ensure_ascii=False, indent=1); return self._json(meta)
        self._json({"error": "not found"}, 404)

    def do_DELETE(self):
        if not self._guard(True): return
        if m := re.fullmatch(r"/api/clips/(c\d+)", urlparse(self.path).path):
            import shutil; shutil.rmtree(clip_dir(m.group(1)), ignore_errors=True); return self._json({"ok": True})
        self._json({"error": "not found"}, 404)


def janitor():
    while True:
        time.sleep(30)
        if WORKER.running and time.time() - WORKER.last > WORKER_IDLE_MIN * 60: log("freeing Ming (idle)"); WORKER.stop()
        if time.time() - STATE["last"] > IDLE_EXIT_MIN * 60: log("idle, exiting"); WORKER.stop(); os._exit(0)


def main():
    global PORT
    ap = argparse.ArgumentParser(); ap.add_argument("--port", type=int, default=PORT); ap.add_argument("--open", action="store_true"); a = ap.parse_args()
    PORT = a.port; os.makedirs(CLIPS, exist_ok=True); os.makedirs(GEN, exist_ok=True)
    threading.Thread(target=janitor, daemon=True).start()
    os.makedirs(INBOX, exist_ok=True); threading.Thread(target=inbox_watcher, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), H); srv.daemon_threads = True
    log(f"Voice Lab on http://127.0.0.1:{PORT}  (clips in {CLIPS})")
    if a.open: threading.Timer(0.8, lambda: webbrowser.open(f"http://127.0.0.1:{PORT}")).start()
    try: srv.serve_forever()
    except KeyboardInterrupt: WORKER.stop()

if __name__ == "__main__":
    main()
