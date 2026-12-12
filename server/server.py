"""SpeakAI local inference server (speech-to-text + transcript cleanup).

Runs on 127.0.0.1 only. The Swift menu-bar app records audio and calls:

    GET  /health
    POST /warmup      {"stt": true, "llm": true}   load models in the background
    POST /transcribe  ?lang=fr|en   body = float32 LE mono 16 kHz PCM
    POST /refine      {"text": "...", "lang": "fr|en"}
    POST /vocalize    {"text": "...", "lang": "fr|en"}   rewrites text so it sounds natural aloud; streams JSON lines {"text": sentence}
    POST /unload

All MLX work is funnelled through ONE worker thread (MLX streams are thread-local),
and models are unloaded after `idle_unload_minutes` of inactivity to give the RAM back.
"""
from __future__ import annotations

import argparse
import copy
import gc
import json
import os
import queue
import re
import select
import socket
import sys
import subprocess
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import numpy as np

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
CLIPS_DIR = os.path.join(ROOT, "voices", "clips")
GEN_DIR = os.path.join(ROOT, "voices", "generated")
TTS_PY = os.path.join(ROOT, ".venv-tts", "bin", "python")
TTS_WORKER = os.path.join(ROOT, "voicelab", "synth_worker.py")

DEFAULTS = {
    "stt_model": "mlx-community/whisper-large-v3-turbo-q4",
    "llm_model": "mlx-community/Qwen3-4B-Instruct-2507-4bit",
    "refine_enabled": True,
    "idle_unload_minutes": 10,
    "vocabulary": [],
    "port": 47615,
    "tts_idle_minutes": 5,
}

CONFIG_PATH = ""


def load_config() -> dict:
    cfg = dict(DEFAULTS)
    try:
        with open(CONFIG_PATH) as f:
            cfg.update(json.load(f))
    except Exception:
        pass
    return cfg


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- STT

# Whisper loves to hallucinate these on silence / noise.
HALLUCINATIONS = [
    r"sous-titr\w+.*", r"merci d'avoir regardé.*", r"merci à tous.*", r"abonne\w* vous.*",
    r"thanks for watching.*", r"thank you for watching.*", r"please subscribe.*",
    r"subtitles by.*", r"amara\.org.*", r"^\W*(you|merci|thank you)\W*$",
]
HALLUCINATION_RE = re.compile("|".join(HALLUCINATIONS), re.I)

PROMPTS = {
    "fr": (
        "Transcription d'un message dicté en français, avec des anglicismes et du vocabulaire "
        "technique anglais : prompt, agent, workflow, feedback, meeting, deadline, commit, "
        "pull request, deploy, backend, frontend, API, LLM, Claude."
    ),
    "en": (
        "Transcription of a dictated message in English, with technical vocabulary: prompt, agent, "
        "workflow, commit, pull request, deploy, backend, frontend, API, LLM, Claude."
    ),
}


# --------------------------------------------------------------------------- Natural reading: text preparation

# "Make it naturally vocal" needs a general instruction-following LLM. The dictation model is reused when it is one;
# cleanup-only models (Spokenly) can't follow the instructions, so this one is loaded instead.
VOCAL_FALLBACK_LLM = "mlx-community/Qwen3-4B-Instruct-2507-4bit"


def is_cleanup_only(model: str) -> bool:
    return "cleanup-1" in model.lower()


def vocal_model(cfg: dict) -> str:
    return VOCAL_FALLBACK_LLM if is_cleanup_only(cfg["llm_model"]) else cfg["llm_model"]


# Anything that reads badly aloud: markup, code, symbols, URLs, identifiers, emojis, abbreviations.
_VISUAL = re.compile(
    r"[`*_#|<>{}\[\]=\\~^/+&@$§→←↔⇒➜•●◦▪■✓✔✗✘\u2600-\u27bf\U0001f000-\U0001faff]|\w\(\)|[a-zà-ÿ][A-Z]|\w\.\w*[a-z]{2}"
    r"|\d(?:ms|[kKMG]?B|px|s|h)\b|^\s*(?:[-–—]|\d+[.)])\s|\b(?:e\.g|i\.e|cf|vs)\b", re.M)
_FENCE = re.compile(r"^[ \t]*(```|~~~)[^\n]*\n(.*?)(?:^[ \t]*\1[ \t]*$|\Z)", re.M | re.S)
BLOCK_CHARS = 900


def is_plain(par: str) -> bool:
    """Ordinary prose that can be read exactly as written."""
    lines = [l.strip() for l in par.splitlines() if l.strip()]
    if not lines or _VISUAL.search(par) or not re.search(r"[.!?…][\"'»”’)]*$", lines[-1]):
        return False
    # several lines are fine only when they look like hard-wrapped prose, not like a list without bullets
    return all(len(l) >= 55 for l in lines[:-1])


