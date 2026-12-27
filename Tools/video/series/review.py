"""A second pair of eyes: Gemini watches a draft with sound and lists what is wrong, with times. usage: review.py <f01> [...]   -> work/series/draft/<film>.review.txt"""
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
import gem
D = gem.WORK + "/draft/"
Q = """You are the finishing editor of a series of short films about Omni, a Mac app. The look is cut paper: a mole's world, paper labels, the real app in floating windows, one narrator, an instrumental score. The film is meant for YouTube, about a minute, watched on a phone or a laptop. It ends with a five second card whose right half is left empty on purpose for YouTube's end screen.
Watch it with the sound on and be strict. List only real defects, each on its own line as `m:ss | severity 1-3 | what is wrong | how to fix it`:
- text cut off, overlapping, too small, too short on screen to read, or low in contrast
- a picture that does not show what the narrator is saying at that moment, or arrives late or early
- stretches longer than about 1.5 seconds where nothing moves, or empty compositions
- cuts that feel abrupt or off the beat; motion that is jerky or distracting
- sound: voice hard to hear, music too loud or too quiet, an effect that is annoying or wrong, a bad join in the music
- anything confusing for somebody who has never heard of the app
Then three lines: `BEST: ...` the strongest moment, `WEAKEST: ...` the scene you would redo first and how, `SCORES: hook x/10, clarity x/10, pace x/10, look x/10, sound x/10`. Do not praise otherwise."""
def one(f):
    s = f"{D}{f}.small.mp4"; subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", f"{D}{f}.mp4", "-vf", "scale=1280:-2,fps=15", "-c:v", "libx264", "-preset", "veryfast", "-b:v", "1500k", "-maxrate", "1900k", "-bufsize", "3000k", "-c:a", "aac", "-b:a", "128k", s], check=True)
    t = gem.ask(Q, [s]); open(f"{D}{f}.review.txt", "w").write(t); return f"===== {f}\n{t}"
if __name__ == "__main__":
    with ThreadPoolExecutor(5) as ex:
        for r in ex.map(one, sys.argv[1:]): print(r, flush=True)
