#!/bin/zsh
# A folder's map shown after another's, through a real instance (index.md, "A number from outside").
#
# An ISOLATED Omni with two folders of notes, 12 and 360. Each folder's map is shown once, so both are kept;
# then, three times round: a file is chosen on the large one's map and the small one's is shown, and the
# large one's is zoomed into, with a file under the pointer, and the small one's is shown. A kept map
# arrives in the same turn of the main thread as the click, with what the view held of the map before
# (the file chosen, the places named) still in it for one drawing: 0.25.3 asked the map of 12 files for
# its 358th and quit. After each step: whether the app is still there. A build that holds prints
# `alive` at every step and `died: 0`.
#
#   Tools/agenteval/mapswitch-probe.sh <renamed app> <new scratch dir> [port=51395]
#
# The app is a renamed copy (Scripts/chaos-app.sh), its model on the internal disk.
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; PORT=${3:-51395}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
mkdir -p "$SCRATCH"/{home/small,home/large,index,ocr,steps} || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
python3 - "$SCRATCH/home" <<'PY'
import random, sys
home = sys.argv[1]; random.seed(4)
topics = {"garden": "tomatoes beans compost watering seeds greenhouse pruning", "boats": "ferry harbour sail tide anchor mooring keel",
          "kitchen": "worktop sink tiles oven shelves plumber cabinets", "music": "piano chord tempo rehearsal violin score concert",
          "travel": "train ticket hostel passport border luggage map", "money": "invoice budget tax receipt rent salary bank"}
def note(words): return " ".join(random.choice(words) for _ in range(60)) + ".\n"
for i in range(12): open(f"{home}/small/note-{i:02d}.md", "w").write(note(topics["garden"].split()))
for i in range(360):
    t = list(topics)[i % 6]
    open(f"{home}/large/{t}-{i:03d}.md", "w").write(note(topics[t].split()))
PY
LOG="$SCRATCH/stderr.log"
OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$SCRATCH/steps" OMNI_PERF_SCRIPT_SETTLE=0 "$APP/Contents/MacOS/Omni" \
  -omni.dbDir "$SCRATCH/index" -omni.addedFolders "(\"$SCRATCH/home/small\",\"$SCRATCH/home/large\")" -omni.modelDir "$NANO" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $PORT -omni.socketPath "$SCRATCH/omni.sock" \
  -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name mapswitchprobe \
  -omni.clipboard.enabled NO -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
  -omni.ocr.cache.dir "$SCRATCH/ocr" -omni.stderrFile "$LOG" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES >> "$LOG.out" 2>&1 &
PID=$!
( while kill -0 $PID 2>/dev/null; do
    kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
    [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
    sleep 2
  done ) </dev/null >/dev/null 2>&1 &
stop() { kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done; kill -9 $PID 2>/dev/null || true; }
trap stop EXIT INT TERM
for i in {1..600}; do grep -aq "pass-done" "$LOG" 2>/dev/null && break; kill -0 $PID 2>/dev/null || break; sleep 0.5; done
grep -aq "pass-done" "$LOG" 2>/dev/null || { echo "Omni did not come up; see $LOG" >&2; exit 1; }

N=0
step() {
  printf '%s\n' "$@" > "$SCRATCH/steps/$N.tmp" && mv "$SCRATCH/steps/$N.tmp" "$SCRATCH/steps/$N"
  for i in {1..400}; do [[ -e "$SCRATCH/steps/$N.done" ]] && break; kill -0 $PID 2>/dev/null || break; sleep 0.05; done
  N=$((N + 1))
}
# What the map's own line says of it, after a step that asks for one.
say() {
  if kill -0 $PID 2>/dev/null; then print -r -- "$1: alive  $(grep -a "mapview " "$LOG" | tail -1 | sed 's/^.*mapview /mapview /' | cut -c1-140)"
  else print -r -- "$1: DIED"; fi
}
sleep 3
step "frame:1280x800" "front"; sleep 1
step "map:$SCRATCH/home/small"; sleep 6; step "mapview:whole"; sleep 0.5; say "the small folder's map"
step "map:$SCRATCH/home/large"; sleep 10; step "mapview:whole"; sleep 0.5; say "the large folder's map"
for k in 1 2 3; do
  kill -0 $PID 2>/dev/null || break
  step "mapview:file:music-357.md"; sleep 1; say "a file chosen on the large one"
  step "map:$SCRATCH/home/small"; sleep 2; step "mapview:whole"; sleep 0.3; say "then the small one ($k)"
  kill -0 $PID 2>/dev/null || break
  step "map:$SCRATCH/home/large"; sleep 2; step "mapview:zoom:6"; sleep 1.5; step "mapview:hover:money-359.md"; sleep 0.5; say "the large one zoomed into, a file under the pointer"
  step "map:$SCRATCH/home/small"; sleep 2; step "mapview:whole"; sleep 0.3; say "then the small one ($k)"
  kill -0 $PID 2>/dev/null || break
  step "map:$SCRATCH/home/large"; sleep 2
done
if kill -0 $PID 2>/dev/null; then echo "died: 0"; else echo "died: 1"; trap - EXIT; exit 1; fi
