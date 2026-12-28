#!/usr/bin/env python3
"""The collector against what anyone could send it, on this Mac alone: python3 -I worker/test.py

Starts `wrangler dev` on a database, a store and a salt of its own in a temporary folder, and stops it.
Also holds the rows the worker takes (src/index.ts, ROWS) against the rows the app sends (BenchTable.swift).
"""
import json, os, re, signal, socket, subprocess, sys, tempfile, time, urllib.error, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = int(os.environ.get("PORT", 8797))
URL = f"http://127.0.0.1:{PORT}/omni/profiling"
failed = 0


def check(name, got, want):
    global failed
    ok = got == want
    failed += not ok
    print(("ok    " if ok else "FAIL  ") + name + ("" if ok else f": got {got}, want {want}"))


def app_rows():
    """(group, task, unit) of every row BenchTable can make, read from its source."""
    s = open(os.path.join(HERE, "../Sources/OmniKit/Paper/BenchTable.swift"), encoding="utf-8").read()
    rows = {(g, t, "ms") for g, t in re.findall(r'^\s+latency\("([^"]+)", "([^"]+)"', s, re.M)}
    rows |= set(re.findall(r'^\s+value\("([^"]+)", "([^"]+)", "([^"]+)"', s, re.M))
    groups = re.findall(r'"([^"]+)"', re.search(r"let groups = \[(.*?)\]", s, re.S)[1])
    rows |= {("Conditions", t, "%") for t in groups if t != "Conditions"} | {("Conditions", "Whole run", "%")}
    ladder = re.search(r"\[125_000.*", open(os.path.join(HERE, "../Sources/OmniKit/Paper/PaperCaseCatalog.swift"), encoding="utf-8").read())[0]
    sizes = [int(n.replace("_", "")) for n in re.findall(r"\d+_[\d_]+", ladder)]
    return rows | {("Mechanisms", f"One-bit scan speedup, {f'{n // 10**6}M' if n % 10**6 == 0 else f'{n // 1000}k'} rows", "x") for n in sizes}


def worker_tasks():
    """Every task the worker's ROWS name, beside the groups that are the tasks of Conditions."""
    s = open(os.path.join(HERE, "src/index.ts"), encoding="utf-8").read()
    rows = re.search(r"const ROWS.*?\n};", s, re.S)[0]
    return set(re.findall(r'"([^"]+)"', rows)) - {u for _, _, u in app_rows()}


def upload(**over):
    run = str(uuid.uuid4()).upper()
    table = [{"g": g, "t": t, "u": u, "c": {"cpu": 1.0, "gpu": 0.0} if g == "Conditions" else {"p50": 1.234, "p95": 2, "p99": 3, "max": 4} if u == "ms" else {"value": 5}}
             for g, t, u in sorted(app_rows())]
    b = {"runId": run, "appVersion": "0.25.2", "datasetVersion": "bench-v12", "model": "nano", "status": "complete",
         "hardware": {"chip": "Apple M4 Pro", "hwModel": "Mac16,8", "releaseYear": 2024, "macosVersion": "26.7.1", "memoryBytes": 48 * 2**30,
                      "vramBytes": 40 * 2**30, "cpuCores": 14, "diskInternal": True, "diskFileSystem": "apfs"},
         "metrics": {"files": 300, "scanned": 300, "failed": 0, "seconds": 12.5, "filesPerSec": 24, "tokens": 500000, "tokensPerSec": 40000,
                     "errorRate": 0, "peakVramDeltaBytes": 1000},
         "table": table, "report": f"Benchmark\n# ====\nexport.suite=bench-v12\nrun.id={run}\nhw.chip=Apple M4 Pro\n"}
    b.update(over)
    return b


def send(body, ip="198.51.100.1", method="POST", headers=None, path=""):
    data = body if isinstance(body, (bytes, type(None))) or hasattr(body, "__next__") else json.dumps(body).encode()
    h = {"Content-Type": "application/json", "CF-Connecting-IP": ip} | (headers or {})
    try:
        r = urllib.request.urlopen(urllib.request.Request(URL + path, data=data, method=method, headers=h), timeout=30)
        return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers
    except (urllib.error.URLError, ConnectionError) as e:
        return "cut off", str(e).encode(), {}   # the worker had its answer before the body was sent whole


