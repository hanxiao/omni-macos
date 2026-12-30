# /// script
# dependencies = []
# ///
"""Numbers no tool takes, sent to every served tool and route of a real instance (index.md, "A number from outside").

   uv run Tools/agenteval/numbers-probe.py <renamed app> <new scratch dir> [port=51397]

An ISOLATED Omni serving a home of three files. For every tool it lists, and every argument its schema calls a
number (or a list of them), one call for each of the numbers below with the tool's other required arguments filled
in; then the same numbers in the REST routes' own fields. After each call: whether the app is still there. One that
is gone is started again and the probe goes on, so one run counts every way there is. A build that holds prints
`died: 0`; 0.25.3 quit at the first number past an Int in any argument with a range (`"top_k": 1e30`).

The app is a renamed copy (Scripts/chaos-app.sh), its model on the internal disk (Tools/installed-model.sh)."""
import json, os, signal, subprocess, sys, time, urllib.request

if len(sys.argv) < 3: sys.exit(__doc__)
APP, SCRATCH, PORT = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 51397
HERE = os.path.dirname(os.path.abspath(__file__))
if os.path.exists(SCRATCH): sys.exit(f"{SCRATCH} exists")
MODEL = subprocess.run([f"{HERE}/../installed-model.sh"], capture_output=True, text=True, check=True).stdout.strip()
HOME = f"{SCRATCH}/home/notes"
os.makedirs(HOME); os.makedirs(f"{SCRATCH}/index"); os.makedirs(f"{SCRATCH}/ocr")
NOTE, PAGE, PICTURE = f"{HOME}/kitchen.md", f"{HOME}/page.pdf", f"{HOME}/chart.png"
open(NOTE, "w").write("The plumber comes on Tuesday at nine to move the sink.\n" * 40)
subprocess.run(["swift", "-", PAGE, PICTURE], check=True, input='''
import AppKit
let a = CommandLine.arguments
var box = CGRect(x: 0, y: 0, width: 612, height: 792)
let pdf = CGContext(URL(fileURLWithPath: a[1]) as CFURL, mediaBox: &box, nil)!
pdf.beginPDFPage(nil)
NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: false)
("The ferry leaves at 6:40." as NSString).draw(at: NSPoint(x: 72, y: 700), withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
pdf.endPDFPage(); pdf.closePDF()
let ctx = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.setFillColor(CGColor(gray: 0.95, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)); ctx.fill(CGRect(x: 80, y: 60, width: 120, height: 260))
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[2]) as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
''', text=True)

# Written as JSON spells them: 1e400 is a number to JSON and no Double.
ODD = ["1e30", "-1e30", "1e19", "9223372036854775807", "-9223372036854775808", "9223372036854775808", "1e400", "-1e400",
       "0.5", "-1", "0", "2147483648", "1e-320"]
proc, launches, died = None, 0, []


def launch():
    global proc, launches
    launches += 1
    log = open(f"{SCRATCH}/omni-{launches}.log", "w")
    proc = subprocess.Popen([f"{APP}/Contents/MacOS/Omni", "-omni.dbDir", f"{SCRATCH}/index", "-omni.addedFolders", f'("{HOME}")',
                             "-omni.modelDir", MODEL, "-omni.ephemeralUIState", "YES", "-omni.serving.enabled", "YES",
                             "-omni.serving.port", str(PORT), "-omni.socketPath", f"{SCRATCH}/omni.sock", "-omni.link.bonjour", "NO",
                             "-omni.link.port", str(PORT + 100), "-omni.link.name", "numbers", "-omni.clipboard.enabled", "NO",
                             "-omni.ocr.cache.dir", f"{SCRATCH}/ocr", "-omni.benchmark.shareResults", "NO", "-NSAppSleepDisabled", "YES",
                             # A copy that died is asked at its next launch whether to reopen its windows: never here.
                             "-ApplePersistenceIgnoreState", "YES"],
                            stdout=log, stderr=log)
    # A runaway instance is stopped, never left.
    subprocess.Popen(["/bin/zsh", "-c", f'''while kill -0 {proc.pid} 2>/dev/null; do
        kb=$(footprint -p {proc.pid} 2>/dev/null | awk '/Footprint:/ {{ v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }}')
        [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 {proc.pid}; sleep 3; done'''], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(240):
        if post("/mcp", '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_sources","arguments":{}}}')[0] == 200:
            state = post("/mcp", '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_sources","arguments":{}}}')[1]
            if "indexing" not in state and "loading" not in state: return
        if proc.poll() is not None: sys.exit(f"the app did not come up: {SCRATCH}/omni-{launches}.log")
        time.sleep(0.5)
    sys.exit("the app did not settle")


def post(route, body, method="POST"):
    try:
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}{route}", data=body.encode() if body is not None else None, method=method,
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e: return e.code, e.read().decode("utf-8", "replace")
    except Exception as e: return 0, str(e)


