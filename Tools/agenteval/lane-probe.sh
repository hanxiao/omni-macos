#!/bin/zsh
# The text of scanned PDFs on a Mac that never rests (index.md, "The text a cancel threw away").
#
# An isolated instance indexes a copy of <folder of scanned PDFs> while a file in it is written every
# CHURN seconds, so that the pass is cancelled for the watcher's batch about twice a minute; it is quit
# after MIN minutes and launched again, LAUNCHES times in all. Each minute: how many scans hold their
# page text, and the enrichment's ledger. After each launch: the lane's, the enrichment's and the
# passes' own lines.
#
#   [CHURN=3] [MIN=8] [LAUNCHES=2] Tools/agenteval/lane-probe.sh <renamed app> <folder of scanned PDFs> <new scratch> [port=51397]
#   CHURN=0: nothing is written, the quiet control: one launch, until the pass has ended and the log
#     has been still for 15 s (MIN minutes at most), and how long that took.
#   INDEX=<an index folder>: begins on a clone of that index, with the folder itself and not a copy
#     (the index's rows name its paths): an index an older build left with its scans' text owed, taken
#     with CHURN and that build, is the test of what this one makes of it.
# The app a renamed copy (Scripts/chaos-app.sh), the folder on the internal disk. Before 2026-12-31,
# 429 scans: none with its text after eight minutes of such writes, and 152 for good after a relaunch.
set -uo pipefail
HERE=${0:A:h}
APP=${1:?renamed Omni.app}; FROM=${2:?folder of scanned PDFs}; RUN=${3:?scratch dir (must not exist)}; PORT=${4:-51397}
CHURN=${CHURN:-3}; MIN=${MIN:-8}; LAUNCHES=${LAUNCHES:-2}
(( CHURN == 0 )) && LAUNCHES=1
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
[[ $ID == io.hanxiao.omni ]] && { echo "that is the app itself: give a renamed copy (Scripts/chaos-app.sh)" >&2; exit 1; }
[[ -e $RUN ]] && { echo "$RUN exists" >&2; exit 1; }
NANO=$("$HERE/../installed-model.sh") || exit 1
mkdir -p "$RUN"; RUN=${RUN:A}
if [[ -n ${INDEX:-} ]]; then
  CORPUS=${FROM:A}
  cp -c -R "$INDEX" "$RUN/index" || exit 1
else
  CORPUS=$RUN/bed
  cp -c -R "$FROM" "$CORPUS" 2>/dev/null || cp -R "$FROM" "$CORPUS" || exit 1
  mkdir -p "$RUN/index"
fi
NOTES=$CORPUS/lane-probe-notes
PID=0; CPID=0
trap '(( PID )) && kill -9 $PID 2>/dev/null; (( CPID )) && kill $CPID 2>/dev/null; rm -rf "$NOTES"' EXIT

state() {  # the scans and the ledger, read from a clone
  local c=$RUN/read-$RANDOM; cp -c -R "$RUN/index" "$c"
  sqlite3 "$c/index.sqlite" "SELECT '  scanned PDFs ' || count(*) || ', with their text ' || ifnull(sum(EXISTS (SELECT 1 FROM occurrence o
    JOIN chunk c ON c.id = o.chunk_id WHERE o.file_id = f.id AND c.kind = 0)), 0) FROM files f WHERE f.kind = 2 AND f.name LIKE '%.pdf';" 2>&1
  sqlite3 "$c/index.sqlite.enriched" "SELECT '  ledger: ' || (SELECT count(*) FROM done) || ' done' || ifnull(', ' || group_concat(k || '=' || v, ' '), '')
    FROM meta WHERE k IN ('backfilled', 'lane_owed', 'failed_passes');" 2>&1
  rm -rf "$c"
}
lines() { cat "$RUN/log$1" "$RUN/out$1" 2>/dev/null; }

for n in $(seq 1 $LAUNCHES); do
  OMNI_PERF_LOG=1 "$APP/Contents/MacOS/Omni" -omni.dbDir "$RUN/index" -omni.modelDir "$NANO" -omni.addedFolders "(\"$CORPUS\")" \
    -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $PORT -omni.socketPath "$RUN/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name lane -omni.clipboard.enabled NO \
    -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$RUN/log$n" -NSAppSleepDisabled YES > "$RUN/out$n" 2>&1 &
  PID=$!
  # A runaway instance is stopped, never left.
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 24 * 1048576 )) && kill -9 $PID
      sleep 3
    done ) </dev/null >/dev/null 2>&1 &
  if (( CHURN > 0 )); then
    mkdir -p "$NOTES"
    ( i=0; while kill -0 $PID 2>/dev/null; do i=$((i + 1)); print "note $n $i $(date +%s)\nline two of note $i" > "$NOTES/note-$((i % 40)).md"; sleep $CHURN; done ) </dev/null >/dev/null 2>&1 &
    CPID=$!
    for m in $(seq 1 $MIN); do
      sleep 60
      kill -0 $PID 2>/dev/null || { print "launch $n: the instance is gone at minute $m"; break; }
      print "launch $n, minute $m:"; state
    done
  else
    t0=$(date +%s); last=-1; same=0
    while (( $(date +%s) - t0 < MIN * 60 )) && kill -0 $PID 2>/dev/null; do
      size=$(lines $n | wc -c | tr -d ' ')
      if [[ $size == $last ]] && lines $n | grep -aq "pass-done.*cancelled=0"; then same=$((same + 1)); else same=0; fi
      (( same >= 15 )) && break
      last=$size; sleep 1
    done
    (( same >= 15 )) && print "left alone: still after $(( $(date +%s) - t0 - 15 )) s" || print "left alone: not still after $MIN minutes"
  fi
  kill $PID 2>/dev/null; for i in {1..120}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done; kill -9 $PID 2>/dev/null; PID=0
  (( CPID )) && kill $CPID 2>/dev/null; CPID=0
  print "launch $n, its lines (the last ${TAIL:-14}):"
  lines $n | grep -aE "screen-text|enrichment|pass-done" | cut -c1-170 | tail -${TAIL:-14} | sed 's/^/  /'
  print "launch $n, after the quit:"; state
done
print "instances left: $(pgrep -f "$RUN/index" | wc -l | tr -d ' ')"
