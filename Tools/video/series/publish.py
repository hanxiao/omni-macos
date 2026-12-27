"""From the scripts, the clock and meta.py: captions (vtt), the site's films.json, and YouTube's titles, descriptions and tags.
usage: publish.py     -> work/series/out/<film>.vtt, work/series/out/youtube.json, Tools/site/films.json (its youtube ids are kept)"""
import json, os, re
import clock
from meta import COMMON, FILMS, PAPER, PLAYLIST, SITE
from scripts import FILMS as SCRIPT
HERE = os.path.dirname(os.path.abspath(__file__)); OUT = os.path.join(HERE, "..", "work", "series", "out"); DATA = os.path.join(HERE, "..", "..", "site", "films.json"); os.makedirs(OUT, exist_ok=True)
mmss = lambda t: f"{int(t) // 60}:{int(t) % 60:02d}"; stamp = lambda t: f"{int(t // 3600):02d}:{int(t % 3600 // 60):02d}:{t % 60:06.3f}"
MEMO = {"01-teaser": (1.7, "[Voice memo] The ferry leaves at six forty."), "02-video": (2.4, "[Voice memo] The ferry leaves at six forty in the morning.")}      # mix.py plays it there
def cues(key, C):
    """A cue is a clause of at most two lines; it stays until the next begins or its last word is said."""
    out = []
    for i, text in SCRIPT[key]:
        said, script, first = C.words[i], text.split(), 0; at = lambda k: said[min(len(said) - 1, round(k * (len(said) - 1) / max(1, len(script) - 1)))]
        for k, w in enumerate(script):
            n = len(" ".join(script[first:k + 1])); rest = len(" ".join(script[k + 1:]))
            if k == len(script) - 1 or w[-1] in ".?!" and n > 12 or (w[-1] in ",:" and n > 34 and rest > 14) or n > 66: out.append([C.start[i] + at(first)[1], C.start[i] + at(k)[2], " ".join(script[first:k + 1])]); first = k + 1
    if key in MEMO: out.append([C.stop["said"] + 0.12, C.stop["said"] + 0.12 + MEMO[key][0], MEMO[key][1]]); out.sort()
    for a, b in zip(out, out[1:] + [[C.length, 0, ""]]): a[1] = min(max(a[1] + 0.5, a[0] + 1.0), b[0])
    return out
def vtt(cs):
    s = "WEBVTT\n"
    for a, b, t in cs:
        if len(t) > 42: cut = min((m.start() for m in re.finditer(" ", t)), key=lambda p: abs(p - len(t) / 2)); t = t[:cut] + "\n" + t[cut + 1:]
        s += f"\n{stamp(a)} --> {stamp(b)}\n{t}\n"
    return s
def main():
    old = {f["key"]: f for f in json.load(open(DATA))["films"]} if os.path.exists(DATA) else {}; films, yt = [], []
    for key, m in FILMS.items():
        C = clock.Clock(key); cs = cues(key, C); open(f"{OUT}/{key}.vtt", "w").write(vtt(cs)); heads = [(0.0 if n == 0 else C.cut(i), t) for n, (i, t) in enumerate(m["chapters"])]
        assert all(b - a >= 10 for (a, _), (b, _) in zip(heads, heads[1:] + [(C.length + 5, "")])), (key, "a chapter is shorter than ten seconds", [round(a, 1) for a, _ in heads])
        assert len(m["title"]) <= 100 and len(m["description"]) <= 165, (key, len(m["title"]), len(m["description"]))
        tags = m["tags"] + COMMON; assert sum(len(t) + 3 for t in tags) < 500, key
        page = f"{SITE}films/{m['slug']}/"
        body = "\n\n".join([*m["text"], "Omni is free and open source, for Apple silicon Macs with macOS 14 or later.\nDownload: https://hanxiao.io/omni (or: brew install omni)\nSource code: https://github.com/hanxiao/omni-macos\nThis film with its transcript: " + page,
            "The paper has the design and the measurements:\n" + PAPER, "Chapters\n" + "\n".join(f"{mmss(a)} {t}" for a, t in heads),
            "The app is recorded as it runs, on a demo folder of public material. Photos: COCO, CC BY 2.0, credited one by one at https://github.com/hanxiao/omni-macos/blob/main/Tools/readme/map-photos.tsv. Paintings: The Met, public domain. The paper animation, the voice and the music are made with generative models."])
        assert len(body) < 4900 and "<" not in body and ">" not in body, key
        yt.append(dict(key=key, title=m["title"], description=body, tags=tags)); lines = [dict(t=round(C.start[i], 2), id=i, text=t) for i, t in SCRIPT[key]]
        films.append(dict(key=key, slug=m["slug"], title=m["title"], h=m["h"], line=m["line"], description=m["description"], text=m["text"], guide=m["guide"], length=round(C.length, 2), date=old.get(key, {}).get("date", "2026-12-27"), youtube=old.get(key, {}).get("youtube"), chapters=[[round(a, 2), t] for a, t in heads], lines=lines))
    json.dump(dict(playlist=json.load(open(DATA)).get("playlist") if os.path.exists(DATA) else None, films=films), open(DATA, "w"), indent=1, ensure_ascii=False); open(DATA, "a").write("\n"); json.dump(dict(playlist=PLAYLIST, films=yt), open(f"{OUT}/youtube.json", "w"), indent=1, ensure_ascii=False); print(len(films), "films")
if __name__ == "__main__": main()
