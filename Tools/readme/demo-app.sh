# Sourced by shots.sh and clips.sh: one isolated instance of a renamed copy of the app
# (Scripts/chaos-app.sh) over a demo home, on a virtual 2x display, driven through the perf script.
# Its index and preferences are in the scratch dir, its port is 51399. The user's Omni is never
# touched and nothing of the user's is on a picture. Expects DEMO, RUN and APP; MODEL names another
# model than the installed one, ROOTS other folders than the demo home's, FRAME the window's size,
# LINK_NAME what the instance calls itself to a linked Mac, DEMO_LANGUAGE and DEMO_LOCALE another language than
# English (the README's pictures are English on any Mac: the language is an argument, never the Mac's),
# MORE_ARGS (an array) more launch arguments. Defines step, search, look, feed_day and quit.
MODEL=${MODEL:-"$(Tools/installed-model.sh)"}
[ -d "$MODEL" ] || { echo "no model at $MODEL: launch Omni once, or set MODEL" >&2; exit 1; }
[ -d "$DEMO/Pictures/Camera" ] || { echo "$DEMO is no demo home: Tools/readme/demo-home.sh" >&2; exit 1; }
mkdir -p "$RUN"/{index,steps,ocr,bin}
# What Settings shows of a place is what an install shows (~/Library/Application Support/Omni/...), never the scratch
# folder: the model and the saved transcripts are reached through links in the demo home, as demo-home.sh links the
# OCR model there. Named as Foundation names the home, without /private: a path that begins /private/tmp is not
# under a home of /tmp to `abbreviatingWithTildeInPath`, and is drawn in full.
SUPPORT="$DEMO/Library/Application Support/Omni"
[[ $SUPPORT == /private/(tmp|var)/* ]] && SUPPORT=${SUPPORT#/private}
mkdir -p "$SUPPORT"
ln -sfn "$MODEL" "$SUPPORT/${MODEL:t}"
ln -sfn "$RUN/ocr" "$SUPPORT/Transcripts"
rm -rf "$RUN"/steps/*(N) "$RUN/stderr.log" "$RUN/frames"
[ -x "$RUN/bin/display" ] || clang -fobjc-arc -framework AppKit Tools/readme/display.m -o "$RUN/bin/display"
[ -x "$RUN/bin/recwin" ] || swiftc -O Tools/video/recwin.swift -o "$RUN/bin/recwin" 2>/dev/null
./Scripts/chaos-app.sh "$APP" "$RUN/Omni.app" >/dev/null

"$RUN/bin/display" 1600 1000 > "$RUN/display.log" 2>&1 & DISPLAY_PID=$!
sleep 3
# Through LaunchServices: a process started by a shell is not activated, and its window stays grey.
open -n "$RUN/Omni.app" --env CFFIXED_USER_HOME="$DEMO" --env OMNI_PERF_LOG=1 \
  --env OMNI_PERF_SCRIPT="listen:$RUN/steps" --env OMNI_PERF_SCRIPT_SETTLE=0 --args \
  -omni.dbDir "$RUN/index" -omni.modelDir "$SUPPORT/${MODEL:t}" \
  -omni.addedFolders "${ROOTS:-(\"$DEMO/Pictures\",\"$DEMO/Documents\",\"$DEMO/Papers\",\"$DEMO/Movies\",\"$DEMO/Recordings\",\"$DEMO/Projects\")}" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port 51399 -omni.socketPath "$RUN/omni.sock" \
  -omni.link.bonjour NO -omni.link.port 51499 -omni.link.name "${LINK_NAME:-demo}" -omni.clipboard.enabled NO \
  -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
  -omni.ocr.cache.dir "$SUPPORT/Transcripts" -omni.stderrFile "$RUN/stderr.log" -NSAppSleepDisabled YES \
  -AppleLanguages "(${DEMO_LANGUAGE:-en})" -AppleLocale "${DEMO_LOCALE:-en_US}" $MORE_ARGS
for i in {1..40}; do PID=$(pgrep -f "$RUN/Omni.app/Contents/MacOS/Omni") && break; sleep 0.25; done
quit() {
  kill $PID 2>/dev/null || true
  for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done
  kill -9 $PID 2>/dev/null || true
  kill $DISPLAY_PID 2>/dev/null || true
}
trap quit EXIT
# A runaway instance is stopped, never left. With the OCR model loaded it passes 16 GB for a while.
( while kill -0 $PID 2>/dev/null; do
    kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
    [[ -n $kb ]] && (( kb > 40 * 1048576 )) && { echo "over 40 GB, stopped" >> "$RUN/watchdog.log"; kill -9 $PID }
    sleep 3
  done ) </dev/null >/dev/null 2>&1 &

# Step lines to the listening app, waited on.
N=0
step() {
  printf '%s\n' "$@" > "$RUN/steps/$N.tmp" && mv "$RUN/steps/$N.tmp" "$RUN/steps/$N"
  for i in {1..2400}; do [[ -e "$RUN/steps/$N.done" ]] && break; sleep 0.05; done
  [[ -e "$RUN/steps/$N.done" ]] || { echo "step $N not done: $*" >&2; exit 1; }
  N=$((N + 1))
}
# The app and the backdrop behind it in one appearance.
look() { step "appearance:$1"; kill -$([[ $1 == dark ]] && echo USR2 || echo USR1) $DISPLAY_PID; sleep 0.8 }
# A search, kept in History as Return keeps it, its n-th result opened to its passages.
search() {  # <query> [result to open]
  step "clear" "view:list" "search:$1"; sleep 2.5
  step "remember"
  [[ -n ${2:-} ]] && { step "select:$2" "key:right"; sleep 1.2 }
  return 0
}
# A day on the screenshot timeline, fed from prepared frames, never the screen: its last shot ten
# minutes ago, its first no earlier than this morning.
feed_day() {
  swift Tools/readme/frames.swift "$DEMO" "$RUN/frames" "$RUN/Omni.app/Contents/Helpers/omni-pages" >/dev/null
  local now=$(date +%s) midnight=$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y-%m-%d) 00:00:00" +%s)
  local last=$(tail -1 "$RUN/frames/times.txt" | awk '{ print $2 }') folder minute fed
  local scale=$(( (now - midnight - 1200.0) / (last * 60.0) )); (( scale > 1 )) && scale=1.0; (( scale < 0.02 )) && scale=0.02
  while read -r folder minute; do
    fed=$(grep -ac "shotfeed stored=" "$RUN/stderr.log" || true)
    step "shotfeed:$RUN/frames/$folder|$(( ((last - minute) * scale + 10) / 60.0 ))"
    for i in {1..200}; do (( $(grep -ac "shotfeed stored=" "$RUN/stderr.log" || true) > fed )) && break; sleep 0.1; done
  done < "$RUN/frames/times.txt"
}
SCAN="$DEMO/Documents/Scans/Field notes on dense retrieval.pdf"
PHOTO="$DEMO/Pictures/Camera/IMG_2054.jpg"   # a boat and a jetty at sunset

echo "indexing the demo home"
for i in {1..1200}; do grep -aq "pass-done" "$RUN/stderr.log" 2>/dev/null && break; sleep 0.5; done
grep -aq "pass-done" "$RUN/stderr.log" || { echo "the index pass did not finish" >&2; exit 1; }
sleep 2
step "appearance:light" "frame:${FRAME:-1280x800}" "front"; sleep 1
