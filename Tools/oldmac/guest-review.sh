#!/bin/zsh
# Inside the guest, in the logged-in session (Tools/oldmac/review.sh copies this in and runs it):
#   guest-review.sh <Omni.app> <model dir> <documents dir> <new run dir>
# The main window, every Settings pane, About and its five clicks, the Shortcuts window, the Link
# sheet, a search, Back, a file as the query and the OCR workspace's find bar, each as the guest's
# window server draws it, in <run dir>/png. The documents folder is added paused (review.sh says why).
set -uo pipefail
APP=$1; NANO=$2; DOCS=$3; RUN=$4
PDF=$(find "$DOCS" -type f -name '*.pdf' 2>/dev/null | head -1)
FILE=$(find "$DOCS" -type f ! -name '.*' 2>/dev/null | head -1)
mkdir -p "$RUN"/{index,steps,ocr,png}
ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Contents/Info.plist")
defaults delete "$ID" >/dev/null 2>&1 || true
OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$RUN/steps" OMNI_PERF_SCRIPT_SETTLE=0 \
"$APP/Contents/MacOS/Omni" \
  -omni.dbDir "$RUN/index" -omni.modelDir "$NANO" -omni.addedFolders "(\"$DOCS\")" -omni.pausedRoots "(\"$DOCS\")" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port 51399 -omni.socketPath "$RUN/omni.sock" \
  -omni.link.bonjour NO -omni.link.port 51499 -omni.link.name guest -omni.clipboard.enabled NO \
  -omni.computeUnit gpu -omni.computeChoicePending NO \
  -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$RUN/stderr.log" -NSAppSleepDisabled YES > "$RUN/omni.log" 2>&1 &
PID=$!
quit() { kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || return 0; sleep 0.25; done; kill -9 $PID 2>/dev/null || true }
trap quit EXIT
N=0
step() {
  printf '%s\n' "$@" > "$RUN/steps/$N.tmp" && mv "$RUN/steps/$N.tmp" "$RUN/steps/$N"
  for i in {1..300}; do [[ -e "$RUN/steps/$N.done" ]] && break; kill -0 $PID 2>/dev/null || { echo "the app is gone at step $N: $*"; return 1 }; sleep 0.1; done
  [[ -e "$RUN/steps/$N.done" ]] || echo "step $N not done: $*"
  N=$((N + 1))
}
state() {
  step "dumpui:$RUN/ui.json"; sleep 0.3
  [[ -s $RUN/ui.json ]] || { echo "$1: no ui.json"; return 0 }
  # plutil reads JSON on every macOS; a new guest has no python3 until the developer tools are installed
  v() { plutil -extract "$1" raw -o - "$RUN/ui.json" 2>/dev/null || echo "?" }
  printf '%-34s developerMode=%s shareResults=%s phase=%s results=%s\n' "$1" "$(v developerMode)" "$(v shareResults)" "$(v phase)" "$(v results)"
}
READY=no
for i in {1..900}; do
  grep -aq "launch ready" "$RUN/stderr.log" 2>/dev/null && { READY=yes; break }
  kill -0 $PID 2>/dev/null || break
  sleep 0.1
done
echo "macOS $(sw_vers -productVersion); launch ready: $READY; alive: $(kill -0 $PID 2>/dev/null && echo yes || echo no)"
kill -0 $PID 2>/dev/null || { echo "--- omni.log"; tail -30 "$RUN/omni.log"; echo "--- stderr.log"; tail -30 "$RUN/stderr.log"; ls ~/Library/Logs/DiagnosticReports 2>/dev/null | tail -3; exit 1 }
sleep 6
step "appearance:light" "frame:1280x800@clear"; sleep 1.5
state "a new install"
step "front"; sleep 0.5; step "shotwin:main|$RUN/png/main-empty-light.png"
for tab in general files capture models performance storage serving; do
  step "settings:$tab"; sleep 1.6; step "shotwin:settings|$RUN/png/settings-$tab-light.png"
done
step "about"; sleep 1; step "shotwin:about|$RUN/png/about-light.png"
step "logoclick:4"; sleep 1.5; state "four clicks in a row"
sleep 2
step "logoclick:5"; sleep 1.8; state "five clicks in a row"
step "shotwin:about|$RUN/png/about-developer-light.png"
step "settings:performance"; sleep 1.5; step "settingsscroll:bottom"; sleep 0.6; step "shotwin:settings|$RUN/png/settings-performance-developer-light.png"
# A sheet is a window of its own: `shotwin:sheet` pictures it over its window as the screen has
# them, so the window is first put wholly on screen (no @clear, which may move it past the edge).
step "frame:1100x700"; sleep 1; step "linkwindow:open"; sleep 2; step "front"; sleep 0.5
step "shotwin:sheet|$RUN/png/link-sheet-light.png"; step "linkwindow:close"; sleep 1
step "frame:1280x800@clear"; sleep 1
step "appearance:dark"; sleep 1.5
step "front"; sleep 0.5; step "shotwin:main|$RUN/png/main-dark.png"
step "settings:performance"; sleep 1.5; step "shotwin:settings|$RUN/png/settings-performance-developer-dark.png"
step "settings:serving"; sleep 1.5; step "shotwin:settings|$RUN/png/settings-serving-dark.png"
step "about"; sleep 0.8; step "shotwin:about|$RUN/png/about-developer-dark.png"
step "appearance:light"; sleep 1
step "menu:Omni Keyboard Shortcuts"; sleep 1.2; step "shotwin:shortcuts|$RUN/png/shortcuts-light.png"
# Last, because the guest's virtual GPU may not survive it: queries embedded and searched, then Back
# (the toolbar's chevrons) and a file as the query (the chip above the results).
step "clear" "view:list" "search:invoice for the trade fair"; sleep 4; state "after a search"
kill -0 $PID 2>/dev/null && { step "front"; sleep 0.5; step "shotwin:main|$RUN/png/main-search-light.png" }
kill -0 $PID 2>/dev/null && { step "clear" "search:rainfall by month"; sleep 3; step "back"; sleep 1.5; step "front"; sleep 0.5; step "shotwin:main|$RUN/png/main-back-light.png" }
[[ -n $FILE ]] && kill -0 $PID 2>/dev/null && { step "filequery:$FILE"; sleep 4; step "front"; sleep 0.5; step "shotwin:main|$RUN/png/main-filequery-light.png" }
# The OCR workspace's find bar (the bar before Tahoe). Pictured as the document opens and before a
# page is read: the guest's virtual GPU is not expected to survive the read.
if [[ -n $PDF ]] && kill -0 $PID 2>/dev/null; then
  step "clear" "ocr"; sleep 1.5; step "ocropen:$PDF"; sleep 0.6; step "ocrfind:retrieval"; sleep 0.8
  step "front"; sleep 0.3; step "shotwin:main|$RUN/png/ocr-find-light.png"; step "ocrstop"; sleep 0.5
fi
quit; trap - EXIT
echo "--- perf log"; grep -a "logoclick\|shotwin\|launch \|engine-\|error\|Error\|fatal" "$RUN/stderr.log" | cut -c1-140 | head -60
ls -la "$RUN/png"
