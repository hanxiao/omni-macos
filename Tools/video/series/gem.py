# Gemini through the Interactions API, shared by the series' generators: video, music, speech, stills, review.
import base64, json, os, sys, time, urllib.error, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.path.join(HERE, "..", "work", "series")
KEY = open(os.path.join(HERE, "..", "work", ".gemini-key")).read().strip()
API = "https://generativelanguage.googleapis.com/v1beta/"

def post(path, body, tries=4, timeout=900):
    for k in range(tries):
        try:
            req = urllib.request.Request(API + path, data=json.dumps(body).encode(),
                                         headers={"Content-Type": "application/json", "x-goog-api-key": KEY})
            return json.load(urllib.request.urlopen(req, timeout=timeout))
        except urllib.error.HTTPError as e:
            msg = e.read().decode()[:600]; print("http", e.code, msg, file=sys.stderr)
            if e.code == 400: raise
        except Exception as e:
            print("retry", k, str(e)[:200], file=sys.stderr)
        time.sleep(6 * (k + 1))
    raise RuntimeError("failed: " + path)

MIME = {"png": "image/png", "jpg": "image/jpeg", "mp3": "audio/mpeg", "wav": "audio/wav", "mp4": "video/mp4"}
def media(path):
    ext = path.rsplit(".", 1)[1].lower(); mime = MIME[ext]
    return {"type": mime.split("/")[0], "mime_type": mime, "data": base64.b64encode(open(path, "rb").read()).decode()}

def interact(model, inputs, response_format=None, **extra):
    """The bytes of the first media output, and any text."""
    body = {"model": model, "input": inputs, "store": False, **extra}
    if response_format: body["response_format"] = response_format
    d = post("interactions", body)
    blob, text = None, ""
    for s in d.get("steps", []):
        if s.get("type") != "model_output": continue
        for c in s.get("content", []):
            if c.get("data") and blob is None: blob = base64.b64decode(c["data"])
            elif c.get("text"): text += c["text"]
    if blob is None and not text: raise RuntimeError(json.dumps(d)[:600])
    return blob, text, d.get("usage")

def video(out, prompt, refs=(), seconds=5, resolution="1080p"):
    b, t, u = interact("gemini-omni-1.2-flash", [media(r) for r in refs] + [{"type": "text", "text": prompt}],
                       {"type": "video", "aspect_ratio": "16:9", "resolution": resolution, "duration": f"{seconds}s"})
    if b is None: raise RuntimeError("no video: " + t[:300])
    open(out, "wb").write(b); return u

def ask(prompt, refs=(), model="gemini-3.1-pro-preview"):
    """A question about media, answered in text (generateContent: any mix of inline parts)."""
    parts = [{"inline_data": {"mime_type": MIME[r.rsplit('.', 1)[1].lower()],
                              "data": base64.b64encode(open(r, "rb").read()).decode()}} for r in refs]
    d = post(f"models/{model}:generateContent", {"contents": [{"parts": parts + [{"text": prompt}]}]})
    return "".join(p.get("text", "") for p in d["candidates"][0]["content"]["parts"])

if __name__ == "__main__":
    kind = sys.argv[1]
    if kind == "video": print(sys.argv[2], video(sys.argv[2], sys.argv[4], sys.argv[5:], int(sys.argv[3])))
    elif kind == "ask": print(ask(sys.argv[2], sys.argv[3:]))
