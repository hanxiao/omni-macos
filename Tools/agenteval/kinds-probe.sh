#!/bin/zsh
# Kind codes a forced rebuild numbered as it met them (issue #37), through real instances.
#
# An OLDER build (0.26.0 or before) indexes a corpus, is made to rebuild the index (the forced pass:
# its wipe left the kind maps empty), and leaves two indexes behind:
#   C  stopped once the row sidecar was stamped: the sidecar names the numbering the rebuild wrote by.
#   D  given more files and killed before the next stamp, started again (its rows now read from SQLite,
#      by the table), given more files of every kind, one written again and one removed: two runs side
#      by side, and no sidecar that says so.
# THIS build then opens a clone of each. Printed for each: what `omni-verify kindcheck` says before and
# after, the app's own line for what it repaired, every file row's kind against its name, what a search
# held to one kind returns, and the index's shape (each file's kinds, chunk by chunk) against an index
# that never was damaged: the one before the rebuild for C, one this build writes from nothing for D.
# C's answers to twelve searches are compared before (the older build, which reads its own numbering)
# and after. KILL="0.3 0.5 0.8" also opens a clone of each that many seconds before a SIGKILL, each
# time on the index the kill left, then lets it finish: it must end in the same shape.
# Last, THIS build is made to rebuild its own index the same way: no row may be refused, and the
# sidecar's kinds are the table's. Its answers after the rebuild, from the sidecar and from SQLite are
# compared too: what changes places there, with no repair anywhere, is what an open from SQLite moves.
# Exit 1 when a shape or an answer differs.
#
#   Tools/agenteval/kinds-probe.sh <older app> <app> <new scratch dir> [port=51396]
#   both apps renamed copies (Scripts/chaos-app.sh); CORPUS=<folder> for another corpus;
#   OMNI_VERIFY=<omni-verify of this tree> (default .build/release/omni-verify)
set -uo pipefail
HERE=${0:A:h}
NANO=$("$HERE/../installed-model.sh") || exit 1
OLD=${1:?older app bundle}; APP=${2:?app bundle}; SCRATCH=${3:?scratch dir (must not exist)}; PORT=${4:-51396}
CORPUS=${CORPUS:-/Volumes/han2tb/omni-eval-2/tree}
VERIFY=${OMNI_VERIFY:-$HERE/../../.build/release/omni-verify}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
[[ -x $VERIFY ]] || { echo "no omni-verify at $VERIFY: swift build -c release --product omni-verify" >&2; exit 1; }
curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && { echo "something already serves $PORT" >&2; exit 1; }
mkdir -p "$SCRATCH/home" "$SCRATCH/index" || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
H=$SCRATCH/home/bed
cp -R "$CORPUS" "$H" || exit 1
PID=0; LOG=/dev/null; FAIL=0

mcp() { curl -s -m 30 -X POST "http://127.0.0.1:$PORT/mcp" -H 'Content-Type: application/json' \
          -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}"; }

start() {  # <label> <app> <index dir> [perf script]
  LOG=$SCRATCH/log-$1.txt; : > "$LOG"
  OMNI_PERF_SCRIPT=${4:-} OMNI_PERF_SCRIPT_SETTLE=15 OMNI_PERF_LOG=1 "$2/Contents/MacOS/Omni" \
    -omni.dbDir "$3" -omni.addedFolders "(\"$H\")" -omni.modelDir "$NANO" \
    -omni.ephemeralUIState YES -omni.serving.enabled YES -omni.serving.port $PORT \
    -omni.socketPath "$SCRATCH/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name kindsprobe \
    -omni.clipboard.enabled NO -omni.ocr.cache.dir "$SCRATCH/ocr" -omni.benchmark.shareResults NO \
    -NSAppSleepDisabled YES >> "$LOG" 2>&1 &
  PID=$!
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
      sleep 2
    done ) </dev/null >/dev/null 2>&1 &
}
# Nothing to stop is nothing to signal: `kill 0` is the whole process group, this script and its caller.
stop() {
  (( PID )) || return 0
  kill $PID 2>/dev/null; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.5; done; kill -9 $PID 2>/dev/null; PID=0; return 0
}
trap stop EXIT INT TERM

