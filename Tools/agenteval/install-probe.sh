#!/bin/zsh
# Installs and builds beside the user's files: what they cost a search, and a save.
#
# An isolated Omni over 3,000 notes; an install of 40,000 files in 9,000 folders lands in a project's
# node_modules (excluded by the default rules) every 25 s and the one before it is removed. Meanwhile one
# client searches every 100 ms and a note is saved every 10 s: the search times, and how long until each
# note is in the index. LOWPRI=1 holds the app to the efficiency cores, as macOS does an app in the back.
#
#   Tools/agenteval/install-probe.sh <renamed app> <new scratch dir> [seconds=150] [port=51396]
# Before 2026-12-22 each folder of such an install was walked and each file looked up on the queue searches
# wait for, and a batch cut short by the next change began again whole (index.md, "The batch that began again").
set -u
NANO=${MODEL:-$("${0:A:h}/../installed-model.sh")} || exit 1
APP=${1:?app bundle}; S=${2:?new scratch dir}; SECS=${3:-150}; PORT=${4:-51396}
[[ -e $S ]] && { echo "$S exists; give a new scratch dir" >&2; exit 1; }
curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && { echo "something already serves $PORT" >&2; exit 1; }
R=$S/root; mkdir -p $R/notes $R/site $S/db
python3 -I - $R/notes $S/pkg <<'PY'
import os, random, sys
rng = random.Random(3); words = "garden invoice harbor lantern meeting budget orchard violin glacier tenant pipeline receipt".split()
for i in range(3000):
    d = os.path.join(sys.argv[1], f"g{i % 40:02d}"); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, f"note-{i:05d}.md"), "w").write(f"Note {i}. " + " ".join(rng.choice(words) for _ in range(180)))
n = 0
for p in range(1500):
    for sub in ("", "lib", "lib/util", "lib/util/deep", "dist", "types"):
        d = os.path.join(sys.argv[2], f"pkg-{p:04d}", sub); os.makedirs(d, exist_ok=True)
        for f in ("index.js", "readme.md", "package.json", "main.d.ts")[: 4 if sub in ("", "lib") else 5]:
            open(os.path.join(d, f), "w").write(f"// {p} {sub} {f}\nmodule {rng.choice(words)}\n"); n += 1
print(f"an install is {n} files")
PY
PRI=(); [[ ${LOWPRI:-} == 1 ]] && PRI=(taskpolicy -c background)
OMNI_PERF_LOG=1 $PRI "$APP/Contents/MacOS/Omni" -omni.dbDir $S/db -omni.addedFolders "(\"$R\")" \
  -omni.modelDir "$NANO" -omni.ephemeralUIState YES \
  -omni.serving.enabled YES -omni.serving.port $PORT -omni.socketPath $S/omni.sock \
  -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name installprobe -omni.clipboard.enabled NO \
  -omni.ocr.cache.dir $S/ocr -omni.benchmark.shareResults NO -NSAppSleepDisabled YES > $S/omni.log 2>&1 &
P=$!
trap 'kill $P 2>/dev/null' EXIT
for i in {1..240}; do grep -q "pass-done" $S/omni.log 2>/dev/null && break; sleep 0.5; done
grep -q "pass-done" $S/omni.log || { echo "the first pass did not end; see $S/omni.log" >&2; exit 1; }
python3 -I - $PORT $R $S/pkg $SECS $P <<'PY'
import http.client, json, os, shutil, subprocess, sys, threading, time
port, root, pkg, secs, pid = int(sys.argv[1]), sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5]
end = time.time() + secs
def tool(conn, name, args):
    conn.request("POST", "/mcp", json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}),
                 {"Content-Type": "application/json", "Accept": "application/json"})
    r = json.loads(conn.getresponse().read())["result"]
    return "\n".join(c.get("text", "") for c in r["content"])
ms, landed, waiting = [], [], {}
def search():
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60); i = 0
    words = ["harbor budget", "violin lantern", "orchard receipt", "glacier tenant", "meeting invoice"]
    while time.time() < end:
        t = time.time(); tool(c, "search", {"query": f"{words[i % 5]} {i}", "top_k": 5}); ms.append((time.time() - t) * 1000); i += 1; time.sleep(0.1)
def installs():
    k = 0
    while time.time() < end:
        t = time.time(); d = os.path.join(root, "site", f"app{k % 2}", "node_modules"); os.makedirs(os.path.dirname(d), exist_ok=True)
        subprocess.run(["cp", "-c", "-R", pkg, d]); shutil.rmtree(os.path.join(root, "site", f"app{(k + 1) % 2}", "node_modules"), ignore_errors=True)
        k += 1; time.sleep(max(0, 25 - (time.time() - t)))
for f in (search, installs): threading.Thread(target=f, daemon=True).start()
c = http.client.HTTPConnection("127.0.0.1", port, timeout=60); born = {}; n = 0; last = 0
while time.time() < end + 30:
    now = time.time()
    if now < end and now - last >= 10:
        p = os.path.join(root, "notes", f"saved-{n}.md"); open(p, "w").write(f"Saved note {n}: the okapi ledger {n}."); born[p] = now; n += 1; last = now
    if born:
        text = tool(c, "file_status", {"paths": list(born)})
        for line in text.split("\n"):
            for p in list(born):
                if p in line and "up to date" in line: landed.append(time.time() - born.pop(p))
    if now >= end and not born: break
    time.sleep(0.5)
cpu = subprocess.run(["ps", "-o", "time=", "-p", pid], capture_output=True, text=True).stdout.strip()
ms.sort(); landed.sort()
q = lambda v, f: v[min(len(v) - 1, int(len(v) * f))] if v else float("nan")
print(f"searches {len(ms)}: p50 {q(ms, .5):.0f} p90 {q(ms, .9):.0f} p99 {q(ms, .99):.0f} max {q(ms, 1):.0f} ms")
print(f"saves in the index: {len(landed)} of {n}, after p50 {q(landed, .5):.1f} max {q(landed, 1):.1f} s; still waiting at the end: {len(born)}; the app's CPU time {cpu}")
PY
footprint -p $P 2>/dev/null | grep -m1 -E "phys_footprint_peak|Footprint:" ; grep -c "cancelled=1" $S/omni.log | sed 's/^/passes cut short: /'
