#!/bin/zsh
# A symlink inside an indexed folder, through a real instance (issue #34).
#
# An ISOLATED Omni on a new index with one folder, project-alpha; project-beta beside it is never
# added. A link to beta is made inside alpha while the app runs (a folder link, a file link), then
# removed, then the app is quit and started again. After each step: what a search for words that
# are only in beta returns, and what file_status says of the link's paths. A build that keeps to
# the folder prints `beta hits: 0` at every step.
#
#   Tools/agenteval/symlink-probe.sh <app bundle> <new scratch dir> [port=51397]
#   SEED=1 first indexes a file through a link with OMNI_SYMLINK_SEED_APP (an older build), then
#   starts <app bundle> on that index: what the new build does with rows an old one left.
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; PORT=${3:-51397}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && { echo "something already serves $PORT" >&2; exit 1; }
mkdir -p "$SCRATCH/home/project-alpha/notes" "$SCRATCH/home/project-beta/deep" "$SCRATCH/index" || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
A=$SCRATCH/home/project-alpha; B=$SCRATCH/home/project-beta
print "Alpha keeps the greenhouse watering schedule: tomatoes on Monday, basil on Thursday." > $A/notes/watering.md
print "Alpha's seed order for spring: forty packets of heirloom carrots." > $A/seeds.md
print "The zebrafinch quorum ledger lists every member of the beta committee and their dues." > $B/membership.md
print "Beta readme: the quarterly zebrafinch quorum meets in the boathouse." > $B/deep/README.md
PID=0

mcp() { curl -s -m 20 -X POST "http://127.0.0.1:$PORT/mcp" -H 'Content-Type: application/json' \
          -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}"; }

start() {  # <app>
  "$1/Contents/MacOS/Omni" \
    -omni.dbDir "$SCRATCH/index" -omni.addedFolders "(\"$A\")" \
    -omni.modelDir "$NANO" \
    -omni.ephemeralUIState YES -omni.serving.enabled YES -omni.serving.port $PORT \
    -omni.socketPath "$SCRATCH/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name symlinkprobe \
    -omni.clipboard.enabled NO -omni.ocr.cache.dir "$SCRATCH/ocr" -omni.benchmark.shareResults NO \
    -NSAppSleepDisabled YES >> "$SCRATCH/omni.log" 2>&1 &
  PID=$!
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
      sleep 2
    done ) </dev/null >/dev/null 2>&1 &
  for i in {1..120}; do curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null && break; sleep 1; done
  curl -s -m 2 "http://127.0.0.1:$PORT/health" >/dev/null || { echo "Omni did not come up; see $SCRATCH/omni.log" >&2; kill $PID; exit 1; }
  settle
}
stop() { kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.5; done; kill -9 $PID 2>/dev/null || true; }
trap stop EXIT INT TERM

# Nothing indexing and nothing queued, twice in a row two seconds apart.
settle() {
  local quiet=0
  for i in {1..120}; do
    s=$(mcp list_sources '{}')
    if [[ $s == *indexing* || $s == *loading* || $s == *queued* || $s == *waiting* ]]; then quiet=0; else quiet=$((quiet + 1)); fi
    (( quiet >= 3 )) && return 0
    sleep 2
  done
  echo "  (did not settle in 240 s)"
}

report() {  # <label>
  local out; out=$(mcp search '{"query":"zebrafinch quorum ledger of the beta committee","top_k":10}')
  local hits; hits=$(print -r -- "$out" | sed 's#\\/#/#g' | grep -o 'project-beta/[^"\\ ]*\|leak-link[^"\\ ]*\|membership-link[^"\\ ]*' | sort -u | tr '\n' ' ' || true)
  local n; n=$(print -r -- "$hits" | wc -w | tr -d ' ')
  print "== $1"
  print "   beta hits: $n  $hits"
  for p in "$A/leak-link/membership.md" "$A/membership-link.md" "$B/membership.md"; do
    [[ -e $p || -L $p ]] || continue
    st=$(mcp file_status "{\"paths\":[\"$p\"]}" | python3 -c 'import json,sys
r=json.load(sys.stdin).get("result",{})
t=" ".join(c.get("text","") for c in r.get("content",[]))
print(" ".join(t.split())[:230])' 2>/dev/null || true)
    print "   file_status ${p#$SCRATCH/home/}: $st"
  done
}

if [[ -n ${SEED:-} ]]; then
  start "${OMNI_SYMLINK_SEED_APP:?the older build}"
  ln -s ../project-beta $A/leak-link; ln -s ../project-beta/membership.md $A/membership-link.md
  sleep 6; settle; report "seeded by the older build: links made while it ran"
  stop; print -- "-- older build quit; the links stay"
  start "$APP"; report "this build opened that index (links still there)"
  rm $A/leak-link $A/membership-link.md; sleep 6; settle; report "links removed"
  stop; exit 0
fi

start "$APP"
report "alpha indexed, no link"
[[ $(mcp search '{"query":"greenhouse watering schedule tomatoes","top_k":5}') == *watering.md* ]] \
  && print "   control: alpha's own file is found" || print "   CONTROL FAILED: alpha's own file is not found"
ln -s ../project-beta $A/leak-link
sleep 6; settle; report "a link to the folder made inside alpha"
ln -s ../project-beta/membership.md $A/membership-link.md
sleep 6; settle; report "a link to one file made inside alpha"
rm $A/leak-link $A/membership-link.md
sleep 6; settle; report "both links removed"
stop; print -- "-- quit"
start "$APP"; report "started again on the same index"
stop
