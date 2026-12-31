#!/bin/zsh
# The language menu through a real instance: choose a language, Omni starts again in it, choose the first one back
# (ui.md, "Eight languages").
#
# An ISOLATED Omni started with no `-AppleLanguages` argument, so that it runs in what its own defaults say, as an
# install does. `language:<code>` is what the menu on the welcome screen and in Settings > General does: the choice is
# kept in the copy's own defaults (io.hanxiao.omni.chaos, never the user's Omni's) and the app starts again, with its
# arguments, isolated as before. Each life is photographed (the main window and Settings > General) and the kept
# choice is read back. The choice is removed again at the end.
#
#   Tools/i18n/switch.sh <renamed app> <new scratch dir> [language]      (default: ja)
#
# The app is a renamed copy (Scripts/chaos-app.sh), its model on the internal disk.
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; TO=${3:-ja}
PORT=${PORT:-51391}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
APP=${APP:A}
ID=$(defaults read "$APP/Contents/Info.plist" CFBundleIdentifier)
[[ $ID == io.hanxiao.omni ]] && { echo "a renamed copy, not Omni itself: Scripts/chaos-app.sh" >&2; exit 1; }
mkdir -p "$SCRATCH"/{home/notes,index,ocr,steps} || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
for i in {1..12}; do print "Tomatoes under glass until the middle of May. Note $i." > "$SCRATCH/home/notes/note-$i.md"; done
LOG="$SCRATCH/stderr.log"
kept() { defaults read $ID AppleLanguages 2>/dev/null | tr -d ' \n' || true; }
pid() { pgrep -f "$APP/Contents/MacOS/Omni" | head -1; }
stop() { local p; for p in $(pgrep -f "$APP/Contents/MacOS/Omni"); do kill $p 2>/dev/null; done; sleep 1
         for p in $(pgrep -f "$APP/Contents/MacOS/Omni"); do kill -9 $p 2>/dev/null; done; defaults delete $ID AppleLanguages 2>/dev/null; true }
trap stop EXIT INT TERM
defaults delete $ID AppleLanguages 2>/dev/null
# The Mac's first language as one of Omni's eight ("en-US" is en, "zh-Hant-TW" zh-Hant): what the menu would offer
# for it. `language:en-US` is no choice the menu has, and the step did nothing with it.
FIRST=$(defaults read -g AppleLanguages | tr -d ' \n()"' | cut -d, -f1)
case $FIRST in zh-Hans*) FIRST=zh-Hans ;; zh-Hant*) FIRST=zh-Hant ;; *) FIRST=${FIRST%%-*} ;; esac
[[ " en zh-Hans zh-Hant ja ko de fr es " == *" $FIRST "* ]] || FIRST=en
[[ $FIRST == $TO ]] && { echo "this Mac is in $TO already: name another language" >&2; exit 1; }

OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$SCRATCH/steps" OMNI_PERF_SCRIPT_SETTLE=0 "$APP/Contents/MacOS/Omni" \
  -omni.dbDir "$SCRATCH/index" -omni.addedFolders "(\"$SCRATCH/home/notes\")" -omni.modelDir "$NANO" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $PORT -omni.socketPath "$SCRATCH/omni.sock" \
  -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name switch \
  -omni.clipboard.enabled NO -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
  -omni.ocr.cache.dir "$SCRATCH/ocr" -omni.stderrFile "$LOG" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES >> "$LOG.out" 2>&1 &
# Whichever process is the copy now, under a footprint cap.
( sleep 5; while P=$(pid); [[ -n $P ]]; do
    kb=$(footprint -p $P 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
    [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $P
    sleep 2
  done ) </dev/null >/dev/null 2>&1 &

N=0
step() {
  printf '%s\n' "$@" > "$SCRATCH/steps/$N.tmp" && mv "$SCRATCH/steps/$N.tmp" "$SCRATCH/steps/$N"
  for i in {1..400}; do [[ -e "$SCRATCH/steps/$N.done" ]] && break; [[ -n $(pid) ]] || break; sleep 0.05; done
  N=$((N + 1))
}
# One life of the app: wait for its pass, photograph it, say what it runs in.
life() {  # <name>
  for i in {1..240}; do grep -aq "pass-done" "$LOG" 2>/dev/null && break; sleep 0.5; done
  grep -aq "pass-done" "$LOG" 2>/dev/null || { echo "FAIL: $1: no index pass; see $LOG"; exit 1; }
  sleep 5
  step "frame:1100x700" "front"; sleep 1
  step "shotwin:main|$SCRATCH/$1-main.png"
  step "settings:general"; sleep 1.5
  step "shotwin:settings|$SCRATCH/$1-settings.png"
  echo "$1: pid $(pid), kept choice: $(kept | grep . || echo none), $(ls "$SCRATCH"/$1-*.png 2>/dev/null | wc -l | tr -d ' ') pictures"
}
# Choose a language as the menu does, and wait for the process that follows this one.
choose() {  # <code>
  local old=$(pid)
  # Each life begins the log anew: the one that ends keeps its own under another name, and the next one's pass is
  # looked for in a file that is its alone. (Counting passes in one log found one, whatever the life.)
  LIVES=$((LIVES + 1)); mv "$LOG" "$SCRATCH/stderr-life$LIVES.log"
  printf 'language:%s\n' $1 > "$SCRATCH/steps/$N"
  for i in {1..200}; do kill -0 $old 2>/dev/null || break; sleep 0.1; done
  kill -0 $old 2>/dev/null && { echo "FAIL: language:$1 did not end pid $old"; exit 1; }
  rm -f "$SCRATCH"/steps/*; N=0      # the next life reads its steps from the first
  for i in {1..100}; do [[ -n $(pid) ]] && break; sleep 0.1; done
  [[ -n $(pid) ]] || { echo "FAIL: nothing started after language:$1"; exit 1; }
}

LIVES=0
life first
choose $TO
life $TO
[[ $(kept) == "($TO)" || $(kept) == "(\"$TO\")" ]] && echo "kept: $TO" || echo "FAIL: kept $(kept), not $TO"
choose $FIRST
life back
# The Mac's own first language is kept as "follow the system": nothing is left in the copy's defaults.
[[ -z $(kept) ]] && echo "back to $FIRST: follows the system again" || echo "back to $FIRST: kept $(kept)"
