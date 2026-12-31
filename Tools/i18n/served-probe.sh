#!/bin/zsh
# What Omni serves, with the app in another language and region: the same text as in English (index.md, "What is
# served stays English").
#
#   Tools/i18n/served-probe.sh <renamed app> <new scratch> [control app]
#
# Two isolated instances, one after the other, on the same 1,200 notes: English with the region en_US, then German with
# de_DE (`-AppleLanguages`, `-AppleLocale`: the argument domain, that process only) on a clone of the index the English
# one wrote. Each is asked the same things through MCP over HTTP (the tools' list, the sources, searches, a file's
# status, a file read) and the answers are compared text for text. A count over a thousand is in them on purpose:
# "1,200" is "1.200" as a German Mac writes it. The German arm must also find nothing to index: an index is the same
# in every language. (Two indexes written apart rank near-ties apart, which reads as a difference and is none.)
#
# With a control app (a renamed copy of a build from before 2026-12-30) its German answers are compared with the English
# ones too, and they must DIFFER: a probe that finds nothing looks like one that asks nothing.
#
# The app is a renamed copy (Scripts/chaos-app.sh), its model on the internal disk.
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; CONTROL=${3:-}
PORT=${PORT:-51399}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && { echo "something already serves $PORT" >&2; exit 1; }
mkdir -p "$SCRATCH"/home/notes || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
python3 - "$SCRATCH/home/notes" <<'PY'
import random, sys
home = sys.argv[1]; random.seed(4)
topics = {"garden": "tomatoes beans compost watering seeds greenhouse pruning", "boats": "ferry harbour sail tide anchor mooring keel",
          "kitchen": "worktop sink tiles oven shelves plumber cabinets", "money": "invoice budget tax receipt rent salary bank"}
for i in range(1200):
    t = list(topics)[i % 4]
    open(f"{home}/{t}-{i:04d}.md", "w").write(" ".join(random.choice(topics[t].split()) for _ in range(60)) + ".\n")
PY

PID=0
stop() { (( PID )) || return 0; kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done; kill -9 $PID 2>/dev/null || true; PID=0; }
trap stop EXIT INT TERM

# arm <name> <app> <language> <region> [arm whose index to open a clone of]: ask, keep the answers in <scratch>/<name>/.
arm() {
  local NAME=$1 BUNDLE=$2 L=$3 REGION=$4 RUN="$SCRATCH/$1" FROM=${5:-}
  mkdir -p "$RUN"/{ocr,answers}
  if [[ -n $FROM ]]; then cp -c -R "$SCRATCH/$FROM/index" "$RUN/index"; else mkdir -p "$RUN/index"; fi
  OMNI_PERF_LOG=1 "$BUNDLE/Contents/MacOS/Omni" -AppleLanguages "($L)" -AppleLocale $REGION \
    -omni.dbDir "$RUN/index" -omni.addedFolders "(\"$SCRATCH/home/notes\")" -omni.modelDir "$NANO" \
    -omni.ephemeralUIState YES -omni.serving.enabled YES -omni.serving.port $PORT -omni.socketPath "$RUN/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name served \
    -omni.clipboard.enabled NO -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$RUN/stderr.log" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES \
    >> "$RUN/stdout.log" 2>&1 &
  PID=$!
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
      sleep 2
    done ) </dev/null >/dev/null 2>&1 &
  for i in {1..600}; do grep -aq "pass-done" "$RUN/stderr.log" 2>/dev/null && break; kill -0 $PID 2>/dev/null || break; sleep 0.5; done
  grep -aq "pass-done" "$RUN/stderr.log" 2>/dev/null || { echo "$NAME: Omni did not come up; see $RUN/stderr.log" >&2; stop; return 1; }
  sleep 3
  python3 - "$PORT" "$RUN/answers" "$SCRATCH/home/notes" <<'PY'
import json, sys, urllib.request
port, out, notes = sys.argv[1:4]
def rpc(method, params):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/mcp", json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
                                 {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
    return json.loads(urllib.request.urlopen(req, timeout=60).read())
def keep(name, answer):
    json.dump(answer, open(f"{out}/{name}.json", "w"), ensure_ascii=False, indent=1, sort_keys=True)
keep("initialize", rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "served-probe", "version": "1"}}))
keep("tools", rpc("tools/list", {}))
one = f"{notes}/garden-0000.md"
for name, tool, args in [
    ("sources", "list_sources", {}),
    ("search", "search", {"query": "tomatoes in the greenhouse", "top_k": 5}),
    ("search-more", "search", {"query": "the ferry at the harbour", "top_k": 30}),
    ("search-kind", "search", {"query": "invoice", "kinds": ["text"], "top_k": 3}),
    ("search-none", "search", {"query": "xylophone quartet rehearsal", "kinds": ["image"]}),
    ("status", "file_status", {"paths": [one, f"{notes}/absent.md"]}),
    ("read", "read_file", {"path": one}),
    ("refused", "search", {"query": "x", "top_k": 1e30}),
]:
    keep(name, rpc("tools/call", {"name": tool, "arguments": args}))
PY
  # What this launch's pass embedded: everything in the arm that wrote the index, nothing in the arm that opened its clone.
  echo "$NAME ($L, $REGION): $(ls "$RUN/answers" | wc -l | tr -d ' ') answers, died: $(kill -0 $PID 2>/dev/null && echo 0 || echo 1), $(grep -a "pass-done" "$RUN/stderr.log" | head -1 | sed 's/.*pass-done//' | cut -c1-110)"
  stop
}

# same <a> <b>: the answers of two arms, text for text. What no two runs repeat is taken out first: a time taken, the
# moment a file was indexed, and the run's own folder in a path.
same() {
  python3 - "$SCRATCH/$1/answers" "$SCRATCH/$2/answers" "$1" "$2" <<'PY'
import json, os, re, sys
a, b, na, nb = sys.argv[1:5]
def plain(path, name):
    text = open(path, encoding="utf-8").read().replace(f"/{name}/", "/<arm>/")
    text = re.sub(r'"(took_ms|elapsed_ms|duration_ms|ms)": [0-9.]+', r'"\1": 0', text)
    return text
differ = 0
for f in sorted(os.listdir(a)):
    x, y = plain(f"{a}/{f}", na), plain(f"{b}/{f}", nb)
    if x == y: continue
    differ += 1
    lines = [(p, q) for p, q in zip(x.split("\n"), y.split("\n")) if p != q]
    print(f"  {f}: {len(lines)} lines differ")
    for p, q in lines[:4]: print(f"    {na}: {p.strip()[:150]}\n    {nb}: {q.strip()[:150]}")
print(f"{na} against {nb}: {differ} of {len(os.listdir(a))} answers differ")
PY
}

arm en "$APP" en en_US || exit 1
arm de "$APP" de de_DE en || exit 1
same en de
if [[ -n $CONTROL ]]; then
  arm control-en "$CONTROL" en en_US && arm control-de "$CONTROL" de de_DE control-en && same control-en control-de
fi
exit 0
