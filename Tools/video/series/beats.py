# The grid of a score: a steady tempo and phase fitted to its onsets, and how its level runs.
# usage: beats.py [film ...] prints the variants; beats.py use <film> <variant> writes score/<film>.json
import json, os, sys
import numpy as np, librosa
import gem
from music import F
OUT = os.path.join(gem.WORK, "score")
def grid(path, bpm):
    y, sr = librosa.load(path, sr=22050, mono=True); hop = 128
    on = librosa.onset.onset_strength(y=y, sr=sr, hop_length=hop); on = np.maximum(on, np.maximum(np.roll(on, 1), np.roll(on, -1)))
    end = len(on) * hop / sr
    def score(b, ph): return on[np.clip(np.round(np.arange(ph, end - 0.1, 60 / b) * sr / hop).astype(int), 0, len(on) - 1)].mean()
    c = max(((score(b, ph), b, ph) for b in np.arange(bpm - 2.5, bpm + 2.5, 0.1) for ph in np.arange(0, 60 / b, 0.03)))
    s, b, ph = max(((score(b, ph), b, ph) for b in np.arange(c[1] - 0.1, c[1] + 0.1, 0.01) for ph in np.arange(c[2] - 0.03, c[2] + 0.03, 0.005) if ph >= 0))
    rms = librosa.feature.rms(y=y, hop_length=512)[0]; db = librosa.amplitude_to_db(rms, ref=np.max); rt = np.arange(len(db)) * 512 / sr
    return dict(bpm=round(float(b), 2), phase=round(float(ph), 3), length=round(len(y) / sr, 2), sharp=round(float(s / on.mean()), 2),
                quiet=round(float(rt[np.where(db > -34)[0][-1]]), 2), profile=[int(db[(rt >= a) & (rt < a + 4)].mean()) for a in range(0, int(rt[-1]) - 3, 4)])
if __name__ == "__main__":
    if sys.argv[1:2] == ["use"]:
        f, k = sys.argv[2], sys.argv[3]; g = grid(os.path.join(OUT, f"{f}-{k}.mp3"), F[f][0])
        g["file"] = f"{f}-{k}.mp3"; g["beats"] = [round(float(x), 3) for x in np.arange(g["phase"], g["length"], 60 / g["bpm"])]
        json.dump(g, open(os.path.join(OUT, f + ".json"), "w")); print(f, k, g["bpm"], g["phase"])
    else:
        from concurrent.futures import ProcessPoolExecutor
        jobs = [(f, k) for f in (sys.argv[1:] or F) for k in range(4) if os.path.exists(os.path.join(OUT, f"{f}-{k}.mp3"))]
        with ProcessPoolExecutor(10) as ex:
            for (f, k), g in zip(jobs, ex.map(grid, [os.path.join(OUT, f"{f}-{k}.mp3") for f, k in jobs], [F[f][0] for f, k in jobs])): print(f, k, F[f][0], g, flush=True)