# <n> passes ended in this launch's log, then nothing at work: no source indexing or waiting, and
# nothing new in the log but its ticks, six times in a row two seconds apart.
settled() {
  for i in {1..900}; do (( $(grep -a -c "pass-done" "$LOG") >= $1 )) && break; sleep 1; done
  (( $(grep -a -c "pass-done" "$LOG") >= $1 )) || { print "  (pass $1 of this launch did not end; see $LOG)"; return 1; }
  local last=-1 same=0 n s
  for i in {1..300}; do
    n=$(grep -a -v "stat-tick\|served-search\|memory resident\|heap-relief" "$LOG" | wc -l | tr -d ' ')
    s=$(mcp list_sources '{}')
    if [[ $n == $last && -n $s && $s != *indexing* && $s != *"waiting to be"* ]]; then same=$((same + 1)); else same=0; fi
    last=$n
    (( same >= 6 )) && return 0
    sleep 2
  done
  print "  (did not go quiet in 600 s)"
}

# Every file row's kind against its name, read from SQLite as the table numbers it.
rows() {  # <index dir>
  sqlite3 -readonly "$1/index.sqlite" "
    SELECT lower(replace(f.name, rtrim(f.name, replace(f.name, '.', '')), '')) || '=' || COALESCE(k.name, 'code ' || f.kind), count(*)
      FROM files f LEFT JOIN kinds k ON k.code = f.kind GROUP BY 1 ORDER BY 1;" | tr '\n' ' '
}
# The index's shape: each file's kinds chunk by chunk, as a digest over the files in path order.
shape() {  # <index dir> <label>
  sqlite3 -readonly "$1/index.sqlite" "
    SELECT d.path || '/' || f.name, f.kind, (SELECT group_concat(kind, '') FROM (SELECT c.kind kind FROM occurrence o JOIN chunk c ON c.id = o.chunk_id
                                              WHERE o.file_id = f.id ORDER BY o.ordinal))
      FROM files f JOIN dirs d ON d.id = f.dir_id ORDER BY 1;" | sed "s|^$H/||" > "$SCRATCH/shape-$2.txt"
  print "$(wc -l < "$SCRATCH/shape-$2.txt" | tr -d ' ') files, $(sqlite3 -readonly "$1/index.sqlite" 'SELECT count(*) FROM chunk;') contents, digest $(md5 -q "$SCRATCH/shape-$2.txt" | cut -c1-12)"
}
same_shape() {  # <a> <b> <what>
  if diff -q "$SCRATCH/shape-$1.txt" "$SCRATCH/shape-$2.txt" >/dev/null; then print "   SAME SHAPE as $3"
  else FAIL=1; print "   SHAPE DIFFERS from $3:"; diff "$SCRATCH/shape-$1.txt" "$SCRATCH/shape-$2.txt" | head -12 | sed 's/^/     /'; fi
}
# Two takes of the answers: the same lines in the same order, or the same lines with answers of ONE
# score in another order (a tie is broken by where the rows stand in memory), or not the same.
same_answers() {  # <a> <b> <what>
  python3 - "$SCRATCH/answers-$1.txt" "$SCRATCH/answers-$2.txt" "$3" <<'PY' || FAIL=1
import sys
a, b = [open(p).read().splitlines() for p in sys.argv[1:3]]
what = sys.argv[3]
key = lambda l: (l.split(" | ")[0], l.split(" | ")[4])
if a == b:
    print("   SAME ANSWERS as %s: %d, in the same order (path, kind, place, score, snippet)" % (what, len(a)))
elif sorted(a) == sorted(b) and [key(l) for l in a] == [key(l) for l in b]:
    print("   THE SAME %d ANSWERS as %s; %d stand elsewhere, each among answers of its own score" % (len(a), what, sum(x != y for x, y in zip(a, b))))
else:
    print("   ANSWERS DIFFER from %s: %d lines of %d" % (what, len(set(a) ^ set(b)), len(a)))
    for l in sorted(set(a) ^ set(b))[:8]: print("     " + l[:170])
    sys.exit(1)
PY
}
# What the running instance returns when a search is held to one kind: the kinds it says and the names it gives.
QUERIES=("meeting notes about the budget" "a photo of a beach" "voice memo" "invoice total" "quarterly revenue chart"
         "recipe with tomatoes" "screenshot of code" "travel itinerary" "contract terms and conditions" "a dog in the snow"
         "presentation slide about growth" "spreadsheet of expenses")
