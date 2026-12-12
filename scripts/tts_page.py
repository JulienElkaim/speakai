"""Builds tts_samples/index.html: every engine × voice × sentence with an audio player and the measurements."""
import glob, html, json, os
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tts_samples")
SENT = {"fr1": "Bonjour, j'ai bien reçu votre message. Je vous rappelle demain à quinze heures pour finaliser le rapport.",
        "fr2": "Pour déployer le nouveau workflow en production, il faut d'abord valider la pull request et lancer le build.",
        "fr3": "Il était une fois, dans un petit village de Provence, un vieil horloger qui réparait le temps.",
        "en1": "Hello, I received your message. I'll call you back tomorrow at three o'clock to finalize the report.",
        "en2": "To deploy the new workflow to production, first review the pull request, then run the build."}
ENG = [  # (folder prefix, title, RAM, speed, notes)
 ("supertonic", "Supertonic 3 · 99M · CPU", "≈ 0,41 Go", "5× temps réel", "FR + EN, 31 langues · licence OpenRAIL · 0,4 Go disque"),
 ("kokoro", "Kokoro 82M · MLX", "≈ 0,35 Go", "11× temps réel", "Voix FR unique (ff_siwis) · l'anglais exige torch + spaCy, non testé · Apache-2.0"),
 ("pocket", "Pocket TTS (anglais seul)", "≈ 0,30 Go", "2 à 5× temps réel", "Anglais uniquement dans cette version MLX"),
 ("ming", "Ming-3.0-tts 0,5B · 8 bits · MLX", "≈ 1,65 Go (pic 3,3)", "≈ 1,2× temps réel", "n°1 des modèles ouverts (Artificial Analysis) · FR/EN · voix de test : US_James"),
 ("mingclone", "Ming-3.0 — YOUR cloned voice", "≈ 1,65 Go (pic 3,3)", "≈ 1,2× temps réel", "Voix clonée depuis tes enregistrements (voices/…) · mêmes phrases que les autres"),
 ("voxtral", "Voxtral TTS 4B · 4 bits · MLX (Mistral)", "≈ 2,5 Go (pic 3,6)", "0,5× temps réel (trop lent)", "Voix FR natives · licence CC-BY-NC (perso OK)"),
]
scores = json.load(open(os.path.join(D, "scores.json"))) if os.path.exists(os.path.join(D, "scores.json")) else {}
out = ["""<!doctype html><meta charset=utf-8><title>Test d'écoute TTS</title><meta name=viewport content="width=device-width,initial-scale=1">
<style>:root{color-scheme:light dark;--bg:#fff;--fg:#1d1d1f;--mut:#6e6e73;--card:#f5f5f7}@media(prefers-color-scheme:dark){:root{--bg:#111;--fg:#f5f5f7;--mut:#a1a1a6;--card:#1c1c1e}}
body{font:15px/1.5 -apple-system,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:980px;margin:32px auto;padding:0 20px}
h1{font-size:26px;margin:0 0 6px}h2{font-size:18px;margin:28px 0 4px}.sub{color:var(--mut);margin-bottom:6px}
.card{background:var(--card);border-radius:14px;padding:14px 16px;margin:10px 0}.voice{font-weight:600;margin:10px 0 4px}
.row{display:grid;grid-template-columns:1fr 280px;gap:12px;align-items:center;padding:6px 0;border-top:1px solid #8883}
.row:first-of-type{border-top:0}.t{color:var(--mut);font-size:13px}audio{width:100%;height:34px}.pill{display:inline-block;background:#8882;border-radius:99px;padding:1px 9px;font-size:12px;margin-right:6px}
@media(max-width:700px){.row{grid-template-columns:1fr}}</style>
<h1>Test d'écoute — voix de lecture</h1><div class=sub>Mêmes phrases pour tous. Écoutez surtout : le naturel, les fins de phrases, « pull request / workflow / build » en français, et les nombres.</div>"""]
for key, title, ram, speed, note in ENG:
    voices = sorted(d for d in glob.glob(f"{D}/{key}_*") if os.path.isdir(d))
    if not voices: continue
    out.append(f"<h2>{html.escape(title)}</h2><div class=sub><span class=pill>RAM {ram}</span><span class=pill>{speed}</span>{html.escape(note)}</div><div class=card>")
    for v in voices:
        name = os.path.basename(v); vs = scores.get(name, {})
        out.append(f"<div class=voice>Voix : {html.escape(name.split('_',1)[1])}</div>")
        for sid in ("fr1", "fr2", "fr3", "en1", "en2"):
            p = f"{name}/{sid}.wav"
            if not os.path.exists(os.path.join(D, p)): continue
            w = vs.get(sid, {}).get("wer")
            out.append(f"<div class=row><div><span class=pill>{sid[:2].upper()}</span>{html.escape(SENT[sid])}<div class=t>retranscription Whisper : {w if w is not None else '?'} % d'erreur</div></div><audio controls preload=none src=\"{html.escape(p)}\"></audio></div>")
    out.append("</div>")
open(os.path.join(D, "index.html"), "w").write("\n".join(out))
print("ok", os.path.join(D, "index.html"))
