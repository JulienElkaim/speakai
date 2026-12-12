"""30 French sentences with hesitations + last-minute corrections. Usage: bench_fr_corrections.py <model>..."""
import re, subprocess, sys, time
sys.path.insert(0, "server")

# (transcript, must_contain (alternatives with |), must_not_contain)
T = [
 ("Euh, je voudrais réserver une table pour... pour quatre personnes, non attends, pour six personnes, samedi soir.", ["six|6","samedi"], ["quatre|4 "]),
 ("Rappelle-moi d'appeler Lucas demain à, euh, quatorze heures, enfin non, à quinze heures.", ["quinze|15","lucas"], ["quatorze|14"]),
 ("On se retrouve devant le cinéma, heu, non pardon, devant la gare, vers dix-neuf heures.", ["gare"], ["cinéma"]),
 ("Envoie le devis à Sophie, euh, ou plutôt à Antoine, avant jeudi.", ["antoine","jeudi"], ["sophie"]),
 ("Je pense que le budget est de, hmm, cinq mille euros, non je veux dire sept mille euros.", ["sept mille|7 000|7000","euros"], ["cinq mille|5 000|5000"]),
 ("Il faut qu'on déploie la feature en prod lundi, euh, en fait non, mardi, parce que le QA n'a pas fini.", ["mardi","prod","qa"], ["lundi"]),
 ("Bah du coup j'ai, j'ai pas eu le temps de, euh, de finir le rapport.", ["rapport","pas eu le temps"], []),
 ("Alors, euh, ouvre le fichier config, enfin non, le fichier settings, et change le port.", ["settings","port"], ["config"]),
 ("Je voudrais un café, euh, non un thé, s'il vous plaît, avec du citron.", ["thé","citron"], ["café"]),
 ("Le meeting est à, hmm, dix heures... non attends, onze heures, en salle B.", ["onze|11","salle b"], ["dix heures|10 heures|10h|10:"]),
 ("Tu peux m'envoyer le lien du, du repo GitHub, euh, enfin de la pull request plutôt.", ["pull request"], ["repo"]),
 ("On a, euh, trois bugs critiques, non, quatre bugs critiques à corriger avant la release.", ["quatre|4","release"], ["trois|3 bugs"]),
 ("Ben je sais pas trop, genre, peut-être qu'on pourrait, euh, faire une pause.", ["pause"], []),
 ("Dis à Marc que la réunion est annulée, euh, non pas annulée, reportée à demain.", ["report","demain","marc"], ["annulée"]),
 ("Euh, je suis à Paris jusqu'à... mercredi, non jeudi, puis je rentre à Lyon.", ["jeudi","lyon"], ["mercredi"]),
 ("Peux-tu mettre à jour la doc, euh, la documentation de l'API, et pas du frontend, je veux dire du backend.", ["backend","api"], ["frontend"]),
 ("Mmmh, je voudrais... enfin, j'aimerais savoir si le call de demain est toujours confirmé.", ["call","demain","confirmé"], []),
 ("Le client veut un, un dashboard avec des graphiques, euh, des courbes plutôt, par semaine.", ["courbes","dashboard"], ["graphiques"]),
 ("J'ai rendez-vous chez le dentiste à, euh, huit heures trente, pardon, neuf heures trente.", ["neuf heures trente|9 h 30|9h30|9:30|9 h|9h"], ["huit"]),
 ("Heu, tu peux relire mon mail, enfin, mon message Slack avant que je l'envoie ?", ["slack"], ["mail"]),
 ("On va commander des pizzas, euh, non des sushis, pour l'équipe, vers midi.", ["sushis","midi"], ["pizzas"]),
 ("Il faut que je, que je pense à renouveler mon passeport avant, euh, avant l'été.", ["passeport","été"], []),
 ("Dis-lui de passer par la porte principale, oups, par l'entrée de derrière, c'est plus rapide.", ["derrière"], ["principale"]),
 ("Je te rappelle dans, euh, dix minutes, non, vingt minutes, je suis en réunion.", ["vingt|20","réunion"], ["dix minutes|10 minutes"]),
 ("Alors le sprint review c'est, euh, vendredi à, hmm, seize heures, non, quinze heures trente.", ["sprint review","vendredi","quinze heures trente|15 h 30|15h30|15:30"], ["seize|16"]),
 ("Euh, pour le prompt, il faut ajouter, genre, un exemple en français, enfin deux exemples, pour l'agent.", ["deux exemples|2 exemples","prompt","agent"], ["un exemple"]),
 ("Je crois que, euh, Thomas habite à, non c'est Thierry qui habite à Bordeaux.", ["thierry","bordeaux"], ["thomas"]),
 ("La deadline c'est, hmm, le quinze, non le vingt, du mois prochain.", ["vingt|20","deadline"], ["quinze|15"]),
 ("Euh, achète du pain, du lait, euh, des oeufs et, ah non, pas des oeufs, du fromage.", ["pain","lait","fromage"], ["oeufs|œufs"]),
 ("Bon, euh, je vais faire un petit, un petit résumé de, de ce qu'on a dit pendant le stand-up.", ["résumé","stand-up|standup"], []),
]
NOISE = re.compile(r"\b(euh+|heu+|hmm+|mmm+h*)\b|\.\.\.|…", re.I)
EN = (" the "," and "," please ", " we ")

def run(mid):
    import mlx.core as mx, server as S
    e = S.Engine(); e.run(e._load_llm, mid)
    passed, ms_all, rows = 0, [], []
    for n, (text, must, mustnt) in enumerate(T, 1):
        r = e.run(e.refine, text, "fr", {"llm_model": mid}); out = r["text"]; low = out.lower(); ms_all.append(r["ms"])
        probs = [f"manque '{m.split('|')[0]}'" for m in must if not any(a in low for a in m.split("|"))]
        probs += [f"garde '{m.split('|')[0]}'" for m in mustnt if any(a in low for a in m.split("|"))]
        if NOISE.search(out): probs.append("bruit restant")
        if any(w in " "+low+" " for w in EN): probs.append("traduit")
        if r.get("fallback"): probs.append("REJETÉ→brut")
        ok = not probs; passed += ok
        rows.append(f"{'✓' if ok else '✗'} {n:2d} {r['ms']:4d}ms  {out}" + ("" if ok else f"\n        ↳ {'; '.join(probs)}"))
    print(f"\n=== {mid}: {passed}/{len(T)} | moyenne {sum(ms_all)//len(ms_all)} ms | pic {mx.get_peak_memory()/1e6:.0f} MB")
    print("\n".join(rows))

if __name__ == "__main__":
    if len(sys.argv) == 2: run(sys.argv[1])
    else:
        for m in sys.argv[1:]:
            p = subprocess.run([sys.executable, __file__, m], capture_output=True, text=True)
            L = [l for l in p.stdout.splitlines() if l.strip()]
            print("\n".join(L) if L else f"FAILED {m}\n{p.stderr[-600:]}")
