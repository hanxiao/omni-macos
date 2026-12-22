#!/bin/zsh
# Does a file event wait on the main thread as agents fill the History? An isolated Omni over 200
# small files, no churn, N clients searching distinct queries (each one a History row in today's
# open folder), a sentinel file every 20 s timed to "up to date", and the main thread sampled every
# 60 s into <scratch>/samples (ui.md, "The History an agent filled in a day").
#
#   Tools/agenteval/history-probe.sh <app bundle> <new scratch dir> [minutes=10] [clients=4] [port=51398]
#
# Before 2026-12-13 a sentinel waited 211 s at ~46,000 searches and the main thread was never idle;
# after, 2-5 s through 78,000.
# Never against a real index or a real History: an isolated run neither reads nor writes either.
set -u
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; S=${2:?new scratch dir}; MIN=${3:-10}; CL=${4:-4}; PORT=${5:-51398}
[[ -e $S ]] && { echo "$S exists; give a new scratch dir" >&2; exit 1; }
curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && { echo "something already serves $PORT" >&2; exit 1; }
R=$S/root; mkdir -p $R $S/db $S/samples
for i in {1..200}; do echo "Note $i about the harbor lantern and the quarterly budget $RANDOM." > $R/n-$i.txt; done
OMNI_PERF_LOG=1 "$APP/Contents/MacOS/Omni" -omni.dbDir $S/db -omni.addedFolders "(\"$R\")" \
  -omni.modelDir "$NANO" -omni.ephemeralUIState YES \
  -omni.serving.enabled YES -omni.serving.port $PORT -omni.socketPath $S/omni.sock \
  -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name historyprobe -omni.clipboard.enabled NO \
  -omni.ocr.cache.dir $S/ocr -omni.benchmark.shareResults NO -NSAppSleepDisabled YES > $S/omni.log 2>&1 &
P=$!
( while kill -0 $P 2>/dev/null; do
    gb=$(footprint -p $P 2>/dev/null | sed -n 's/.*Footprint: \([0-9]*\)[0-9.]* GB.*/\1/p' | head -1)
    [[ -n $gb ]] && (( gb >= 12 )) && { echo "footprint ${gb} GB: killed" >> $S/omni.log; kill -9 $P; }
    sleep 5
  done ) > /dev/null 2>&1 &
tool() { curl -s -m 30 http://127.0.0.1:$PORT/mcp -H 'Content-Type: application/json' -H 'MCP-Protocol-Version: 2025-11-25' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}" \
  | python3 -I -c "import json,sys;print(chr(10).join(c.get('text','') for c in json.load(sys.stdin)['result']['content']))" 2>/dev/null; }
for i in {1..360}; do grep -q "launch ready" $S/omni.log 2>/dev/null && break; sleep 0.5; done
for i in {1..120}; do tool file_status "{\"paths\":[\"$R/n-200.txt\"]}" | grep -q "up to date" && break; sleep 1; done
T0=$(date +%s); END=$(( T0 + MIN * 60 ))
for c in $(seq 1 $CL); do ( q=(garden invoice harbor lantern "quarterly budget" "salmon migration" "ferry timetable" "okapi ledger")
    while (( $(date +%s) < END )); do tool search "{\"query\":\"${q[$((RANDOM % 8 + 1))]} $RANDOM $c\",\"top_k\":5}" > /dev/null; done ) & done
( k=0; while (( $(date +%s) < END )); do sleep 60; k=$((k+1)); sample $P 3 -file $S/samples/s$k.txt >/dev/null 2>&1; done ) &
s=0
while (( $(date +%s) < END )); do
  s=$((s+1)); f=$R/sentinel-$s.txt; echo "Sentinel $s: the okapi ledger $RANDOM." > $f; born=$(date +%s); lat=-1
  while (( $(date +%s) - born < 240 )); do
    tool file_status "{\"paths\":[\"$f\"]}" | grep -q "up to date" && { lat=$(( $(date +%s) - born )); break; }
    sleep 1
  done
  echo "t=$(( born - T0 ))s sentinel=$s latency=${lat}s searches=$(grep -c 'hits=' $S/omni.log)"
  sleep $(( 20 - ($(date +%s) - born) % 20 ))
done
kill $P; wait 2>/dev/null
