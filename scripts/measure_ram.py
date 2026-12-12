"""Real memory cost of each model, as macOS sees it (phys_footprint = what Activity Monitor calls "Memory",
GPU buffers included, unlike RSS).  Usage: measure_ram.py all | stt <model> | llm <model> | combo <stt> <llm>"""
import ctypes, ctypes.util, json, os, subprocess, sys, tempfile, threading, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "server"))

libc = ctypes.CDLL(ctypes.util.find_library("c"))
class RU(ctypes.Structure):   # rusage_info_v0
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in
        ("user", "system", "pkg_idle", "intr", "pageins", "wired", "resident", "footprint", "start", "exit")]
def footprint_mb(pid=None):
    ru = RU(); libc.proc_pid_rusage(pid or os.getpid(), 0, ctypes.byref(ru)); return ru.footprint / 1048576

class Sampler(threading.Thread):
    def __init__(self): super().__init__(daemon=True); self.peak = 0; self.stop_ = False
    def run(self):
        while not self.stop_: self.peak = max(self.peak, footprint_mb()); time.sleep(0.02)

def measure(kind, stt=None, llm=None):
    import numpy as np
    import mlx.core as mx, server as S
    base = footprint_mb(); smp = Sampler(); smp.start()
    e = S.Engine(); out = {}
    clip = np.load(os.path.join(tempfile.gettempdir(), "speakai_stt_clips", "4.npy"))   # made by: bench_stt.py gen
    if stt:
        before = mx.get_active_memory(); e.run(e._transcribe, clip[:16000], "fr", {"stt_model": stt}); out["stt_weights_mb"] = round((mx.get_active_memory() - before) / 1e6)
    if llm:
        before = mx.get_active_memory(); e.run(e._load_llm, llm); out["llm_weights_mb"] = round((mx.get_active_memory() - before) / 1e6)
    out["after_load_mb"] = round(footprint_mb() - base)
    if stt: e.run(e._transcribe, clip, "fr", {"stt_model": stt})
    if llm: e.run(e.refine, "euh alors je voudrais que tu checkes la pull request de Thomas, non attends, de Marie, avant le meeting", "fr", {"llm_model": llm})
    time.sleep(0.3); smp.stop_ = True
    out["after_use_mb"] = round(footprint_mb() - base); out["peak_mb"] = round(smp.peak - base); out["base_mb"] = round(base)
    print(json.dumps(out))

def run_sub(*args):
    p = subprocess.run([sys.executable, __file__, *args], capture_output=True, text=True, env={**os.environ, "HF_HUB_DISABLE_XET": "1"})
    l = [x for x in p.stdout.splitlines() if x.startswith("{")]
    return json.loads(l[-1]) if l else {"error": p.stderr[-200:]}

if __name__ == "__main__":
    a = sys.argv[1:]
    if a[0] == "stt": measure("stt", stt=a[1])
    elif a[0] == "llm": measure("llm", llm=a[1])
    elif a[0] == "combo": measure("combo", stt=a[1], llm=a[2])
    else:
        STT = ["mlx-community/whisper-large-v3-turbo", "mlx-community/whisper-large-v3-turbo-q4", "mlx-community/whisper-small-mlx-4bit"]
        LLM = ["mlx-community/Qwen3-4B-Instruct-2507-4bit", "mlx-community/Qwen3.5-2B-MLX-4bit", "mlx-community/Qwen3-1.7B-4bit",
               "mlx-community/Qwen3.5-0.8B-8bit", "mlx-community/Qwen3.5-0.8B-OptiQ-4bit", "mlx-community/LFM2.5-1.2B-Instruct-OptiQ-4bit",
               "cserb/Spokenly-Cleanup-1-MLX-8bit"]
        res = {"stt": {m: run_sub("stt", m) for m in STT}, "llm": {m: run_sub("llm", m) for m in LLM},
               "combo": {f"{s.split('/')[-1]} + {l.split('/')[-1]}": run_sub("combo", s, l) for s, l in [
                   (STT[0], LLM[0]), (STT[1], LLM[0]), (STT[1], LLM[-1])]}}
        print(json.dumps(res, indent=1))
