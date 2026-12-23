#!/usr/bin/env python3
"""Every served surface at once, beside indexing: what each caller waits, and what fails.

  uv run Tools/agenteval/allpipes.py <renamed app> <new scratch> <model dir> <corpus> [seconds=60] [--quiet] [--heavy]

An isolated Omni over a COPY of <corpus> (keep both on the internal disk: a renamed copy has no grant for a
removable volume) and a folder where 300 new notes and 12 pictures land every 5 s. Callers, all at once:
eight MCP text searches, four MCP picture searches (sheets), two REST searches, two `omni search`, four bulk
/v1/embeddings of 256 texts, read_file, search_inline, tag_image, and `initialize` once a second; --heavy adds an
OCR page and a `decide` one after another. --quiet runs the callers one kind at a time with nothing landing:
the same calls with the Mac to themselves. Prints p50 / p90 / max per caller, errors, and the footprint.
"""
import http.client, json, os, random, shutil, subprocess, sys, threading, time

args = [a for a in sys.argv[1:] if not a.startswith("--")]
app, S, model, corpus = args[:4]
secs = float(args[4]) if len(args) > 4 else 60
quiet, heavy = "--quiet" in sys.argv, "--heavy" in sys.argv
port = 51397
if os.path.exists(S): sys.exit(f"{S} exists; give a new scratch dir")
root = f"{S}/root"; os.makedirs(f"{root}/landing"); os.makedirs(f"{S}/db")
shutil.copytree(corpus, f"{root}/corpus")
log = open(f"{S}/omni.log", "w")
p = subprocess.Popen([f"{app}/Contents/MacOS/Omni", "-omni.dbDir", f"{S}/db", "-omni.addedFolders", f'("{root}")', "-omni.modelDir", model,
    "-omni.ephemeralUIState", "YES", "-omni.serving.enabled", "YES", "-omni.serving.port", str(port), "-omni.socketPath", f"{S}/omni.sock",
    "-omni.link.bonjour", "NO", "-omni.link.port", str(port + 100), "-omni.link.name", "allpipes", "-omni.clipboard.enabled", "NO",
    "-omni.ocr.cache.dir", f"{S}/ocr", "-omni.benchmark.shareResults", "NO", "-NSAppSleepDisabled", "YES"],
    env={**os.environ, "OMNI_PERF_LOG": "1"}, stdout=log, stderr=subprocess.STDOUT)