def sent(what, route, body):
    """One request; the app's answer in a few words, and whether it is still there."""
    status, text = post(route, body)
    time.sleep(0.05)
    if proc.poll() is not None:
        died.append(what); print(f"DIED   {what}", flush=True); launch(); return
    said = text
    try:
        j = json.loads(text)
        r = j.get("result", j)
        said = (r.get("content") or [{}])[0].get("text") or json.dumps(j.get("error", r))
    except Exception: pass
    print(f"alive  {what}  -> {status} {' '.join(str(said).split())[:110]}", flush=True)


def fill(name, spec):
    """Something a tool takes for a required argument, by its schema."""
    t = spec.get("type")
    if "enum" in spec: return spec["enum"][0]
    if t == "string": return {"path": NOTE, "query": "plumber", "folder": HOME}.get(name, PICTURE if "image" in name else NOTE if "path" in name or "file" in name else "plumber")
    if t in ("integer", "number"): return max(spec.get("minimum", 1), 1)
    if t == "boolean": return False
    if t == "array": return [fill(name, spec.get("items", {"type": "string"}))]
    return {}


def spliced(args, key, text, as_list):
    """`args` as JSON with `key` spelled as `text`, a number JSON can spell and Python cannot hold."""
    mark = "@@ODD@@"
    body = dict(args); body[key] = mark
    return json.dumps(body).replace(f'"{mark}"', f"[{text}, {text}, {text}, {text}]" if as_list else text)


try:
    launch()
    tools = json.loads(post("/mcp", '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')[1])["result"]["tools"]
    calls = 0
    for tool in tools:
        props, required = tool["inputSchema"].get("properties", {}), tool["inputSchema"].get("required", [])
        base = {k: fill(k, props[k]) for k in required if k in props}
        numeric = [(k, s.get("type") == "array") for k, s in props.items()
                   if s.get("type") in ("integer", "number") or (s.get("type") == "array" and s.get("items", {}).get("type") in ("integer", "number"))]
        for key, as_list in numeric:
            # A file's own arguments are tried on each kind of file a tool reads.
            paths = [NOTE, PAGE, PICTURE] if "path" in props else [None]
            for path in paths:
                args = dict(base)
                if path: args["path"] = path
                for odd in ODD:
                    calls += 1
                    sent(f"{tool['name']} {key}={odd}" + (f" ({os.path.basename(path)})" if path else ""), "/mcp",
                         f'{{"jsonrpc":"2.0","id":{calls},"method":"tools/call","params":{{"name":"{tool["name"]}","arguments":{spliced(args, key, odd, as_list)}}}}}')
    # The REST routes' own numbers.
    rest = [("/v1/search", {"query": "plumber"}, ["top_k", "offset", "max_snippet", "min_score"]),
            ("/v1/embeddings", {"input": "plumber", "model": "omni"}, ["dimensions"]),
            ("/v1/tag", {"path": PICTURE}, ["top_k"])]
    for route, body, keys in rest:
        for key in keys:
            for odd in ODD:
                calls += 1
                sent(f"{route} {key}={odd}", route, spliced(body, key, odd, False))
    print(f"calls: {calls}  launches: {launches}  died: {len(died)}")
    for d in died: print(f"  {d}")
finally:
    if proc and proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        try: proc.wait(10)
        except Exception: proc.kill()
sys.exit(1 if died else 0)
