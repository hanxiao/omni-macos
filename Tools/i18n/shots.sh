#!/bin/zsh
# Omni's windows in each language, as the window server draws them (ui.md, "Eight languages").
#
# An ISOLATED Omni per language (`-AppleLanguages "(de)"`, the argument domain: this process only) on a small
# folder of notes: the welcome screen, the main window in its modes, the OCR workspace, About, the Keyboard
# Shortcuts window, the Link a Mac sheet and each Settings pane, photographed through the perf script. What to
# look for: a label that wraps or is cut, a row whose parts no longer sit on one line, text left in English.
#
#   Tools/i18n/shots.sh <renamed app> <new scratch dir> [language...]     (default: all eight)
#   PANES="general models" Tools/i18n/shots.sh ...                         only those Settings panes
#   ONLY=settings Tools/i18n/shots.sh ...                                  the Settings panes and nothing else
#
# Each instance comes to the front for its pictures (a window is drawn as its user has it), so a key typed
# meanwhile can land in it: about a minute a language.
#
# The app is a renamed copy (Scripts/chaos-app.sh), its model on the internal disk. Pictures land in
# <scratch>/<language>/.
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; shift 2
LANGS=("$@"); (( $#LANGS )) || LANGS=(en zh-Hans zh-Hant ja ko de fr es)
PANES=(${=PANES:-general files capture models performance storage macs serving})
PORT=${PORT:-51391}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
mkdir -p "$SCRATCH"/home/notes || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
python3 - "$SCRATCH/home/notes" <<'PY'
import random, sys
home = sys.argv[1]; random.seed(4)
topics = {"garden": "tomatoes beans compost watering seeds greenhouse pruning", "boats": "ferry harbour sail tide anchor mooring keel",
          "kitchen": "worktop sink tiles oven shelves plumber cabinets", "money": "invoice budget tax receipt rent salary bank"}
for i in range(40):
    t = list(topics)[i % 4]
    open(f"{home}/{t}-{i:02d}.md", "w").write(" ".join(random.choice(topics[t].split()) for _ in range(60)) + ".\n")
PY

PID=0
stop() { (( PID )) || return 0; kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done; kill -9 $PID 2>/dev/null || true; PID=0; }
trap stop EXIT INT TERM

# start <language> <run dir> [more arguments]: an isolated instance, under a footprint watchdog.
start() {
  local L=$1; RUN=$2; shift 2
  mkdir -p "$RUN"/{index,ocr,steps}; LOG="$RUN/stderr.log"; N=0
  OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$RUN/steps" OMNI_PERF_SCRIPT_SETTLE=0 OMNI_PERF_SCRIPT_PHASE=${PHASE:-} "$APP/Contents/MacOS/Omni" \
    -AppleLanguages "($L)" \
    -omni.dbDir "$RUN/index" -omni.addedFolders "(\"$SCRATCH/home/notes\")" -omni.modelDir "$NANO" \
    -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $PORT -omni.socketPath "$RUN/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name shots \
    -omni.clipboard.enabled NO -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$LOG" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES "$@" >> "$LOG.out" 2>&1 &
  PID=$!
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
      sleep 2
    done ) </dev/null >/dev/null 2>&1 &
}
step() {
  printf '%s\n' "$@" > "$RUN/steps/$N.tmp" && mv "$RUN/steps/$N.tmp" "$RUN/steps/$N"
  for i in {1..400}; do [[ -e "$RUN/steps/$N.done" ]] && break; kill -0 $PID 2>/dev/null || break; sleep 0.05; done
  N=$((N + 1))
}
# shot <window> <name> [seconds to wait first]
shot() { sleep ${3:-1.2}; step "shotwin:$1|$OUT/$2.png"; }

for L in $LANGS; do
  OUT="$SCRATCH/$L"; mkdir -p "$OUT"
  if [[ ${ONLY:-} != settings ]]; then
    # The welcome screen: what a new install shows, with the language menu in its corner.
    PHASE=any start $L "$OUT/welcome-run" -omni.forceOnboarding YES   # the welcome screen is never "ready"
    sleep 7
    step "frame:1280x800" "front"; shot main welcome 1.5
    stop
  fi

  start $L "$OUT/run"
  for i in {1..600}; do grep -aq "pass-done" "$LOG" 2>/dev/null && break; kill -0 $PID 2>/dev/null || break; sleep 0.5; done
  grep -aq "pass-done" "$LOG" 2>/dev/null || { echo "$L: Omni did not come up; see $LOG" >&2; stop; continue; }
  sleep 2
  step "frame:1280x800" "front"; sleep 1
  if [[ ${ONLY:-} != settings ]]; then
    shot main idle
    step "search:tomatoes in the greenhouse"; shot main main 2
    step "view:grid"; shot main grid; step "view:list"
    step "clear"; step "browse:$SCRATCH/home/notes"; shot main browser 1.5
    step "map:$SCRATCH/home/notes"; shot main map 5
    step "sidebarselect:-1"; shot main recents 1.5
    step "sidebarselect:-2"; shot main clipboard 1.5
    step "sidebarselect:-3"; shot main screenshots 1.5
    step "ocr"; shot main ocr 1.5; step "ocrleave"
    step "linkwindow:open"; shot sheet link 1.8; step "linkwindow:close"; sleep 0.8
    step "about"; shot about about
    step "shortcuts"; shot shortcuts shortcuts
  fi
  for pane in $PANES; do
    step "settings:$pane"; shot settings settings-$pane 1.4
  done
  # The Settings strip with every tab drawn ("settings-tabs 8/8"), or a language whose names do not fit it.
  TABS=$(grep -a "settings-tabs" "$LOG" | awk '{ print $3 " " $4 }' | sort -u | tr '\n' ' ')
  FOLDED=$(grep -a "settings-tabs" "$LOG" | awk '{ split($3, n, "/"); if (n[1] != n[2]) c++ } END { print c + 0 }')
  kill -0 $PID 2>/dev/null && echo "$L: $(ls "$OUT"/*.png 2>/dev/null | wc -l | tr -d ' ') pictures in $OUT, tabs $TABS$( (( FOLDED )) && echo "FOLDED")" || echo "$L: DIED"
  stop
done
