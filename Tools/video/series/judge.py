import sys, os, gem
from concurrent.futures import ThreadPoolExecutor
from music import F
from clock import Clock
def one(f):
    c = Clock(f, snap=False); cues = "; ".join(f"{c.cut(i) if i != c.ids[0] else 0:.0f}s {d}" for i, d in F[f][2].items())
    return f, gem.ask(f"Two candidate scores (A then B) for a {c.length:.0f} s product film with a narrator over it. Brief: {F[f][1]} Cues: {cues}. For each: any voice or humming, any glitch, mud, harshness; does it start at once; does it follow the cues; does it end on a real ending and at what second; is it pleasant, crafted, not stock. Score each 0-10. Three short lines each, last line exactly 'PICK A' or 'PICK B'.",
        [os.path.join(gem.WORK, "score", f"{f}-{k}.mp3") for k in (0, 1)])
with ThreadPoolExecutor(10) as ex:
    for f, t in ex.map(one, sys.argv[1:] or list(F)): print("==", f); print(t)