def _paragraphs(text: str) -> list:
    """Paragraphs, with each fenced code block kept whole (and shortened: we only need to describe it)."""
    out, pos = [], 0

    def prose(t):
        for par in re.split(r"\n\s*\n", t):
            par = par.strip("\n")
            while len(par) > BLOCK_CHARS:            # huge paragraph / list: cut at a line, else a sentence, else a space
                cut = max(par.rfind("\n", 0, BLOCK_CHARS), par.rfind(". ", 0, BLOCK_CHARS))
                cut = cut if cut > 200 else par.rfind(" ", 0, BLOCK_CHARS)
                cut = cut if cut > 0 else BLOCK_CHARS
                out.append(par[:cut + 1].strip("\n")); par = par[cut + 1:]
            if par.strip():
                out.append(par)

    for m in _FENCE.finditer(text):
        prose(text[pos:m.start()])
        code = m.group(0).strip()
        out.append(code if len(code) <= 1100 else code[:800] + "\n…\n" + code[-200:])
        pos = m.end()
    prose(text[pos:])
    return out


def split_blocks(text: str) -> list:
    """[(needs_rewrite, block)]: neighbouring paragraphs of the same kind are grouped so the LLM sees an intro with its list / code."""
    blocks = []
    for par in _paragraphs(text.replace("\r\n", "\n")):
        visual = not is_plain(par)
        if blocks and blocks[-1][0] == visual:
            prev = blocks[-1][1]
            dangling = re.search(r"(:|^#+ [^\n]*)\s*$", prev)      # a heading or "as follows:" stays with what it introduces
            if len(prev) + len(par) <= BLOCK_CHARS or (dangling and len(prev) < BLOCK_CHARS // 2):
                blocks[-1] = (visual, prev + "\n\n" + par)
                continue
        blocks.append((visual, par))
    return blocks


def sentences(text: str) -> list:
    return [x for x in (re.sub(r"\s+", " ", p).strip() for p in re.split(r"(?<=[.!?…])\s+|\n\s*\n", text)) if x]


def shorten_links(text: str) -> str:
    """[title](url) -> title, bare URL -> site name: nobody wants to hear a URL."""
    text = re.sub(r"!?\[([^\]]*)\]\([^)\s]*[^)]*\)", r"\1", text)
    return re.sub(r"https?://(?:www\.)?([\w.-]*\w)(?:[:/?#][^\s)>\]\"'»]*)?", r"\1", text)


def strip_visual(text: str) -> str:
    """Removes whatever markup is left (also the rule-based fallback when the LLM fails)."""
    text = shorten_links(text)
    text = re.sub(r"^\s*(?:#{1,6}|[-*•>]|\d+[.)])\s+", "", text, flags=re.M)
    text = re.sub(r"\s*(?:→|⇒|➜|->|=>)\s*", ", ", text)
    text = re.sub(r"(?<!\w)_(.+?)_(?!\w)", r"\1", text)
    text = re.sub(r"(?<=\w)\(\)", "", text)                         # load_config() -> load config
    text = re.sub(r"(?<=\w)_+(?=\w)", " ", text)
    return re.sub(r"[`*|]|(?<!\w)#|[\u2600-\u27bf\ufe0f\U0001f000-\U0001faff]", "", text)


_NUMBER = re.compile(r"\d+(?:[.,:]\d+)*")


def number_guard(tok, source: str):
    """Logits processor: the model may only write numbers that exist in the source. A small model sometimes
    garbles a figure (2.8 -> 6.8), and a listener has no way to notice."""
    import mlx.core as mx

    digit_ids = [tok.encode(str(d), add_special_tokens=False) for d in range(10)]
    if any(len(i) != 1 for i in digit_ids):          # tokenizer without single-digit tokens: can't constrain
        return None
    digit_ids = [i[0] for i in digit_ids]
    allowed = set()
    for num in _NUMBER.findall(source):
        allowed |= {num, num.replace(",", "."), num.replace(".", ","), re.sub(r"[.,]", "", num)}

    def process(tokens, logits):
        tail = re.search(r"\d+(?:[.,:]\d+)*[.,:]?$", tok.decode(tokens[-16:].tolist()))
        cur = tail.group(0) if tail else ""
        banned = [digit_ids[d] for d in range(10) if not any(a.startswith(cur + str(d)) for a in allowed)]
        if banned:
            logits[:, mx.array(banned)] = -float("inf")
        return logits
    return process


def rule_based_speech(block: str, lang: str) -> list:
    code = "Il y a ici un extrait de code." if lang == "fr" else "There is a code snippet here."
    text = _FENCE.sub("\n" + code + "\n", block)
    lines = [l.strip() for l in strip_visual(text).splitlines() if re.search(r"\w", l)]
    return sentences(" ".join(l if re.search(r"[.!?…:,;]$", l) else l + "." for l in lines))


class Engine:
    def __init__(self):
        self.pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
        self.llm = None
        self.llm_id = None
        self.tok = None
        self.stt_id = None
        self.last_use = time.time()
        self.lock = threading.Lock()
        self._active_examples = True
        self.stt_mb = 0   # memory the loaded models hold (MLX active memory delta at load time)
        self.llm_mb = 0
        self._active_prompt = None   # custom system prompt currently baked into the prefix cache (None = default)
        self._prefix_cache = None
        self._prefix_ids = []
        self.vocal = None            # natural-reading LLM (the same object as self.llm when dictation uses that model)
        self.vocal_tok = None
        self.vocal_id = None
        self.vocal_mb = 0            # 0 when shared with dictation
        self._vocal_cache, self._vocal_ids = None, []

    # ---- run on the MLX worker thread
    def run(self, fn, *a, **kw):
        return self.pool.submit(fn, *a, **kw).result()

    def touch(self):
        self.last_use = time.time()

    # ---- STT
    def _load_stt(self, model: str):
        import mlx_whisper
        from mlx_whisper.transcribe import ModelHolder
        import mlx.core as mx

        if self.stt_id == model and ModelHolder.model is not None:
            return
        t = time.time()
        before = mx.get_active_memory()
        # Warm up with 1s of silence: compiles kernels and loads weights.
        mlx_whisper.transcribe(np.zeros(16000, dtype=np.float32), path_or_hf_repo=model, verbose=None)
        self.stt_mb = max(0, round((mx.get_active_memory() - before) / 1e6))
        self.stt_id = model
        log(f"stt ready ({model}) in {time.time() - t:.1f}s")

    def _transcribe(self, audio: np.ndarray, lang: str, cfg: dict) -> dict:
        import mlx_whisper

        self._load_stt(cfg["stt_model"])
        vocab = cfg.get("vocabulary") or []
        prompt = PROMPTS.get(lang, "")
        if vocab:
            prompt += " " + ", ".join(vocab) + "."
        t = time.time()
        res = mlx_whisper.transcribe(
            audio,
            path_or_hf_repo=cfg["stt_model"],
            language=lang,
            task="transcribe",
            temperature=0.0,
            condition_on_previous_text=False,
            initial_prompt=prompt,
            no_speech_threshold=0.5,
            compression_ratio_threshold=2.2,
            verbose=None,
        )
        text = " ".join(s["text"].strip() for s in res.get("segments", []) if s.get("no_speech_prob", 0) < 0.8)
        text = re.sub(r"\s+", " ", text).strip()
        if HALLUCINATION_RE.fullmatch(text) or text.lower().strip(" .") in {p.lower().strip(" .") for p in PROMPTS.values()}:
            text = ""
        # If the model just echoed the prompt, drop it.
        if prompt and text and text in prompt and len(text.split()) > 6:
            text = ""
        return {"text": text, "ms": int((time.time() - t) * 1000)}

    # ---- LLM refine
    # Single source of truth, shared with the Settings window (which shows it and offers "Reset").
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "default_prompt.txt"), encoding="utf-8") as _f:
        SYSTEM = _f.read().strip()
    SHOTS = [
        ("<transcript>hmm alors je voudrais euh envoyer le, le rapport à Paul, non attends, à Marie avant vendredi</transcript>",
         "Je voudrais envoyer le rapport à Marie avant vendredi."),
        ("<transcript>so can you uh refactor the, the login function and um, oh no wait I meant the signup function, and add some tests</transcript>",
         "Can you refactor the signup function and add some tests?"),
        ("<transcript>peux-tu checker le pull request euh de Thomas et me faire un feedback rapide sur le backend</transcript>",
         "Peux-tu checker la pull request de Thomas et me faire un feedback rapide sur le backend ?"),
        ("<transcript>Euuuh... alors... hmmm... on va devoir euh... déployer le, le hotfix en... en prod, enfin non... en staging d'abord... et euh... avant la deadline</transcript>",
         "On va devoir déployer le hotfix en staging d'abord, avant la deadline."),
        ("<transcript>Hmm... tu peux euh... m'envoyer le compte rendu de... de mardi... euh non pardon, de mercredi ?</transcript>",
         "Tu peux m'envoyer le compte rendu de mercredi ?"),
        ("<transcript>Uhh... okay so... um... let's... let's push the build on... hmm... Friday... or actually Thursday... you know... after the, the daily sync</transcript>",
         "Let's push the build on Thursday, after the daily sync."),
    ]

    def _load_llm(self, model: str):
        if self.llm is not None and self.llm_id == model:
            return
        from mlx_lm import load
        import mlx.core as mx
        t = time.time()
        before = mx.get_active_memory()
        if self.vocal_id == model:      # already in memory for natural reading: share it
            self.llm, self.tok = self.vocal, self.vocal_tok
        else:
            self.llm, self.tok = load(model)
        self.llm_id = model
        # Dedicated cleanup models (Spokenly Cleanup 1) were trained on their own `key: value` prompt: no system prompt.
        self.spokenly = is_cleanup_only(model)
        self._prefix_cache, self._prefix_ids = None, []
        if not self.spokenly:
            self._build_prefix_cache()
        # Warm up (compiles kernels).
        self._refine("hmm test euh bonjour", "fr", warm=True)
        self.llm_mb = max(0, round((mx.get_active_memory() - before) / 1e6))
        if self.vocal is self.llm:
            self.llm_mb, self.vocal_mb = self.llm_mb + self.vocal_mb, 0
        log(f"llm ready ({model}) in {time.time() - t:.1f}s")

    def _messages(self, text: str):
        msgs = [{"role": "system", "content": self._active_prompt or self.SYSTEM}]
        for u, a in (self.SHOTS if self._active_examples else []):
            msgs += [{"role": "user", "content": u}, {"role": "assistant", "content": a}]
        msgs.append({"role": "user", "content": f"<transcript>{text}</transcript>"})
        return msgs

    def _tokens(self, msgs, gen: bool, tok=None):
        tok = tok or self.tok
        try:  # hybrid-thinking models (Qwen3 / 3.5): force the non-thinking template
            ids = tok.apply_chat_template(msgs, add_generation_prompt=gen, tokenize=True, enable_thinking=False)
        except TypeError:
            ids = tok.apply_chat_template(msgs, add_generation_prompt=gen, tokenize=True)
        if isinstance(ids, dict) or hasattr(ids, "input_ids"):
            ids = ids["input_ids"]
        return list(ids)

    def _build_prefix_cache(self):
        self._prefix_cache, self._prefix_ids = self._make_prefix(self.llm, self.tok, self._messages)

    def _make_prefix(self, llm, tok, messages):
        """KV-cache the static part (system prompt + few-shots) once; every call then only prefills the new text.
        Model-agnostic: the prefix is the longest token run shared by two prompts with different texts."""
        import mlx.core as mx
        from mlx_lm.models.cache import make_prompt_cache

        try:
            p1 = self._tokens(messages("Alpha bravo charlie"), gen=True, tok=tok)
            p2 = self._tokens(messages("zulu yankee xray"), gen=True, tok=tok)
            n = 0
            while n < min(len(p1), len(p2)) and p1[n] == p2[n]:
                n += 1
            n -= 2  # safety margin against merges at the boundary
            if n < 32:
                return None, []
            ids = p1[:n]
            pc = make_prompt_cache(llm)
            llm(mx.array(ids)[None], cache=pc)
            mx.eval([c.state for c in pc])
            return pc, ids
        except Exception as e:  # noqa: BLE001
            log("prefix cache disabled:", repr(e))
            return None, []

    # Rule-based pass for models that only learned *content* cleanup: strip pure-noise tokens deterministically.
    _FILLER = re.compile(
        r"(?<![\wÀ-ÿ'])(?:e+u+h+|h+e+u+h*|e+u{2,}h*|h+m+|m{2,}h*|m+h+m*|u+h+m*|u+m{1,}|a+h{2,}|e+r+m+)(?![\wÀ-ÿ'])[\s,;.…-]*", re.I)

    @classmethod
    def _prefilter(cls, text: str) -> str:
        text = re.sub(r"\s*(?:\.{2,}|…)\s*", " ", text)           # ellipses are just pauses
        text = cls._FILLER.sub(" ", text)
        text = re.sub(r"\b(\w+)(?:[\s,]+\1\b)+", r"\1", text, flags=re.I)   # stutters: "le, le" -> "le"
        return re.sub(r"\s+", " ", text).strip()

    def _refine(self, text: str, lang: str, warm: bool = False) -> dict:
        from mlx_lm import generate
        from mlx_lm.sample_utils import make_sampler

        t = time.time()
        if getattr(self, "spokenly", False):
            text = self._prefilter(text)
            msgs = [{"role": "user", "content": f"text: {text}"}]
        else:
            msgs = self._messages(text)
        prompt_ids = self._tokens(msgs, gen=True)
        cache, suffix = None, prompt_ids
        n = len(self._prefix_ids)
        if self._prefix_cache is not None and prompt_ids[:n] == self._prefix_ids:
            cache, suffix = copy.deepcopy(self._prefix_cache), prompt_ids[n:]

        max_tokens = min(400, int(len(self.tok.encode(text)) * 1.4) + 24)
        out = generate(
            self.llm, self.tok, prompt=suffix, max_tokens=max_tokens,
            sampler=make_sampler(temp=0.0), prompt_cache=cache, verbose=False,
        )
        out = re.sub(r"<think>.*?</think>", "", out, flags=re.S)
        out = re.sub(r"</?transcript>", "", out).strip()
        return {"text": out, "ms": int((time.time() - t) * 1000)}

    def refine(self, text: str, lang: str, cfg: dict) -> dict:
        self._load_llm(cfg["llm_model"])
        custom = (cfg.get("system_prompt") or "").strip() or None
        examples = bool(cfg.get("use_examples", True))
        if (custom, examples) != (self._active_prompt, self._active_examples):   # edited in Settings: rebuild the cached prefix
            self._active_prompt, self._active_examples = custom, examples
            if not getattr(self, "spokenly", False):
                self._build_prefix_cache()
        r = self._refine(text, lang)
        out = r["text"]
        # Guardrails: fall back to the raw transcript if the model went off the rails.
        n_in, n_out = len(text), len(out)
        bad = (
            not out
            or n_out > n_in * 1.6 + 20
            or n_out < n_in * 0.15
            or re.match(r"^(voici|here is|here's|sure|bien sûr|certainly)\b", out, re.I)
        )
        if bad:
            log(f"refine rejected: {out!r}")
            return {"text": text, "ms": r["ms"], "fallback": True}
        return {"text": out, "ms": r["ms"], "fallback": False}

    # ---- Natural reading ("Make it naturally vocal")
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "vocal_prompt.txt"), encoding="utf-8") as _f:
        VOCAL_SYSTEM = _f.read().strip()
    VOCAL_SHOTS = [
        ("en", "## What changed\n\n- **auth.py**: `check_token()` now rejects expired tokens\n- **README**: documents the new flag (~2 min read)\n\n"
               "```bash\npip install -r requirements.txt\npytest tests/auth -q\n```\n\nDetails: https://docs.acme.io/auth/v3#tokens",
         "Here's what changed. First, in the auth file, the check token function now rejects expired tokens. Then, the readme documents the new flag, "
         "which is about a 2 minute read. There's also a short set of commands that installs the dependencies and runs the auth tests. "
         "You'll find the details in the Acme documentation."),
        ("fr", "### À faire\n\n1. Relire la PR #87 → feedback à Paul\n2. Mettre à jour `config.yaml` (cf. le ticket)\n\n"
               "```python\ndef total(items):\n    return sum(i.price for i in items)\n```\n\n⚠️ Le build prend ~15 min.",
         "Voici ce qu'il reste à faire. D'abord, relire la pull request 87 et faire un feedback à Paul. Ensuite, mettre à jour le fichier de config, comme indiqué dans le ticket. "
         "Il y a aussi une petite fonction Python qui calcule le prix total d'une liste d'articles. Attention, le build prend environ 15 minutes."),
        ("en", "Write me a SQL query for this:\n- top 5 customers\n- by revenue, last 30 days",
         "Write me a SQL query for this: the top 5 customers by revenue, over the last 30 days."),
        ("fr", "| Offre | Prix | Stockage |\n|---|---|---|\n| Solo | 5 €/mois | 10 GB |\n| Équipe | 12 €/mois | 100 GB |",
         "Il y a deux offres. La formule Solo coûte 5 euros par mois avec 10 gigas de stockage, et la formule Équipe coûte 12 euros par mois avec 100 gigas."),
        ("en", "```ts\nexport async function fetchAll(urls: string[]) {\n  const out = [];\n  for (const u of urls) {\n    const r = await fetch(u);\n"
               "    if (!r.ok) throw new Error(u);\n    out.push(await r.json());\n  }\n  return out;\n}\n```",
         "There's a TypeScript function that downloads a list of URLs one by one and returns their JSON content."),
        ("fr", "Tu peux me corriger `parse_date()` ?\n- elle plante sur les dates vides\n- ajoute un test",
         "Tu peux me corriger la fonction parse date ? Elle plante sur les dates vides, et il faut aussi ajouter un test."),
    ]

    def _vocal_messages(self, text: str, lang: str = "en"):
        def user(l, t):
            return {"role": "user", "content": f"<passage>\n{shorten_links(t)}\n</passage>\nSay it in {'French' if l == 'fr' else 'English'}."}
        msgs = [{"role": "system", "content": self.VOCAL_SYSTEM}]
        for l, u, a in self.VOCAL_SHOTS:
            msgs += [user(l, u), {"role": "assistant", "content": a}]
        return msgs + [user(lang, text)]

    def _load_vocal(self, model: str):
        if self.vocal is not None and self.vocal_id == model:
            return
        from mlx_lm import load
        import mlx.core as mx
        t = time.time()
        self.vocal = self.vocal_tok = self.vocal_id = self._vocal_cache = None   # frees a previous model first
        before = mx.get_active_memory()
        shared = self.llm is not None and self.llm_id == model
        self.vocal, self.vocal_tok = (self.llm, self.tok) if shared else load(model)
        self.vocal_id = model
        self._vocal_cache, self._vocal_ids = self._make_prefix(self.vocal, self.vocal_tok, self._vocal_messages)
        mb = max(0, round((mx.get_active_memory() - before) / 1e6))
        if shared:
            self.llm_mb, self.vocal_mb = self.llm_mb + mb, 0
        else:
            self.vocal_mb = mb
        log(f"natural-reading llm ready ({model}{', shared with dictation' if shared else ''}) in {time.time() - t:.1f}s")

    def _vocal_block(self, block: str, lang: str, cfg: dict, cancelled, emit):
        """Rewrites one block on the MLX thread, calling emit(sentence) as soon as each sentence is complete."""
        from mlx_lm import stream_generate
        from mlx_lm.sample_utils import make_sampler

        if cancelled():
            return
        self._load_vocal(vocal_model(cfg))
        ids = self._tokens(self._vocal_messages(block, lang), gen=True, tok=self.vocal_tok)
        cache, n = None, len(self._vocal_ids)
        if self._vocal_cache is not None and ids[:n] == self._vocal_ids:
            cache, ids = copy.deepcopy(self._vocal_cache), ids[n:]
        limit = min(700, int(len(self.vocal_tok.encode(block)) * 1.4) + 60)
        guard = number_guard(self.vocal_tok, block)
        buf, seen, finish = "", set(), None

        def push(s: str) -> bool:
            s = re.sub(r"\s+", " ", strip_visual(re.sub(r"</?passage>", "", s))).strip()
            if not re.search(r"\w", s):
                return True
            if s in seen:             # the model is looping
                return False
            seen.add(s); emit(s)
            return True

        for r in stream_generate(self.vocal, self.vocal_tok, prompt=ids, max_tokens=limit, sampler=make_sampler(temp=0.0), prompt_cache=cache,
                                 logits_processors=[guard] if guard else None):
            if cancelled():
                return
            buf += r.text; finish = r.finish_reason
            parts = re.split(r"(?<=[.!?…])\s+|\n+", buf)
            for s in parts[:-1]:
                if not push(s):
                    return
            buf = parts[-1]
            if len(buf) > 180 and (cut := max(buf.rfind(", "), buf.rfind("; "))) > 80:   # run-on sentence: don't keep the listener waiting
                if not push(buf[:cut + 1]):
                    return
                buf = buf[cut + 2:]
        if finish != "length" or not seen:      # an unfinished last sentence is dropped, unless it is all we have
            push(buf)

    def vocalize(self, text: str, lang: str, cfg: dict, cancelled):
        """Yields sentences ready to be spoken. Clean prose passes through untouched; the rest is rewritten by the LLM."""
        for visual, block in split_blocks(text):
            if cancelled():
                return
            if not visual:
                yield from sentences(block)
                continue
            q, t, count = queue.Queue(), time.time(), 0

            def job(block=block, q=q):
                try:
                    self._vocal_block(block, lang, cfg, cancelled, q.put)
                except Exception as e:  # noqa: BLE001
                    log("vocalize error", repr(e))
                finally:
                    q.put(None)

            self.touch()
            self.pool.submit(job)
            while (s := q.get()) is not None:
                if not count:
                    log(f"vocalize[{lang}] first sentence after {time.time() - t:.1f}s")
                count += 1
                yield s
            self.touch()
            if cancelled():
                return
            log(f"vocalize[{lang}] {len(block)} chars -> {count} sentences in {time.time() - t:.1f}s")
            if not count:
                yield from rule_based_speech(block, lang)

    # ---- lifecycle
    def warmup(self, stt: bool, llm: bool):
        cfg = load_config()

        def job():
            try:
                if stt:
                    self._load_stt(cfg["stt_model"])
                if llm and cfg.get("refine_enabled", True):
                    self._load_llm(cfg["llm_model"])
            except Exception as e:  # noqa: BLE001
                log("warmup error", repr(e))

        self.pool.submit(job)

    def unload(self):
        def job():
            try:
                from mlx_whisper.transcribe import ModelHolder
                import mlx.core as mx

                ModelHolder.model = None
                ModelHolder.model_path = None
                self.llm = self.tok = self.llm_id = self.stt_id = None
                self.stt_mb = self.llm_mb = 0
                self._prefix_cache = None
                self.vocal = self.vocal_tok = self.vocal_id = self._vocal_cache = None
                self.vocal_mb = 0
                gc.collect()
                (getattr(mx, "clear_cache", None) or mx.metal.clear_cache)()
                log("models unloaded")
            except Exception as e:  # noqa: BLE001
                log("unload error", repr(e))

        self.pool.submit(job)

    def idle_watch(self):
        while True:
            time.sleep(15)
            mins = load_config().get("idle_unload_minutes", 10)
            tmins = load_config().get("tts_idle_minutes", 5)
            if tmins and TTS.running and time.time() - TTS.last > tmins * 60:
                TTS.stop()
            loaded = self.llm is not None or self.stt_id is not None or self.vocal is not None
            if mins and loaded and time.time() - self.last_use > mins * 60:
                self.unload()
                self.touch()


