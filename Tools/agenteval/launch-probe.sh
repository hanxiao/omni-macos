#!/bin/zsh
# A launch, from exec to the first answered search.
#
# A renamed copy of the app (Scripts/chaos-app.sh) is started on a fresh clone of the eval testbed's
# index, serving on 51399, and the time from its exec is taken at each launch line of the perf log
# (`launch store-open`, `launch engine-loaded`, `launch ready`), at the first /health that answers,
# and at the first MCP search that comes back with a hit. The engine's own lines for the same launch
# (`engine-init weights ..., then ... for the tokenizer`, `engine-selftest ...`) are in
# <scratch>/stderr.log. The instance is quit when the search has answered.
#
#   Tools/agenteval/launch-probe.sh <bed dir> <new scratch dir> <renamed Omni.app>
#   MODEL=<model dir> VARIANT=small ... for another model: the bed's index of that model
#   (`omni-verify eval <model> <bed>` builds it) and its weights.
#
# Two builds are compared in turn, each from its own copy: old, new, old, new. A copy's first launch
# after it is made is several times the rest (the system checks a new binary): leave it out.
set -euo pipefail
cd "${0:A:h}/../.."
BED=${1:?bed dir}; RUN=${2:?scratch dir (must not exist)}; APP=${3:?a renamed copy of Omni.app}
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ $ID == io.hanxiao.omni ]] && { echo "that is the app itself: give a renamed copy (Scripts/chaos-app.sh), never the user's Omni" >&2; exit 1; }
[[ -e $RUN ]] && { echo "$RUN exists" >&2; exit 1; }
VARIANT=${VARIANT:-nano}; MODEL=${MODEL:-$("${0:A:h}/../installed-model.sh" $VARIANT)}
NAME=$("${0:A:h}/../installed-model.sh" name "$MODEL")
INDEX=$(ls -d "$BED"/index-$NAME-* | grep -v -- '-[a-z]*$' | head -1)
[[ -d $INDEX ]] || { echo "no $NAME index under $BED (run omni-verify eval $MODEL $BED first)" >&2; exit 1; }
mkdir -p "$RUN"; cp -c -R "$INDEX" "$RUN/index"
python3 - "$BED" "$RUN" "$APP" "$MODEL" <<'PY'
import subprocess, sys, time, json, urllib.request, os
bed, run, app, model = sys.argv[1:5]
args = [app + "/Contents/MacOS/Omni", "-omni.dbDir", run + "/index", "-omni.addedFolders", '("%s/tree")' % bed,
        "-omni.modelDir", model, "-omni.ephemeralUIState", "YES",
        "-omni.serving.enabled", "YES", "-omni.serving.port", "51399", "-omni.socketPath", run + "/omni.sock",
        "-omni.link.bonjour", "NO", "-omni.link.port", "51499", "-omni.link.name", "agenteval", "-omni.clipboard.enabled", "NO",
        "-omni.ocr.cache.dir", run + "/ocr", "-omni.benchmark.shareResults", "NO", "-NSAppSleepDisabled", "YES",
        "-omni.computeUnit", "gpu", "-omni.computeChoicePending", "NO", "-omni.stderrFile", run + "/stderr.log"]
t0 = time.perf_counter()
p = subprocess.Popen(args, stdout=open(run + "/omni.log", "w"), stderr=subprocess.STDOUT, env=dict(os.environ, OMNI_PERF_LOG="1"))
marks = {}
def seen(word):
    try: return word in open(run + "/stderr.log", errors="ignore").read()
    except Exception: return False
def health():
    try: urllib.request.urlopen("http://127.0.0.1:51399/health", timeout=0.2).read(); return True
    except Exception: return False
def search():
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search", "arguments": {"query": "tax checklist", "top_k": 5}}}
    r = urllib.request.Request("http://127.0.0.1:51399/mcp", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    try:   # answered: a result that is not an error and lists a first hit
        result = json.loads(urllib.request.urlopen(r, timeout=30).read().decode()).get("result", {})
        return not result.get("isError") and "1. /" in "".join(c.get("text", "") for c in result.get("content", []))
    except Exception: return False
try:
    while time.perf_counter() < t0 + 60 and len(marks) < 5:
        now = (time.perf_counter() - t0) * 1000
        for word in ("launch store-open", "launch engine-loaded", "launch ready"):
            if word not in marks and seen(word): marks[word] = now
        if "health" not in marks and health(): marks["health"] = (time.perf_counter() - t0) * 1000
        if "health" in marks and "first search answered" not in marks and search(): marks["first search answered"] = (time.perf_counter() - t0) * 1000
        time.sleep(0.01)
    print("  ".join("%s %.0f ms" % (k, v) for k, v in sorted(marks.items(), key=lambda kv: kv[1])))
finally:
    p.terminate()
    try: p.wait(timeout=15)
    except Exception: p.kill()
PY
grep -a "engine-init\|engine-selftest" "$RUN/stderr.log" | sed 's/^/  /' || true
