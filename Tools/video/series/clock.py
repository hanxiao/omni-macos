# One clock a film, for sound and picture: where each line starts, snapped so that every cut falls on a beat of the score.
import json, os, wave
import gem
from scripts import FILMS
W = gem.WORK
# (silence before each line), then the tail after the last. Room for the app to be seen at work without a voice over it.
GAPS = {
 "01-teaser": [0.45, 2.3, 0.7, 2.3, 2.3, 2.4, 2.9, 0.7, 0.8, 2.6, 4.6],
 "02-video": [0.5, 0.8, 4.4, 3.2, 0.7, 0.7, 0.8, 0.8, 1.3, 5.0],
 "03-onebit": [0.5, 0.9, 0.9, 0.5, 0.9, 0.8, 0.9, 2.2, 0.7, 5.0],
 "04-current": [0.5, 0.7, 2.2, 0.8, 0.9, 1.6, 1.0, 0.7, 3.4, 6.2],
 "05-ocr": [0.5, 0.8, 2.6, 0.6, 0.8, 1.6, 1.4, 1.0, 5.0],
 "06-map": [2.2, 0.8, 0.6, 1.0, 1.0, 1.2, 1.8, 2.4, 0.9, 5.0],
 "07-screen": [0.5, 0.9, 1.0, 2.6, 3.4, 0.8, 1.5, 2.6, 0.9, 5.0],
 "08-agents": [0.5, 0.8, 0.9, 3.3, 0.9, 1.9, 0.9, 0.9, 5.0],
 "09-linked": [0.5, 1.0, 1.0, 1.6, 0.9, 0.8, 0.9, 0.9, 1.6, 5.0],
 "10-ane": [0.5, 0.8, 1.6, 0.8, 1.0, 1.0, 0.9, 0.9, 0.8, 5.0],
}
LEAD = 0.30          # a cut comes this long before the line it belongs to

def dur(film, line):
    with wave.open(os.path.join(W, "vo-ready", film, line + ".wav")) as w: return w.getnframes() / w.getframerate()

class Clock:
    def __init__(self, film, snap=True):
        self.film, self.ids = film, [i for i, _ in FILMS[film]]
        gaps = GAPS[film]; assert len(gaps) == len(self.ids) + 1, film
        g = os.path.join(W, "score", film + ".json")
        self.beats = json.load(open(g))["beats"] if snap and os.path.exists(g) else []
        self.start, self.stop, t = {}, {}, 0.0
        for i, gap in zip(self.ids, gaps):
            s = t + gap
            if self.beats and t > 0:
                cut = s - LEAD; near = [b for b in self.beats if b >= t + 0.12] or [cut]
                s = min(near, key=lambda b: abs(b - cut)) + LEAD
            self.start[i] = round(s, 3); t = s + dur(film, i); self.stop[i] = round(t, 3)
        self.length = t + gaps[-1]
        w = os.path.join(W, "vo-ready", film, "words.json"); self.words = json.load(open(w)) if os.path.exists(w) else {}
    def cut(self, line): return max(0.0, self.start[line] - LEAD)
    def word(self, line, text, nth=0):
        """Film time at which a word of a line is spoken."""
        hits = [w for w in self.words[line] if w[0].strip(".,?!\"'").lower() == text.lower()]
        if len(hits) <= nth: raise KeyError(f"{self.film}/{line}: no '{text}' in {[w[0] for w in self.words[line]]}")
        return self.start[line] + hits[nth][1]
    def beat(self, t):
        """The beat nearest to t."""
        return min(self.beats, key=lambda b: abs(b - t)) if self.beats else t

if __name__ == "__main__":
    for f in FILMS:
        c = Clock(f, snap=False); print(f"{f:11} {c.length:5.1f}s ", " ".join(f"{i}@{c.start[i]:.1f}" for i in c.ids))