held() {
  for k in text image scan video audio; do
    for q in "notes" "a picture" "a recording of someone speaking"; do
      curl -s -m 30 -X POST "http://127.0.0.1:$PORT/v1/search" -H 'Content-Type: application/json' -d "{\"query\":\"$q\",\"kinds\":[\"$k\"],\"top_k\":50}"; print
    done | python3 -c '
import json, sys
paths, said = set(), set()
for line in sys.stdin:
    try: d = json.loads(line)
    except Exception: continue
    for r in d.get("results", []):
        paths.add(r.get("path", "")); said.add(r.get("kind", "?"))
exts = sorted(set(p.rsplit(".", 1)[-1].lower() for p in paths))
print("   held to %s: %d files (%s), said to be %s" % (sys.argv[1], len(paths), " ".join(exts) or "none", " ".join(sorted(said)) or "nothing"))' $k
  done
}
answers() {  # <label>
  : > "$SCRATCH/answers-$1.txt"
  for q in $QUERIES; do
    curl -s -m 30 -X POST "http://127.0.0.1:$PORT/v1/search" -H 'Content-Type: application/json' \
      -d "{\"query\":\"$q\",\"top_k\":10}" | python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: d = {}
for r in d.get("results", []):
    print(sys.argv[1], "|", r.get("path", "").split("/home/bed/")[-1], "|", r.get("kind", ""), "|", r.get("locator", ""), "|", "%.4f" % float(r.get("score", 0)), "|", (r.get("snippet") or "")[:80].replace("\n", " "))' "$q" >> "$SCRATCH/answers-$1.txt"
  done
  print "   $(wc -l < "$SCRATCH/answers-$1.txt" | tr -d ' ') answers to ${#QUERIES} searches"
}
check() { "$VERIFY" kindcheck "$1/index.sqlite" | grep -E "row sidecar|file rows refused|rows refused by|VERDICT|would rewrite" | sed -e 's/^KINDCHECK /   /' -e 's/: [0-9]* ms$//'; }
said() { grep -a "^\[omni\] .*kind\|^\[omni\] repaired\|store kind codes" "$LOG" | sed 's/^/   /'; }
checked() { sqlite3 -readonly "$1/index.sqlite" "SELECT COALESCE((SELECT value FROM meta WHERE key = 'kinds_checked'), 'not yet');"; }

# This build opens <index dir>: what it says, serves and leaves.
opened() {  # <label> <index dir>
  print "== this build opens $1"
  start "new-$1" "$APP" "$2"; settled 1
  said
  sleep 24; settled 1   # the whole question, asked 20 s after an open that found nothing on the file rows
  grep -a "store kind codes: the whole" "$LOG" | sed 's/^/   /'
  grep -a "pass-done" "$LOG" | sed 's/^/   /'
  held
  [[ $1 == C ]] && answers C-after
  stop
  check "$2"
  print "   $(rows "$2")"
  print "   $(shape "$2" $1), checked: $(checked "$2")"
}
# The same open killed part-way, again and again on what the kill left, then left to finish.
killed() {  # <label> <index dir>
  print "== this build opens $1 and is killed $KILL s in, each time on what the kill left"
  for d in ${=KILL}; do
    start "kill-$1-$d" "$APP" "$2"; sleep $d; kill -9 $PID 2>/dev/null; PID=0; sleep 0.5
    print "   killed at $d s: checked=$(checked "$2"), $(grep -a -c "^\[omni\] repaired" "$LOG") repair line(s), store opened: $(grep -a -c "launch store-open" "$LOG")"
  done
  start "kill-$1-end" "$APP" "$2"; settled 1
  said
  stop
  check "$2"
  print "   $(shape "$2" $1), checked: $(checked "$2")"
}

print "== the older build indexes $(find "$H" -type f -not -name '.*' | wc -l | tr -d ' ') files"
start old-first "$OLD" "$SCRATCH/index"; settled 1
stop
print "   $(rows "$SCRATCH/index")"
print "   $(shape "$SCRATCH/index" healthy)"

print "== the older build rebuilds the index (the forced pass), and its sidecar is stamped"
start old-rebuild "$OLD" "$SCRATCH/index" "testseam:obsolete:on;testseam:updateindex"; settled 2
grep -a "pass-done" "$LOG" | sed 's/^/   /'
t0=$(date +%s)
for i in {1..200}; do
  [[ -f $SCRATCH/index/index.sqlite.rows ]] && (( $(stat -f %m "$SCRATCH/index/index.sqlite.rows") >= t0 - 20 )) && break; sleep 1
done
held; answers C-before
stop
check "$SCRATCH/index"
print "   $(rows "$SCRATCH/index")"
cp -c -R "$SCRATCH/index" "$SCRATCH/index-C"
[[ -n ${KILL:-} ]] && cp -c -R "$SCRATCH/index" "$SCRATCH/index-CK"

opened C "$SCRATCH/index-C"
same_shape C healthy "the index before the rebuild"
same_answers C-before C-after "the older build's, before"
if [[ -n ${KILL:-} ]]; then killed CK "$SCRATCH/index-CK"; same_shape CK healthy "the index before the rebuild"; fi