try:
    for _ in range(1200):
        if "pass-done" in open(f"{S}/omni.log").read(): break
        time.sleep(0.5)
    else: sys.exit("the first pass did not end")
    time.sleep(3)
    pictures = [os.path.join(d, f) for d, _, fs in os.walk(f"{root}/corpus") for f in fs if f.lower().endswith((".jpg", ".heic", ".png"))]
    notes = [os.path.join(d, f) for d, _, fs in os.walk(f"{root}/corpus") for f in fs if f.lower().endswith((".md", ".txt"))]
    scan = next((os.path.join(d, f) for d, _, fs in os.walk(f"{root}/corpus") for f in fs if f.startswith("Scan") and f.endswith(".pdf")), None)
    W = "garden invoice harbor lantern meeting budget orchard violin glacier tenant pipeline quarterly receipt compost salmon telescope".split()
    out, errors, slow, lock = {}, {}, [], threading.Lock()
    stop = threading.Event()

    class Conn:
        def __init__(self): self.c = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
        def post(self, path, body):
            for again in (0, 1):
                try:
                    self.c.request("POST", path, json.dumps(body), {"Content-Type": "application/json", "Accept": "application/json"})
                    r = self.c.getresponse(); return r.status, r.read()
                except (http.client.RemoteDisconnected, ConnectionError, http.client.CannotSendRequest):
                    self.c.close()
                    if again: raise
        def tool(self, name, a):
            st, b = self.post("/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": a}})
            r = json.loads(b).get("result", {})
            if st != 200 or r.get("isError"): raise RuntimeError(f"{st} {str(r)[:160]}")
            return r

    def caller(kind, fn, pause=0.0):
        rng = random.Random(kind + str(threading.get_ident())); c = Conn(); i = 0
        while not stop.is_set():
            t = time.perf_counter()
            try:
                fn(c, rng, i); ms = (time.perf_counter() - t) * 1000
                with lock:
                    out.setdefault(kind, []).append(ms)
                    if ms > 1000 and kind != "embeddings x256": slow.append((time.time() - ms / 1000, ms, kind))
            except Exception as e:
                with lock: errors.setdefault(kind, []).append(str(e)[:200])
                time.sleep(0.2)
            i += 1
            if pause: stop.wait(pause)

    text = lambda r, n: " ".join(r.choice(W) for _ in range(n))
    cli = f"{app}/Contents/Helpers/omni"
    def run_cli(c, r, i):
        q = subprocess.run([cli, "search", text(r, 3), "--top-k", "5"], capture_output=True, text=True, timeout=120, env={**os.environ, "OMNI_SOCKET": f"{S}/omni.sock"})
        if q.returncode not in (0, 1): raise RuntimeError(f"exit {q.returncode} {q.stderr[:160]}")
    def rest(path, body):
        def f(c, r, i):
            st, b = c.post(path, body(r, i))
            if st != 200: raise RuntimeError(f"{st} {b[:160]!r}")
        return f
    kinds = {
        "mcp search": (8, lambda c, r, i: c.tool("search", {"query": text(r, 3), "top_k": 5}), 0),
        "mcp pictures": (4, lambda c, r, i: c.tool("search", {"query": "a photo of " + r.choice(["a flower", "an animal", "the mountains", "a violin"]) + f" {i}", "kinds": ["image"], "top_k": 12}), 0),
        "rest search": (2, rest("/v1/search", lambda r, i: {"query": text(r, 3), "top_k": 5}), 0),
        "omni search": (2, run_cli, 0),
        "embeddings x256": (4, rest("/v1/embeddings", lambda r, i: {"input": [text(r, 120) for _ in range(256)], "task": "retrieval.passage"}), 0),
        "read_file": (1, lambda c, r, i: c.tool("read_file", {"path": r.choice(notes)}), 0.05),
        "search_inline": (1, lambda c, r, i: c.tool("search_inline", {"query": text(r, 3), "paths": r.sample(notes, 5)}), 0.05),
        "tag_image": (1, lambda c, r, i: c.tool("tag_image", {"paths": [r.choice(pictures)]}), 0.2),
        "initialize": (1, lambda c, r, i: c.post("/mcp", {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "p", "version": "1"}}}), 1),
    }
    if heavy:
        kinds["ocr"] = (1, lambda c, r, i: c.tool("ocr", {"path": scan, "pages": "1"}), 5)
        kinds["decide"] = (1, lambda c, r, i: c.tool("decide", {"state": text(r, 400), "questions": {"q": {"type": "noul", "instructions": "Is this about music?"}}}), 2)

    def landing():
        r = random.Random(5); k = 0
        while not stop.is_set():
            d = f"{root}/landing/{k}"; os.makedirs(d)
            for i in range(300): open(f"{d}/n{i}.md", "w").write(f"Landing {k} {i}. " + text(r, 500))
            for i, src in enumerate(r.sample(pictures, 12)):
                q = f"{d}/p{i}.jpg"; subprocess.run(["sips", "-s", "format", "jpeg", "-Z", str(900 + r.randrange(400)), src, "--out", q], capture_output=True)
            k += 1; stop.wait(5)

    peak = [0.0]
    def watch():
        while not stop.is_set():
            t = subprocess.run(["footprint", "-p", str(p.pid)], capture_output=True, text=True).stdout
            for l in t.split("\n"):
                if "phys_footprint:" in l:
                    v = l.split(":")[1].split(); gb = float(v[0]) / (1 if v[1] == "GB" else 1000 if v[1] == "MB" else 1e6); peak[0] = max(peak[0], gb)
                    if gb > 40: print("over 40 GB: killed"); p.kill()
            stop.wait(1)
    threading.Thread(target=watch, daemon=True).start()

    def go(which, seconds):
        ts = [threading.Thread(target=caller, args=(k, kinds[k][1], kinds[k][2])) for k in which for _ in range(1 if quiet else kinds[k][0])]
        for t in ts: t.start()
        time.sleep(seconds); stop.set()
        for t in ts: t.join()
    if quiet:
        for k in kinds: stop.clear(); go([k], max(4, secs / len(kinds)))
    else:
        l = threading.Thread(target=landing); l.start(); go(list(kinds), secs); l.join()
    for k in kinds:
        v = sorted(out.get(k, [])); n = len(v); q = lambda f: v[min(n - 1, int(n * f))] if n else float("nan")
        e = errors.get(k, [])
        print(f"{k:16s} n {n:5d}  p50 {q(.5):8.1f}  p90 {q(.9):8.1f}  max {q(1):8.1f} ms" + (f"  ERRORS {len(e)}: {e[0]}" if e else ""))
    if slow:
        slow.sort(); print(f"over a second: {len(slow)}, begun {time.strftime('%H:%M:%S', time.localtime(slow[0][0]))}.{int(slow[0][0] % 1 * 1000):03d} to {time.strftime('%H:%M:%S', time.localtime(slow[-1][0]))}: " + ", ".join(sorted({k for _, _, k in slow})))
    landed = sum(len(f) for _, _, f in os.walk(f"{root}/landing"))
    print(f"files landed {landed}; footprint at most {peak[0]:.1f} GB; alive {p.poll() is None}")
finally:
    if p.poll() is None: p.terminate()
    try: p.wait(20)
    except subprocess.TimeoutExpired: p.kill()
