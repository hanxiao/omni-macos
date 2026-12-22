#!/bin/zsh
# The upgrade from v5 to v5.1 through the app, at speed and under kill (index.md, "v5.1").
#
# A renamed copy of the app (Scripts/chaos-app.sh) indexes <corpus> with the v5 model and quits;
# the index is cloned. The same index is then opened under v5.1 twice: left to finish (clean), with
# a search served every 200 ms while it works; and SIGKILLed at each delay after launch, relaunched
# every time, then left to finish (killed). Each ends with storeaudit and searchreal under v5.1, on
# clones: the stamp must be v5.1, no file holding a picture's or a sound's rows may have been read
# before the campaign began, no such row may still be v5's, the two arms' rows must agree within the
# rounding of a batch (vecdiff: a kill regroups what is embedded together, so no digest can), and
# the text answers must be the v5 index's own (its text rows are kept).
#
#   Tools/agenteval/upgrade-probe.sh <renamed Omni.app> <new scratch> <v5 model> <v5.1 model> <corpus> [delays s...]
#
# Models and corpus on the internal disk: the renamed copy has none of the app's grants.
set -uo pipefail
cd "${0:A:h}/../.."
APP=${1:?renamed Omni.app}; RUN=${2:?new scratch dir}; V5=${3:?v5 model}; V51=${4:?v5.1 model}; CORPUS=${5:?corpus}
shift 5; DELAYS=(${@:-3 6 10})
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ $ID == io.hanxiao.omni ]] && { echo "that is the app itself: give a renamed copy (Scripts/chaos-app.sh)" >&2; exit 1; }
[[ -e $RUN ]] && { echo "$RUN exists" >&2; exit 1; }
VERIFY=.build/release/omni-verify
[[ -x $VERIFY ]] || { echo "build omni-verify first (swift build -c release --product omni-verify)" >&2; exit 1; }
mkdir -p "$RUN"; RUN=${RUN:A}; CORPUS=${CORPUS:A}
PID=0
trap '[[ $PID != 0 ]] && kill -9 $PID 2>/dev/null' EXIT

launch() {  # <tag> <model> <index dir> [serve]
  local serve=NO; [[ ${4:-} == serve ]] && serve=YES
  OMNI_PERF_LOG=1 "$APP/Contents/MacOS/Omni" -omni.dbDir "$3" -omni.modelDir "$2" -omni.addedFolders "(\"$CORPUS\")" \
    -omni.ephemeralUIState YES -omni.serving.enabled $serve -omni.serving.port 51399 -omni.socketPath "$RUN/omni.sock" \
    -omni.link.bonjour NO -omni.link.port 51499 -omni.link.name upgrade -omni.clipboard.enabled NO \
    -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$RUN/$1.log" -NSAppSleepDisabled YES > "$RUN/$1.out" 2>&1 &
  PID=$!
  # A runaway instance is stopped, never left.
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 24 * 1048576 )) && kill -9 $PID
      sleep 3
    done ) </dev/null >/dev/null 2>&1 &
}
logs() { cat "$RUN/$1.log" "$RUN/$1.out" 2>/dev/null }
settle() {  # <tag>: a whole pass, then the log quiet for 10 s
  for i in {1..2400}; do logs $1 | grep -aq "pass-done.*cancelled=0" && break; sleep 0.5; done
  local last=-1 same=0 size
  while (( same < 10 )); do size=$(logs $1 | wc -c); [[ $size == $last ]] && same=$((same + 1)) || same=0; last=$size; sleep 1; done
}
quit() { kill $PID 2>/dev/null; for i in {1..120}; do kill -0 $PID 2>/dev/null || { PID=0; return 0 }; sleep 0.25; done; kill -9 $PID; PID=0 }
media_state() {  # <index dir>: the stamp, and the files holding media rows read before / after the campaign began
  local c=$RUN/read-$RANDOM; cp -c -R "$1" "$c"
  sqlite3 "$c/index.sqlite" "
    WITH m AS (SELECT f.indexed_at t FROM files f WHERE EXISTS (SELECT 1 FROM occurrence o JOIN chunk c ON c.id = o.chunk_id
               WHERE o.file_id = f.id AND c.kind != 0)),
         s AS (SELECT CAST(substr(value, instr(value, ' ') + 1) AS REAL) t0 FROM meta WHERE key = 'media_campaign')
    SELECT 'stamp=' || ifnull((SELECT value FROM meta WHERE key = 'media_generation'), 'v5')
      || ' media_files=' || (SELECT count(*) FROM m)
      || ' read_before_campaign=' || ifnull((SELECT count(*) FROM m, s WHERE m.t < s.t0), 'no campaign');"
  rm -rf "$c"
}
rows() {  # <index dir> <out>: each file's rows by kind, "path<TAB>kind<TAB>rows", sorted
  local c=$RUN/rows-$RANDOM; cp -c -R "$1" "$c"
  sqlite3 -separator $'\t' "$c/index.sqlite" "
    SELECT d.path || '/' || f.name, k.name, count(*) FROM files f JOIN dirs d ON d.id = f.dir_id
      JOIN occurrence o ON o.file_id = f.id JOIN chunk c ON c.id = o.chunk_id JOIN kinds k ON k.code = c.kind
      GROUP BY f.id, c.kind ORDER BY 1, 2;" > "$2"
  rm -rf "$c"
}
check() {  # <arm>
  local c=$RUN/check-$1; cp -c -R "$RUN/$1" "$c"
  $VERIFY storeaudit "$c/index.sqlite" 2>&1 | tail -1 | sed "s/^/$1 storeaudit: /"
  OMNI_SEARCHREAL_DUMP=$RUN/$1.dump $VERIFY searchreal "$V51" "$c/index.sqlite" 5 2>&1 | grep SEARCHREAL | sed "s/^/$1 /"
  echo "$1 $(media_state "$RUN/$1")"
  rm -rf "$c"
}