print "== the older build again: files arrive, and it is killed before the next stamp"
start old-arrive "$OLD" "$SCRATCH/index"; settled 1
mkdir -p "$H/later"
print "A note added while the rebuilt index was open: the harbour ferry leaves at nine." > "$H/later/ferry.md"
cp "$(find "$H" -name '*.png' -not -path '*/later/*' | sort | head -1)" "$H/later/copy-of-a-picture.png"
cp "$(find "$H" -name '*.m4a' -not -path '*/later/*' | sort | head -1)" "$H/later/copy-of-a-recording.m4a"
for i in {1..60}; do [[ $(sqlite3 -readonly "$SCRATCH/index/index.sqlite" "SELECT count(*) FROM files f JOIN dirs d ON d.id = f.dir_id WHERE d.path LIKE '%/later';") == 3 ]] && break; sleep 0.5; done
kill -9 $PID; PID=0; sleep 1
print "== and again, its rows read from SQLite: more files of every kind, one written again, one removed"
start old-second "$OLD" "$SCRATCH/index"; settled 1
print "A second note, written by the table: the lighthouse keeper logs the tide twice a day." > "$H/later/tide.md"
for ext in heic png m4a mp4 pdf pptx xlsx; do
  src=$(find "$H" -name "*.$ext" -not -path '*/later/*' | sort | tail -1)
  [[ -n $src ]] && cp "$src" "$H/later/second-run.$ext"
done
print "\nA line added after the rebuild." >> "$(find "$H" -name '*.md' -not -path '*/later/*' | sort | head -1)"
rm "$(find "$H" -name '*.txt' | sort | head -1)"
for i in {1..120}; do [[ $(sqlite3 -readonly "$SCRATCH/index/index.sqlite" "SELECT count(*) FROM files f JOIN dirs d ON d.id = f.dir_id WHERE d.path LIKE '%/later';") == 11 ]] && break; sleep 0.5; done
sleep 6; settled 1
print "   what the older build serves of it:"; held
stop
check "$SCRATCH/index"
print "   $(rows "$SCRATCH/index")"
cp -c -R "$SCRATCH/index" "$SCRATCH/index-D"
[[ -n ${KILL:-} ]] && cp -c -R "$SCRATCH/index" "$SCRATCH/index-DK"

opened D "$SCRATCH/index-D"
[[ -n ${KILL:-} ]] && killed DK "$SCRATCH/index-DK"

print "== this build indexes the same files from nothing"
mkdir "$SCRATCH/index-F"
start new-fresh "$APP" "$SCRATCH/index-F"; settled 1
stop
print "   $(shape "$SCRATCH/index-F" fresh), checked: $(checked "$SCRATCH/index-F")"
same_shape D fresh "the index written from nothing (D)"
[[ -n ${KILL:-} ]] && same_shape DK fresh "the index written from nothing (D, killed)"

print "== this build rebuilds that index (the forced pass, the same wipe), and its sidecar is stamped"
start new-rebuild "$APP" "$SCRATCH/index-F" "testseam:obsolete:on;testseam:updateindex"; settled 2
grep -a "pass-done" "$LOG" | sed 's/^/   /'
t0=$(date +%s)
for i in {1..200}; do
  [[ -f $SCRATCH/index-F/index.sqlite.rows ]] && (( $(stat -f %m "$SCRATCH/index-F/index.sqlite.rows") >= t0 - 20 )) && break; sleep 1
done
answers F-rebuilt
stop
check "$SCRATCH/index-F"
print "   $(rows "$SCRATCH/index-F")"
print "   $(shape "$SCRATCH/index-F" rebuilt)"
same_shape rebuilt fresh "the index before this build's rebuild"
[[ $("$VERIFY" kindcheck "$SCRATCH/index-F/index.sqlite") == *"VERDICT clean"* ]] || { FAIL=1; print "   THIS BUILD'S REBUILD LEFT ROWS THEIR NAMES REFUSE"; }
print "== the same index opened from its sidecar, then from SQLite"
start new-adopt "$APP" "$SCRATCH/index-F"; settled 1
grep -a "store .*sidecar\|store load" "$LOG" | head -3 | sed 's/^/   /'
answers F-sidecar; stop
same_answers F-rebuilt F-sidecar "after the rebuild"
rm -f "$SCRATCH/index-F/index.sqlite.rows"
start new-sql "$APP" "$SCRATCH/index-F"; settled 1
grep -a "store .*sidecar\|store load" "$LOG" | head -3 | sed 's/^/   /'
answers F-sqlite; stop
same_answers F-rebuilt F-sqlite "after the rebuild"
print "== instances left: $(pgrep -f "$SCRATCH/index" | wc -l | tr -d ' '); $( (( FAIL )) && print "SOMETHING DIFFERS" || print "nothing differs")"
exit $FAIL