def main():
    env = os.environ | {"WRANGLER_SEND_METRICS": "false", "CI": "1"}
    config = open(os.path.join(HERE, "wrangler.toml"), encoding="utf-8").read()
    own = os.path.join(HERE, ".wrangler-test.toml")

    def serve(tests, config, *more):
        with socket.socket() as s:
            if s.connect_ex(("127.0.0.1", PORT)) == 0: sys.exit(f"port {PORT} is taken")
        open(own, "w").write(config)
        with tempfile.TemporaryDirectory() as state:
            run = lambda *a: subprocess.run(["wrangler", *a, "--persist-to", state], cwd=HERE, env=env, capture_output=True, text=True, check=True).stdout
            run("d1", "execute", "omni-profiling", "--local", "--file", "schema.sql")
            log = open(os.path.join(state, "dev.log"), "w")
            dev = subprocess.Popen(["wrangler", "dev", "-c", own, "--port", str(PORT), "--persist-to", state, "--test-scheduled", "--inspector-port", "0", *more],
                                   cwd=HERE, env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                for _ in range(120):
                    try: urllib.request.urlopen(URL + "-not-here", timeout=2)
                    except urllib.error.HTTPError: break
                    except Exception: time.sleep(0.5)
                else: sys.exit("wrangler dev did not start:\n" + open(log.name).read()[-2000:])
                tests(lambda q: json.loads(run("d1", "execute", "omni-profiling", "--local", "--json", "--command", q))[0]["results"])
            finally:
                os.killpg(dev.pid, signal.SIGTERM); dev.wait(timeout=20); os.remove(own)

    salt = ("--var", "RATE_SALT:only-a-test")
    # As it is deployed, then with no limit a minute, so that the other limits are what the rest meets.
    serve(burst, config, *salt)
    serve(unsalted, config)
    serve(tests, re.sub(r"limit = \d+", "limit = 100000", config), *salt)
    print(f"{failed} failed" if failed else "all passed")
    sys.exit(failed > 0)


def burst(sql):
    got = [send(b"{", ip="192.0.2.9")[0] for _ in range(14)]
    check("one source, 10 a minute", got, [400] * 10 + [429] * 4)
    check("and what is over it reaches no database", sql("SELECT count FROM rate_day")[0]["count"], 10)


def unsalted(sql):
    check("without a salt nothing is taken", (send(upload())[0], sql("SELECT COUNT(*) n FROM rate_day")[0]["n"]), (503, 0))


def tests(sql):
    ip = (f"203.0.113.{n}" for n in range(1, 255)).__next__   # a new source each, so no test spends another's limit
    code = lambda b, **k: send(b, ip=ip(), **k)[0]

    good = upload()
    check("a run is taken", code(good), 204)
    stored = sql("SELECT * FROM profiling_runs")
    check("and is one row", len(stored), 1)
    have = {(r["g"], r["t"], r["u"]) for r in json.loads(stored[0]["bench_table"])}
    check("every row the app sends is kept", sorted(app_rows() - have), [])
    check("and the worker knows no other", worker_tasks() - {t for _, t, _ in app_rows()}, {"Conditions"})
    check("sent again it is still one row", (code(good), sql("SELECT COUNT(*) n FROM profiling_runs")[0]["n"]), (204, 1))

    def bad(name, want=400, **over): check(f"refused: {name}", code(upload(**over)), want)
    hw = upload()["hardware"]
    bad("an older suite", datasetVersion="bench-v10")
    bad("the first dataset, with a report", datasetVersion="profiling-v1")
    bad("a run id that is a path", runId="../../../../etc/passwd-0000-0000-0000")
    bad("a chip with markup", hardware=hw | {"chip": "<script>alert(1)</script>"})
    bad("a chip with a word of its own", hardware=hw | {"chip": "Apple M4 buy at example.com"})
    bad("a chip of 10,000 letters", hardware=hw | {"chip": "Apple M4 " + "a" * 10000})
    bad("a version that is no number", appVersion="x")
    bad("a model with a path", model="../nano")
    bad("a memory size of nothing", hardware=hw | {"memoryBytes": 0})
    bad("a table that is no list", table={"g": 1})
    bad("a table of rows nobody has", table=[{"g": "Search", "t": "Buy now", "u": "ms", "c": {"value": 1}}])
    bad("the prototype as a group", table=[{"g": "__proto__", "t": "toString", "u": "ms", "c": {"value": 1}}])
    bad("a list where a name goes", table=[{"g": ["Indexing"], "t": "Text indexing", "u": "ms", "c": {"value": 1}}])
    bad("a cell that is text", table=[{"g": "Indexing", "t": "Text indexing", "u": "tokens/s", "c": {"value": "1"}}])
    bad("a cell nobody has", table=[{"g": "Indexing", "t": "Text indexing", "u": "tokens/s", "c": {"__proto__x": 1}}])
    bad("no report", report=None)
    bad("a report of another run", report="\nexport.suite=bench-v12\nrun.id=x\n")
    esc = upload(); esc["report"] += "\x1b]0;title\x07"
    check("refused: a report that writes to the terminal", code(esc), 400)
    check("refused: a body that is no JSON", code(b"{"), 400)
    check("refused: a body that is null", code(b"null"), 400)
    check("refused: 100,000 brackets", code(b"[" * 100000), 400)
    # A run that is right in everything but its length: only the limit can refuse it.
    long = json.dumps(upload()).encode(); long += b" " * (512 * 1024 + 1 - len(long))
    check("refused: a body too long", code(long) in (400, "cut off"), True)
    chunks = (long[i:i + 65536] for i in range(0, len(long), 65536))
    check("refused: a body too long that does not say so", code(chunks, headers={"Transfer-Encoding": "chunked"}) in (400, "cut off"), True)
    check("one byte shorter is taken", code(long[:-1]), 204)
    check("refused: a form another site could post", code(json.dumps(good).encode(), headers={"Content-Type": "text/plain"}), 415)
    status, _, h = send(None, method="OPTIONS", headers={"Origin": "https://example.com", "Access-Control-Request-Method": "POST"})
    check("no other site is let in", (status, h.get("Access-Control-Allow-Origin")), (405, None))
    check("other methods", [send(None, method=m)[0] for m in ("PUT", "DELETE", "PATCH")], [405] * 3)
    check("other paths", send(None, method="GET", path="/x/omni/profiling")[0], 404)
    check("none of it was stored", sql("SELECT COUNT(*) n FROM profiling_runs")[0]["n"], 2)

    mixed = upload(); mixed["table"].append({"g": "Queries", "t": "Buy now", "u": "ms", "c": {"value": 1}}); mixed["table"][0]["u"] = "<b>"
    check("a row nobody has is left out of a run", code(mixed), 204)
    text = json.dumps(sql("SELECT bench_table FROM profiling_runs"))
    check("and its words with it", ("Buy now" in text, "<b>" in text), (False, False))
    before = sql("SELECT COUNT(*) n FROM profiling_runs")[0]["n"]
    check("a run that failed in part, and one on weights without a name", (code(upload(status="partial")), code(upload(model="unknown"))), (204, 204))
    check("are not in the table", sql("SELECT COUNT(*) n FROM profiling_runs")[0]["n"], before)

    one = [send(upload(), ip="192.0.2.7")[0] for _ in range(22)]
    check("one source, 20 a day", (one.count(204), one[-2:]), (20, [429, 429]))
    six = [send(b"{", ip=f"2001:db8:1:2:{n:x}::1")[0] for n in range(1, 23)]
    check("a source with 22 addresses in one IPv6 network is one", (six.count(400), six[-2:]), (20, [429, 429]))
    check("the next network is another", send(b"{", ip="2001:db8:1:3::1")[0], 400)
    rest = [code(upload()) for _ in range(60)]
    check("60 a day in all", (sql("SELECT count FROM rate_day WHERE source = 'all'")[0]["count"], rest[-1]), (60, 429))
    text = json.dumps(sql("SELECT * FROM rate_day"))
    check("no address is stored", ("192.0.2" in text, "2001:db8" in text, "203.0.113" in text), (False, False, False))

    sql("INSERT INTO rate_day VALUES ('yesterday', 1, 3)")
    urllib.request.urlopen(f"http://127.0.0.1:{PORT}/__scheduled?cron=0+0+*+*+*", timeout=10).read()
    check("yesterday is forgotten and today is not", (sql("SELECT COUNT(*) n FROM rate_day WHERE day < 1000")[0]["n"], sql("SELECT COUNT(*) n FROM rate_day")[0]["n"] > 0), (0, True))

    status, body, h = send(None, method="GET")
    d = json.loads(body)
    check("the table answers", (status, sorted(d), sorted(d["bench"])), (200, ["bench", "updatedAt"], ["datasetVersion", "latestVersion", "machines", "rows", "runs"]))
    check("with no run's id or time", "runId" in body.decode() or "created" in body.decode(), False)
    check("and is kept for two minutes", h.get("Cache-Control"), "public, max-age=120")


if __name__ == "__main__":
    main()
