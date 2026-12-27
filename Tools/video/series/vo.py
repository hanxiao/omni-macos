# Narration, one clip a line. usage: vo.py <out dir> <film or all> [--model M] [--take N] [--only id,id]
import argparse, base64, os, re, subprocess, wave
from concurrent.futures import ThreadPoolExecutor
import gem
from scripts import FILMS, SAY

DIRECTION = ("Say warmly and clearly, at a natural, slightly brisk pace, like the narrator of a short product film, "
             "calm and a little curious")

def say(text, path, model, voice):
    for a, b in SAY.items(): text = re.sub(rf"\b{a}\b", b, text)
    if "2.5" in model:
        parts, cfg = f"{DIRECTION}: {text}", None
        body = {"contents": [{"parts": [{"text": parts}]}], "generationConfig": {"responseModalities": ["AUDIO"],
                "speechConfig": {"voiceConfig": {"prebuiltVoiceConfig": {"voiceName": voice}}}}}
        d = gem.post(f"models/{model}:generateContent", body)
        pcm = base64.b64decode(d["candidates"][0]["content"]["parts"][0]["inlineData"]["data"])
        with wave.open(path, "wb") as w: w.setnchannels(1); w.setsampwidth(2); w.setframerate(24000); w.writeframes(pcm)
    else:
        b, _, _ = gem.interact(model, [{"type": "user_input", "content": [{"type": "text", "text": text,
                                      "annotations": [{"type": "speech_metadata", "style": DIRECTION[4:]}]}]}],
                               {"type": "audio"}, generation_config={"speech_config": [{"voice": voice}]})
        raw = path + ".in"; open(raw, "wb").write(b)
        r = subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", raw, "-ac", "1", "-ar", "24000", path])
        if r.returncode: subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "s16le", "-ar", "24000", "-ac", "1", "-i", raw, path], check=True)
        os.remove(raw)
    with wave.open(path) as w: return w.getnframes() / w.getframerate()

if __name__ == "__main__":
    a = argparse.ArgumentParser(); a.add_argument("out"); a.add_argument("film")
    a.add_argument("--model", default="gemini-2.5-pro-preview-tts"); a.add_argument("--voice", default="Sadaltager")
    a.add_argument("--take", type=int, default=0); a.add_argument("--only", default="")
    o = a.parse_args(); jobs = []
    for f in (FILMS if o.film == "all" else [o.film]):
        os.makedirs(os.path.join(o.out, f), exist_ok=True)
        for i, t in FILMS[f]:
            p = os.path.join(o.out, f, f"{i}-{o.take}.wav")
            if (not o.only or i in o.only.split(",")) and not os.path.exists(p): jobs.append((f, i, t, p))
    with ThreadPoolExecutor(8) as ex:
        for (f, i, t, p), d in zip(jobs, ex.map(lambda j: say(j[2], j[3], o.model, o.voice), jobs)):
            print(f"{f} {i:9} {d:5.2f}s {len(t.split()) / d:4.1f} w/s", flush=True)
