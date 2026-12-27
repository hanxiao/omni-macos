# Narration ready to place: each chosen take trimmed of silence, levelled, a touch faster, then its word times.
# usage: prep_vo.py trim [film]   |   prep_vo.py words [film]       takes.json names a take other than 0: {"film/line": 1}
import json, os, subprocess, sys, wave
from concurrent.futures import ThreadPoolExecutor
import gem
from scripts import FILMS
VO, OUT = os.path.join(gem.WORK, "vo"), os.path.join(gem.WORK, "vo-ready")
TAKES = json.load(open(os.path.join(gem.HERE, "takes.json"))) if os.path.exists(os.path.join(gem.HERE, "takes.json")) else {}
TEMPO = 1.04
def dur(p):
    with wave.open(p) as w: return w.getnframes() / w.getframerate()
def trim(job):
    f, i = job; src = os.path.join(VO, f, f"{i}-{TAKES.get(f + '/' + i, 0)}.wav"); dst = os.path.join(OUT, f, i + ".wav")
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    sil = "silenceremove=start_periods=1:start_threshold=-46dB:start_silence=0.03"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", src, "-af",
                    f"{sil},areverse,{sil.replace('0.03', '0.12')},areverse,highpass=f=70,atempo={TEMPO},"
                    "loudnorm=I=-17:TP=-2:LRA=7,aresample=48000", "-ac", "1", dst], check=True)
    return f, i, dur(dst)
if __name__ == "__main__":
    films = sys.argv[2:] or list(FILMS); jobs = [(f, i) for f in films for i, _ in FILMS[f]]
    if sys.argv[1] == "trim":
        with ThreadPoolExecutor(16) as ex: r = list(ex.map(trim, jobs))
        for f in films: print(f, round(sum(d for g, _, d in r if g == f), 1), [f"{i} {d:.1f}" for g, i, d in r if g == f])
    else:
        import mlx_whisper
        for f in films:
            out = {}
            for i, text in FILMS[f]:
                r = mlx_whisper.transcribe(os.path.join(OUT, f, i + ".wav"), path_or_hf_repo="mlx-community/whisper-large-v3-turbo",
                                           word_timestamps=True, language="en", initial_prompt="Omni, NeurIPS, MCP, HTTP, Markdown, Mac.")
                out[i] = [(w["word"].strip(), round(w["start"], 3), round(w["end"], 3)) for s in r["segments"] for w in s.get("words", [])]
                got = " ".join(w for w, _, _ in out[i]); print(f"{f} {i}: {got}")
            json.dump(out, open(os.path.join(OUT, f, "words.json"), "w"), indent=0)
