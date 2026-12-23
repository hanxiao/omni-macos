"""Captions for a film from its script and its word timings.   captions.py <launch|linked> <out.vtt>
A cue is a clause of at most two lines; it stays until the next begins or its last word is said."""
import ast, json, os, re, sys
here = os.path.dirname(os.path.abspath(__file__)); film, out = sys.argv[1:3]
src = open(os.path.join(here, film, "vo.py")).read()
lines = dict(ast.literal_eval(re.search(r"^LINES = (\[.*?^\])", src, re.S | re.M)[1]))
words = json.load(open(os.path.join(here, "work", film, "words.json")))
stamp = lambda t: f"{int(t // 60):02d}:{t % 60:06.3f}"
cues = []
for key, text in lines.items():
    said, script = words[key], text.split()
    at = lambda i: said[min(len(said) - 1, round(i * (len(said) - 1) / max(1, len(script) - 1)))]
    start = 0
    for i, w in enumerate(script):
        n = len(" ".join(script[start:i + 1])); last = i == len(script) - 1
        if last or (w[-1] in ".?!") or (w[-1] in ",:" and n > 34 and len(" ".join(script[i + 1:])) > 14) or n > 66:
            cues.append((at(start)[1], at(i)[2], " ".join(script[start:i + 1]))); start = i + 1
cues.sort()
with open(out, "w") as f:
    f.write("WEBVTT\n")
    for k, (a, b, t) in enumerate(cues):
        b = max(b + 0.5, a + 1.0); b = min(b, cues[k + 1][0]) if k + 1 < len(cues) else b
        if len(t) > 40:
            cut = min((m.start() for m in re.finditer(" ", t)), key=lambda p: abs(p - len(t) / 2)); t = t[:cut] + "\n" + t[cut + 1:]
        f.write(f"\n{stamp(a)} --> {stamp(b)}\n{t}\n")
