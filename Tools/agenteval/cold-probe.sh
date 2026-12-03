#!/bin/zsh
# The first searches of a Mac that has never run Omni, one query at a time.
#
# A renamed copy of the app (Scripts/chaos-app.sh: its own bundle id, so its own Metal cache and
# preferences) serves a fresh clone of the eval testbed's index through serve-eval.sh, with the
# copy's Metal cache moved aside first unless `keepcache`. Every eval query is then asked ONCE, in
# order, and each search over 120 ms is listed. A p50 or a p90 does not show one search of 600 ms
# among two hundred; asking each query once of a new instance and reading the worst does. The
# perf log's `passages` and `served-search` lines for the same run are in <scratch>/stderr.log.
#
#   Tools/agenteval/cold-probe.sh <bed dir> <new scratch dir> <renamed Omni.app> [keepcache]
#   SAMPLE=45 samples the process for that many seconds while the queries run (<scratch>/sample.txt).
#
# Two builds are compared in turn on the same bed, each from its own copy: old, new, old, new.
# Paths: the CLI's socket path is capped at 103 bytes, so give a short scratch dir.
set -euo pipefail
cd "${0:A:h}/../.."
BED=${1:?bed dir}; RUN=${2:?scratch dir (must not exist)}; APP=${3:?a renamed copy of Omni.app}; KEEP=${4:-}
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ $ID == io.hanxiao.omni ]] && { echo "that is the app itself: give a renamed copy (Scripts/chaos-app.sh), never the user's Omni" >&2; exit 1; }
CACHE="$(getconf DARWIN_USER_CACHE_DIR)$ID/com.apple.metal"
if [[ -z $KEEP && -d $CACHE ]]; then mv "$CACHE" "${RUN:h}/metal-aside-${RUN:t}"; echo "Metal cache of $ID moved aside"; fi
defaults delete "$ID" >/dev/null 2>&1 || true
OMNI_SEARCH_TIMING=1 OMNI_PERF_LOG=1 \
EXTRA_ARGS="-omni.computeUnit gpu -omni.computeChoicePending NO -omni.stderrFile $RUN/stderr.log ${EXTRA_ARGS:-}" \
  Tools/agenteval/serve-eval.sh "$BED" "$RUN" "$APP" 16 > "$RUN.start" 2>&1 || { cat "$RUN.start"; exit 1; }
PID=$(tail -1 "$RUN.start"); rm -f "$RUN.start"
trap 'kill $PID 2>/dev/null || true' EXIT
# The launch pass over the bed (a document the clone lacks is indexed here), then quiet.
for i in {1..120}; do grep -aq "pass-done" "$RUN/stderr.log" 2>/dev/null && break; sleep 0.5; done
sleep 5
[[ -n ${SAMPLE:-} ]] && { sample $PID $SAMPLE 1 -file "$RUN/sample.txt" >/dev/null 2>&1 & sleep 1 }
python3 - "$BED" "$RUN" <<'PY'
import json, sys, time, urllib.request
bed, run = sys.argv[1], sys.argv[2]
queries = [q["q"] for q in json.load(open(bed + "/bed.json"))["queries"]]
def ask(q, k=10):
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search", "arguments": {"query": q, "top_k": k}}}
    r = urllib.request.Request("http://127.0.0.1:51399/mcp", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t = time.perf_counter(); urllib.request.urlopen(r, timeout=60).read(); return (time.perf_counter() - t) * 1000
rows = [(i, q, ask(q)) for i, q in enumerate(queries)]
# A second shape of request, and queries nothing has cached: the first forty again, changed, five results.
rows += [(len(queries) + i, q + " 1", ask(q + " 1", 5)) for i, q in enumerate(queries[:40])]
ms = sorted(r[2] for r in rows)
slow = [r for r in rows if r[2] > 120]
print("n=%d p50=%.1f p90=%.1f max=%.1f ms; over 120 ms: %d, their sum %.0f ms"
      % (len(ms), ms[len(ms) // 2], ms[int(len(ms) * 0.9)], ms[-1], len(slow), sum(r[2] for r in slow)))
for i, q, t in slow: print("  #%-3d %7.1f ms  %s" % (i, t, q[:70]))
json.dump(rows, open(run + "/cold.json", "w"))
PY
[[ -n ${SAMPLE:-} ]] && wait
