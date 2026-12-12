"""Hesitation-heavy LLM benchmark with automatic checks.
Usage: bench_hesitation.py <model> [<model> ...]   (each in its own subprocess)"""
import re, subprocess, sys, time
sys.path.insert(0, "server")

FR_STOP = {" le "," la "," les "," et "," est "," je "," que "," pour "," une "," des "}
EN_STOP = {" the "," and "," is "," we "," that "," for "," to "," of "}
# (lang, transcript, must_contain (case-insens.), must_not_contain, extra_check)
TESTS = [
 ("fr","Euh... alors, hmm... je voudrais euh... que tu... que tu checkes la pull request de Thomas, euh... non attends... de Marie, et puis euh... un feedback sur le backend",
  ["pull request","marie","backend","feedback"],["thomas","euh","hmm","..."]),
 ("fr","Bon ben euh... on va... on va devoir euh... déployer le workflow en... en prod, hmmm, enfin non, en staging d'abord... euh avant le meeting",
  ["workflow","staging","meeting"],["prod,","en prod","euh","hmm","..."]),
 ("fr","Heuuu... du coup euh... j'ai fini le... le prompt pour l'agent, euh... mais il manque le... le feedback loop, mmmh, tu vois ?",
  ["prompt","agent","feedback loop"],["euh","heu","mmm","..."]),
 ("fr","Euuuh... peux-tu me... hmmm... me résumer le call d'hier euh... non pardon, de lundi... avec l'équipe marketing ?",
  ["call","lundi","marketing"],["hier","euh","hmm","pardon","..."]),
 ("fr","Hmm... euh... écris-moi une fonction... euh... Python qui lit un CSV... et euh... qui affiche la moyenne",
  ["python","csv","moyenne"],["euh","hmm","...","```","def "]),
 ("fr","Euh... je crois qu'on devrait... hmm... faire un rollback du hotfix... euh... parce que le build est... est cassé sur la CI",
  ["rollback","hotfix","build","ci"],["euh","hmm","...","retour en arrière","correctif","construction"]),
 ("fr","Ben... euh... tu peux... tu peux me faire un... un debrief du sprint review euh... genre... avec les next steps ?",
  ["debrief","sprint review","next steps"],["euh","genre","...","prochaines étapes"]),
 ("en","So... um... I think we should... uh... ship the new onboarding flow on... on Monday... no wait, sorry... Tuesday, and uh... write the release notes",
  ["tuesday","release notes","onboarding"],["monday","um","uh","wait","..."]),
 ("en","Hmm... can you... uh... refactor the login function... oh no wait I meant... the signup function... and um... add some tests",
  ["signup","tests"],["login","um","uh","wait","..."]),
 ("en","Uh... okay so... um... let's... let's schedule the standup for... hmm... ten... or actually eleven, you know, after the... the daily sync",
  ["standup","eleven|11","daily sync"],["ten ","um","uh","hmm","..."]),
]

def lang_ok(lang, out):
    o = " " + out.lower() + " "
    return not any(w in o for w in (EN_STOP if lang == "fr" else FR_STOP))

def run(mid):
    import mlx.core as mx
    import server as S
    e = S.Engine(); e.run(e._load_llm, mid)
    passed, rows = 0, []
    for lang, text, must, mustnt in TESTS:
        t = time.time(); r = e.run(e.refine, text, lang, {"llm_model": mid}); ms = int((time.time() - t) * 1000)
        out = r["text"]; low = out.lower()
        probs = [f"missing '{m}'" for m in must if not any(a in low for a in m.split("|"))] + [f"has '{m}'" for m in mustnt if m in low]
        if not lang_ok(lang, out): probs.append("wrong language/translated")
        if r.get("fallback"): probs.append("REJECTED→raw")
        ok = not probs; passed += ok
        rows.append(f"  {'✓' if ok else '✗'} {ms:5d}ms  {out}" + ("" if ok else f"\n        ↳ {'; '.join(probs)}"))
    print(f"\n=== {mid}: {passed}/{len(TESTS)} passed | peak {mx.get_peak_memory()/1e6:.0f} MB")
    print("\n".join(rows))

if __name__ == "__main__":
    if len(sys.argv) == 2: run(sys.argv[1])
    else:
        for m in sys.argv[1:]:
            p = subprocess.run([sys.executable, __file__, m], capture_output=True, text=True)
            lines = [l for l in p.stdout.splitlines() if l.strip()]
            print("\n".join(lines) if lines else f"FAILED {m}\n{p.stderr[-600:]}")
