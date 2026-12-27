# A score a film: Lyria 4, conditioned on the launch film's score, its sections cued from the film's clock.
# usage: music.py <film or all> [variants]     then beats.py picks the grid
import os, sys
from concurrent.futures import ThreadPoolExecutor
import gem
from clock import Clock
from scripts import FILMS
OUT = os.path.join(gem.WORK, "score")
PALETTE = ("Take the palette, warmth and recording of the reference: felt piano, plucked muted strings, marimba, soft round analog bass, brushed light "
           "percussion, small paper and wooden ticks. Instrumental only, no voices, no humming. Elegant and tactile, never epic, no risers, no big impacts, no crash cymbals, "
           "no distortion. It plays under a narrator, so leave the middle register open and keep the melody sparse. One steady tempo from the first beat to the last, 4/4. "
           "It begins at once, on the first beat, with no fade in. It ends on a real ending: one warm final chord that rings out.")
# film: (bpm, character, {line: what the music does when that line comes})
F = {
 "01-teaser": (112, "The brightest and most dynamic of a family of ten scores: curious opening, then a confident, danceable pocket.",
   {"remember": "felt piano motif alone, two bars of question", "omni": "the full groove enters on the downbeat, playful and driving", "model": "wider and warmer, soft pads, bass carries it",
    "local": "groove at its fullest", "agents": "one short break, only marimba and ticks", "end": "resolves, final chord"}),
 "02-video": (96, "An old small cinema: vibraphone and upright bass, a quiet ticking like a film projector as the pulse.",
   {"hook": "projector ticks and a lone vibraphone line", "find": "bass and brushes enter", "cut": "crisp and rhythmic, like scissors", "sound": "the beat thins out so you listen", "space": "the full groove, warm", "end": "resolves, final chord"}),
 "03-onebit": (120, "Clockwork: a fast, light, interlocking plucked and marimba pattern, minimalist, like a machine made of paper.",
   {"hook": "one ticking pattern alone", "why": "it gets slightly tangled, off-beat plucks", "copy": "it locks into a clean pattern", "scan": "the full machine runs, bass joins, precise", "speed": "lighter, sparkling", "end": "resolves, final chord"}),
 "04-current": (100, "Light and workmanlike: pizzicato strings and a whistling-clean marimba, a workshop on a good morning.",
   {"hook": "pizzicato alone, a question", "one": "a single bright note, then the beat", "cut": "steady groove", "yield": "the beat halves and politely steps back, airy", "speed": "the groove returns", "end": "resolves, final chord"}),
 "05-ocr": (108, "The percussion is an old typewriter: keys, carriage and a small bell in rhythm, with felt piano chords.",
   {"hook": "slow piano chords, no beat", "write": "the typewriter rhythm starts, piano on top", "slow": "sparse, one note at a time", "guess": "quicker, three quick notes answered by one", "speed": "full groove", "search": "calmer, warm", "end": "typewriter bell and final chord"}),
 "06-map": (92, "Exploring: celesta, harp and soft mallets over a slow walking bass, wide and airy.",
   {"hook": "harp and celesta, wonder", "space": "wide pads", "land": "warm chords rise, the beat arrives", "zoom": "it moves forward, light percussion", "speed": "full and gentle", "end": "resolves, final chord"}),
 "07-screen": (84, "Night: electric piano, soft upright bass, very soft brushed drums, a late lamp-lit room.",
   {"hook": "electric piano alone", "keep": "a slow clock-like tick joins", "scrub": "the brushed groove starts, relaxed", "video": "bass comes forward", "part": "slightly brighter", "yours": "quiet and close again", "end": "resolves, final chord"}),
 "08-agents": (110, "A friendly machine at a library desk: short soft analog blips trade phrases with the marimba.",
   {"hook": "blips ask, marimba answers", "give": "the groove enters", "ask": "steady and clever", "sheet": "sparkling plucks", "ways": "full groove", "honest": "drops to piano and bass", "end": "resolves, final chord"}),
 "09-linked": (98, "Call and answer: one motif played by felt piano on the left is answered by plucked strings on the right.",
   {"hook": "piano on the left alone", "link": "the strings on the right answer, then both play together", "each": "groove", "proof": "careful and quiet", "wifi": "open, light", "relay": "a third voice, marimba in the middle, carries the motif across", "end": "all together, final chord"}),
 "10-ane": (104, "Two halves: at first hot and heavy, low drums, busy bass and restless percussion; then cool, light and effortless.",
   {"hook": "heavy, dense, restless, low drums", "switch": "everything stops on one click; a calm, light marimba groove remains", "what": "cool and clean", "shape": "precise plucks, like pieces fitting", "search": "the groove at its best, still light", "end": "resolves, final chord"}),
}
def one(job):
    film, k = job; path = os.path.join(OUT, f"{film}-{k}.mp3")
    if os.path.exists(path): return path
    c = Clock(film, snap=False); bpm, char, cues = F[film]
    mmss = lambda t: f"{int(t // 60)}:{int(t % 60):02d}"
    marks = [(0.0 if i == c.ids[0] else c.cut(i), d) for i, d in cues.items()]
    plan = "\n".join(f"[{mmss(a)} - {mmss(b)}] {d}" for (a, d), (b, _) in zip(marks, marks[1:] + [(c.length, "")]))
    text = (f"Compose a new {round(c.length)}-second instrumental inspired by the reference clip, at exactly {bpm} BPM. {char} {PALETTE}\n{plan}")
    b, note, _ = gem.interact("lyria-4", [gem.media(os.path.join(gem.WORK, "test", "style.mp3")), {"type": "text", "text": text}], {"type": "audio"})
    open(path, "wb").write(b); return path
if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True); films = list(FILMS) if sys.argv[1] == "all" else [sys.argv[1]]
    n = int(sys.argv[2]) if len(sys.argv) > 2 else 2
    with ThreadPoolExecutor(5) as ex:
        for fut in [ex.submit(one, (f, k)) for f in films for k in range(n)]:
            try: print(fut.result(), flush=True)
            except Exception as e: print("FAILED", str(e)[:300], flush=True)