try:  # don't let MLX hoard freed buffers: gives RAM back to macOS sooner
    import mlx.core as _mx
    (getattr(_mx, "set_cache_limit", None) or _mx.metal.set_cache_limit)(256 * 1024 * 1024)
except Exception:  # noqa: BLE001
    pass

ENGINE = Engine()


# --------------------------------------------------------------------------- TTS (cloned voices, Ming-3.0)
import ctypes, ctypes.util, struct
from scipy.io import wavfile

_libc = ctypes.CDLL(ctypes.util.find_library("c"))
class _RU(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(n, ctypes.c_uint64) for n in ("user", "system", "pkg", "intr", "pageins", "wired", "resident", "footprint", "start", "exit")]

def footprint_mb(pid: int) -> int:
    r = _RU()
    return round(r.footprint / 1048576) if _libc.proc_pid_rusage(pid, 0, ctypes.byref(r)) == 0 else 0


def clip_ref(voice: str):
    """'clone:c01' → (reference wav, exact transcript) from the Voice Lab library (voices/clips/<id>/)."""
    m = re.fullmatch(r"clone:(c\d+)", voice or "")
    if not m:
        raise ValueError(f"not a cloned voice: {voice!r}")
    d = os.path.join(CLIPS_DIR, m.group(1))
    meta = json.load(open(os.path.join(d, "meta.json")))
    return os.path.join(d, "audio.wav"), meta["transcript"].strip()


