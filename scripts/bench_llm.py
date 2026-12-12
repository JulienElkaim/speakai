import sys, time
import mlx.core as mx
sys.path.insert(0, "server")
import server as S
TESTS = [
 ("fr","Hmm, alors je voudrais que tu checkes la pull request de Thomas, euh non attends, de Marie, et que tu me fasses un feedback sur le background."),
 ("fr","euh ben du coup je pense qu'on devrait, enfin non, je voulais dire qu'il faudrait lancer le deploy demain matin plutôt que ce soir"),
 ("en","So, um, can you refactor the login function? Uh, oh no wait I meant the signup function, and add some tests?"),
 ("en","hmm I think we should uh ship it on monday no sorry tuesday and then write the the release notes"),
 ("fr","Écris-moi une fonction Python qui lit un fichier CSV et affiche la moyenne de la deuxième colonne."),
]
import subprocess
if len(sys.argv) > 2:
    for m in sys.argv[1:]:
        p = subprocess.run([sys.executable, __file__, m], capture_output=True, text=True)
        print("\n".join(l for l in p.stdout.splitlines() if l.strip()) or ("FAILED " + m + "\n" + p.stderr[-500:]))
    sys.exit()
for mid in sys.argv[1:]:
    e = S.Engine()
    t=time.time(); e.run(e._load_llm, mid); print(f"\n=== {mid}  load {time.time()-t:.1f}s  prefix_cache={e._prefix_cache is not None}")
    for lang, text in TESTS:
        r = e.run(e.refine, text, lang, {"llm_model": mid})
        print(f"{r['ms']:5d}ms {'FB ' if r.get('fallback') else '   '}{r['text']}")
    print(f"   peak {mx.get_peak_memory()/1e6:.0f} MB")