echo "== v5 index of $CORPUS"
launch v5 "$V5" "$RUN/index"; settle v5; quit
logs v5 | grep -a "pass-done" | head -1 | sed 's/^.*pass-done/v5 pass-done/'
cp -c -R "$RUN/index" "$RUN/v5"
echo "v5 $(media_state "$RUN/v5")"

echo "== clean: v5.1, a search every 200 ms"
cp -c -R "$RUN/v5" "$RUN/clean"
launch clean "$V51" "$RUN/clean" serve
python3 - "$RUN" <<'PY' &
import json, sys, time, urllib.request
run = sys.argv[1]
qs = ["a dog on a beach", "invoice total", "a red car", "meeting notes", "a cat asleep", "flight to Tokyo"]
lat, t_end = [], time.time() + 600
def done():
    for f in ("clean.log", "clean.out"):
        try:
            if "pass-done" in open(run + "/" + f, errors="ignore").read(): return True
        except Exception: pass
    return False
i = 0
while time.time() < t_end and not done():
    body = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search", "arguments": {"query": qs[i % len(qs)], "top_k": 10}}}
    r = urllib.request.Request("http://127.0.0.1:51399/mcp", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t = time.perf_counter()
    try: urllib.request.urlopen(r, timeout=30).read(); lat.append((time.perf_counter() - t) * 1000)
    except Exception: pass
    i += 1; time.sleep(0.2)
lat.sort()
p = lambda q: lat[min(len(lat) - 1, int(len(lat) * q))] if lat else 0
print("clean searches during the campaign: n=%d p50=%.0f p90=%.0f max=%.0f ms" % (len(lat), p(0.5), p(0.9), lat[-1] if lat else 0))
PY
PROBE=$!
settle clean; wait $PROBE; quit
logs clean | grep -a "pass-done" | head -1 | sed 's/^.*pass-done/clean pass-done/'

echo "== killed: v5.1, SIGKILL at ${DELAYS[*]} s"
cp -c -R "$RUN/v5" "$RUN/killed"
k=0
for d in $DELAYS; do
  k=$((k + 1))
  launch killed-$k "$V51" "$RUN/killed"; sleep $d; kill -9 $PID; wait $PID 2>/dev/null; PID=0
  echo "killed at ${d}s: $(media_state "$RUN/killed")"
done
launch killed-end "$V51" "$RUN/killed"; settle killed-end; quit
logs killed-end | grep -a "pass-done" | head -1 | sed 's/^.*pass-done/killed-end pass-done/'

echo "== checks"
check clean; check killed
c=$RUN/check-v5; cp -c -R "$RUN/v5" "$c"
OMNI_SEARCHREAL_DUMP=$RUN/v5.dump $VERIFY searchreal "$V51" "$c/index.sqlite" 5 2>&1 | grep SEARCHREAL | sed "s/^/v5 index under v5.1 /"; rm -rf "$c"
rows "$RUN/v5" "$RUN/v5.rows"; rows "$RUN/clean" "$RUN/clean.rows"; rows "$RUN/killed" "$RUN/killed.rows"
echo "rows by file and kind: v5 $(wc -l < "$RUN/v5.rows" | tr -d ' ') lines, $(awk -F'\t' '{ s += $3 } END { print s }' "$RUN/v5.rows") rows"
cmp -s "$RUN/v5.rows" "$RUN/clean.rows" && echo "rows: v5 = clean" || { echo "rows: v5 != clean"; diff "$RUN/v5.rows" "$RUN/clean.rows" | head -20 }
cmp -s "$RUN/clean.rows" "$RUN/killed.rows" && echo "rows: clean = killed" || { echo "rows: clean != killed"; diff "$RUN/clean.rows" "$RUN/killed.rows" | head -20 }
vectors() {  # <arm A> <arm B> [--within c]: vecdiff on clones, into $RUN/<A>-<B>.vec
  local a=$RUN/vec-$1 b=$RUN/vec-$2; cp -c -R "$RUN/$1" "$a"; cp -c -R "$RUN/$2" "$b"
  $VERIFY vecdiff "$a/index.sqlite" "$b/index.sqlite" ${@:3} 2>/dev/null > "$RUN/$1-$2.vec"; local r=$?
  rm -rf "$a" "$b"; return $r
}
vectors clean killed --within 0.999 && echo "vectors: clean = killed within rounding" || echo "vectors: clean != killed ($RUN/clean-killed.vec)"
grep -a "worst cosine" "$RUN/clean-killed.vec" | sed 's/^/  /'
for arm in clean killed; do
  vectors v5 $arm
  awk -v arm=$arm '$1 != "text" && $2 == "identical" { kept += $3; moved += $5 }
    END { print arm ": media rows still v5'"'"'s " kept + 0 ", embedded again " moved + 0 (kept ? "  <- WRONG" : "") }' "$RUN/v5-$arm.vec"
done
cmp -s "$RUN/clean.dump" "$RUN/killed.dump" && echo "answers: clean = killed" || echo "answers: $(diff "$RUN/clean.dump" "$RUN/killed.dump" | grep -c '^<') lines differ in the last digits or a near-tie (diff $RUN/clean.dump $RUN/killed.dump)"
cmp -s <(grep -a '^kind:text/' "$RUN/v5.dump") <(grep -a '^kind:text/' "$RUN/clean.dump") \
  && echo "text answers: v5 index = upgraded" || echo "text answers: v5 index != upgraded (kind:text lines of $RUN/v5.dump, $RUN/clean.dump)"