def chunk_text(text: str, first: int = 140, maxlen: int = 170) -> list:
    """Sentence-aware chunks of similar length (synthesis runs at ~0.9x real time, so a chunk is ready just as the previous one ends)."""
    parts = []
    for s in re.split(r"(?<=[.!?…])\s+|\n+", text.strip()):
        s = s.strip()
        if not s:
            continue
        while len(s) > maxlen:                       # very long sentence: cut at a comma, else at a space
            cut = max(s.rfind(c, 0, maxlen) for c in (",", ";", ":"))
            cut = cut if cut > maxlen // 3 else s.rfind(" ", 0, maxlen)
            cut = cut if cut > 0 else maxlen
            parts.append(s[:cut + 1].strip()); s = s[cut + 1:].strip()
        if s:
            parts.append(s)
    chunks, cur = [], ""
    for s in parts:
        limit = first if not chunks else maxlen
        if cur and len(cur) + 1 + len(s) > limit:
            chunks.append(cur); cur = s
        else:
            cur = f"{cur} {s}".strip()
    if cur:
        chunks.append(cur)
    return chunks


class TtsManager:
    """Ming-3.0 runs in its own process (.venv-tts): loaded on demand, unloaded after `tts_idle_minutes`."""

    def __init__(self):
        self.p = None
        self.lock = threading.Lock()
        self.last = time.time()
        self.epoch = 0          # bumped by each new request so a superseded stream stops early

    @property
    def running(self) -> bool:
        return self.p is not None and self.p.poll() is None

    def mb(self) -> int:
        return footprint_mb(self.p.pid) if self.running else 0

    def _start(self):
        os.makedirs(os.path.join(ROOT, "voices"), exist_ok=True)
        logf = open(os.path.join(ROOT, "voices", "worker.log"), "a")
        self.p = subprocess.Popen([TTS_PY, "-u", TTS_WORKER], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=logf, text=True,
                                  env={**os.environ, "HF_HUB_DISABLE_XET": "1"})
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError("voice engine died while loading (see voices/worker.log)")
            if line.startswith("{") and json.loads(line).get("ready"):
                log("tts worker ready", json.loads(line))
                return

    def request(self, req: dict) -> dict:
        with self.lock:
            if not self.running:
                self._start()
            self.last = time.time()
            self.p.stdin.write(json.dumps(req, ensure_ascii=False) + "\n"); self.p.stdin.flush()
            while True:
                line = self.p.stdout.readline()
                if not line:
                    raise RuntimeError("voice engine died (see voices/worker.log)")
                if line.startswith("{"):
                    self.last = time.time()
                    return json.loads(line)

    def stop(self):
        with self.lock:
            if self.running:
                self.p.terminate()
                log("tts worker stopped")
            self.p = None

    def render(self, text: str, lang: str, voice: str, speed: float, out: str) -> dict:
        ref_wav, ref_txt = clip_ref(voice)
        return self.request({"id": os.path.basename(out), "text": text, "lang": lang, "ref_wav": ref_wav, "ref_txt": ref_txt, "out": out, "speed": speed})

    def warmup(self, voice: str):
        def job():
            try:
                os.makedirs(GEN_DIR, exist_ok=True)
                tmp = os.path.join(GEN_DIR, f".warm-{uuid.uuid4().hex[:6]}.wav")
                r = self.render("Hello.", "en", voice, 1.0, tmp)
                log("tts warmup", r)
                if os.path.exists(tmp):
                    os.remove(tmp)
            except Exception as e:  # noqa: BLE001
                log("tts warmup error", repr(e))
        threading.Thread(target=job, daemon=True).start()


TTS = TtsManager()


# --------------------------------------------------------------------------- HTTP

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):  # quiet
        pass

    def _ok(self) -> bool:
        # Blocks browsers / DNS-rebinding: only our app sends this header.
        if self.headers.get("X-SpeakAI") != "1":
            self._json({"error": "forbidden"}, 403)
            return False
        return True

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self) -> bytes:
        n = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(n) if n else b""

    def _client_gone(self) -> bool:
        """True once the app has closed the connection (reading stopped): lets us abandon the LLM work right away."""
        try:
            r, _, _ = select.select([self.connection], [], [], 0)
            return bool(r) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except OSError:
            return True

    def _vocalize_stream(self, d: dict):
        text, lang = str(d.get("text", "")).strip(), str(d.get("lang", "en"))[:2]
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson; charset=utf-8")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            for s in ENGINE.vocalize(text[:20000], lang, load_config(), self._client_gone):
                self.wfile.write(json.dumps({"text": s}, ensure_ascii=False).encode() + b"\n"); self.wfile.flush()
            self.wfile.write(b'{"end": true}\n'); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            log("vocalize stream: client closed (stopped reading)")

    def _natural_chunks(self, text: str, lang: str, stop: threading.Event):
        """Speech chunks for the cloned voice, while the LLM keeps rewriting the rest of the text in the background."""
        q = queue.Queue()

        def produce():
            try:
                for s in ENGINE.vocalize(text, lang, load_config(), lambda: stop.is_set() or self._client_gone()):
                    q.put(s)
            except Exception as e:  # noqa: BLE001
                log("vocalize error", repr(e))
            finally:
                q.put(None)

        threading.Thread(target=produce, daemon=True).start()
        buf, ended = "", False
        while True:
            while not ended and (not buf or not q.empty()):
                s = q.get()
                if s is None:
                    ended = True
                else:
                    buf = f"{buf} {s}".strip()
            if not buf:
                return
            chunks = chunk_text(buf)
            buf = " ".join(chunks[1:])
            yield chunks[0]

    def _tts_stream(self, d: dict):
        """Streams synthesized audio chunk by chunk: frames of <type:u8><sample_rate:u32><n_samples:u32> + float32 mono PCM.
        type 0 = audio, 1 = end, 2 = error (n_samples = length of the utf-8 message that follows)."""
        text, lang, voice = str(d.get("text", "")).strip(), str(d.get("lang", "en"))[:2], d.get("voice", "")
        speed = float(d.get("rate", 1.0))
        try:
            clip_ref(voice)
        except Exception as e:  # noqa: BLE001
            return self._json({"error": str(e)}, 400)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        TTS.epoch += 1
        mine = TTS.epoch
        os.makedirs(GEN_DIR, exist_ok=True)
        stop = threading.Event()
        try:
            for i, ch in enumerate(self._natural_chunks(text[:20000], lang, stop) if d.get("natural") else chunk_text(text[:20000])):
                if TTS.epoch != mine:               # a newer request took over
                    return
                tmp = os.path.join(GEN_DIR, f".stream-{uuid.uuid4().hex[:8]}.wav")
                t = time.time()
                r = TTS.render(ch, lang, voice, speed, tmp)
                if not r.get("ok"):
                    msg = (r.get("error") or "synthesis failed").encode()
                    self.wfile.write(struct.pack("<BII", 2, 0, len(msg)) + msg); self.wfile.flush()
                    return
                sr, a = wavfile.read(tmp); os.remove(tmp)
                a = (a.astype(np.float32) / 32768.0) if a.dtype == np.int16 else a.astype(np.float32)
                log(f"tts chunk {i}: {len(ch)} chars -> {len(a)/sr:.1f}s audio in {time.time()-t:.1f}s")
                self.wfile.write(struct.pack("<BII", 0, int(sr), len(a)) + a.astype("<f4").tobytes()); self.wfile.flush()
            self.wfile.write(struct.pack("<BII", 1, 0, 0)); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            log("tts stream: client closed (stopped reading)")
        finally:
            stop.set()

    def do_GET(self):
        if not self._ok():
            return
        if urlparse(self.path).path == "/health":
            self._json({
                "status": "ok",
                "stt_loaded": ENGINE.stt_id is not None,
                "llm_loaded": ENGINE.llm is not None,
                "tts_loaded": TTS.running,
                "tts_mb": TTS.mb(),
                "stt_mb": ENGINE.stt_mb,
                "llm_mb": ENGINE.llm_mb,
                "vocal_loaded": ENGINE.vocal is not None,
                "vocal_mb": ENGINE.vocal_mb,
                "pid": os.getpid(),
            })
        else:
            self._json({"error": "not found"}, 404)

    def do_POST(self):
        if not self._ok():
            return
        u = urlparse(self.path)
        q = parse_qs(u.query)
        try:
            if u.path == "/transcribe":
                lang = (q.get("lang", ["en"])[0])[:2]
                raw = self._body()
                audio = np.frombuffer(raw, dtype="<f4").copy()
                ENGINE.touch()
                cfg = load_config()
                r = ENGINE.run(ENGINE._transcribe, audio, lang, cfg)
                ENGINE.touch()
                log(f"transcribe[{lang}] {len(audio)/16000:.1f}s audio -> {r['ms']}ms: {r['text']!r}")
                self._json(r)
            elif u.path == "/refine":
                data = json.loads(self._body() or b"{}")
                ENGINE.touch()
                cfg = load_config()
                r = ENGINE.run(ENGINE.refine, data.get("text", ""), data.get("lang", "en"), cfg)
                ENGINE.touch()
                log(f"refine {r['ms']}ms{' (fallback)' if r.get('fallback') else ''}: {r['text']!r}")
                self._json(r)
            elif u.path == "/vocalize":
                self._vocalize_stream(json.loads(self._body() or b"{}"))
            elif u.path == "/warmup":
                data = json.loads(self._body() or b"{}")
                ENGINE.touch()
                ENGINE.warmup(data.get("stt", True), data.get("llm", True))
                self._json({"status": "loading"})
            elif u.path == "/unload":
                ENGINE.unload()
                TTS.stop()
                self._json({"status": "unloading"})
            elif u.path == "/tts/warmup":
                data = json.loads(self._body() or b"{}")
                clip_ref(data.get("voice", ""))            # validates
                TTS.warmup(data["voice"])
                self._json({"status": "loading"})
            elif u.path == "/tts":
                self._tts_stream(json.loads(self._body() or b"{}"))
            elif u.path == "/tts/render":
                d = json.loads(self._body() or b"{}")
                out = os.path.realpath(d["out"])
                if not out.startswith(os.path.realpath(GEN_DIR) + os.sep):
                    return self._json({"error": "bad output path"}, 400)
                t0 = time.time(); TTS.epoch += 1
                audio = []
                for ch in chunk_text(str(d["text"])[:2000]):
                    tmp = out + f".{uuid.uuid4().hex[:4]}.part.wav"
                    r = TTS.render(ch, d.get("lang", "fr")[:2], d["voice"], float(d.get("rate", 1.0)), tmp)
                    if not r.get("ok"):
                        return self._json({"error": r.get("error", "synthesis failed")}, 500)
                    sr, a = wavfile.read(tmp); os.remove(tmp); audio.append(a)
                wavfile.write(out, sr, np.concatenate(audio))
                n = sum(len(a) for a in audio)
                self._json({"ok": True, "audio_s": round(n / sr, 2), "synth_s": round(time.time() - t0, 2)})
            else:
                self._json({"error": "not found"}, 404)
        except Exception as e:  # noqa: BLE001
            log("error", u.path, repr(e))
            self._json({"error": repr(e)}, 500)


def main():
    global CONFIG_PATH
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=os.path.expanduser("~/Library/Application Support/SpeakAI/config.json"))
    ap.add_argument("--port", type=int, default=None)
    ap.add_argument("--parent-pid", type=int, default=0)
    args = ap.parse_args()
    CONFIG_PATH = args.config
    port = args.port or load_config()["port"]
    threading.Thread(target=ENGINE.idle_watch, daemon=True).start()

    if args.parent_pid:
        def watch_parent():  # die with the menu-bar app, even if it crashes
            while True:
                time.sleep(2)
                try:
                    os.kill(args.parent_pid, 0)
                except OSError:
                    log("parent gone, exiting")
                    os._exit(0)
        threading.Thread(target=watch_parent, daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.daemon_threads = True
    log(f"SpeakAI server listening on 127.0.0.1:{port} (pid {os.getpid()})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
