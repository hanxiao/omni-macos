#!/bin/zsh
# A part of a screenshot selected by a drag, through a real instance (issue #36).
#
# An ISOLATED Omni with three drawn shots on its timeline, never the screen. The pointer is pressed,
# dragged and let go over the shot as events through the window, at a hand's pace (the perf script's
# `shotpress:slow`): the window resets the shot's cursor rectangles between the events, as it does
# under a real pointer. Every drag begins narrow, whatever it ends as; 0.25.3 quit there, on the
# rectangle with no middle that it handed AppKit. After each step: whether the app is still there,
# and what is selected. A build that holds prints `alive` at every step and `died: 0`.
#
#   Tools/agenteval/shotdrag-probe.sh <renamed app> <new scratch dir> [port=51396]
#
# A copy that quit unexpectedly is asked by AppKit, at its next launch, whether to reopen its windows, in a
# modal alert that holds the launch for good: every launch here ignores the saved state
# (-ApplePersistenceIgnoreState YES), or a build that dies once is never seen to come up again.
#
# The app is a renamed copy (Scripts/chaos-app.sh). A build older than the `slow` press takes it as
# a press with no pause in it, which resets nothing in between: its control is the `rest` step, a
# narrow part set and left for the window to reset by itself (the window must be the key one).
set -uo pipefail
NANO=$("${0:A:h}/../installed-model.sh") || exit 1
APP=${1:?app bundle}; SCRATCH=${2:?scratch dir (must not exist)}; PORT=${3:-51396}
[[ -e $SCRATCH ]] && { echo "$SCRATCH exists" >&2; exit 1; }
mkdir -p "$SCRATCH"/{home/notes,index,frames,ocr} || exit 1
SCRATCH=$(cd "$SCRATCH" && pwd -P)
print "The plumber comes on Tuesday at nine to move the sink." > "$SCRATCH/home/notes/kitchen.md"

# Three shots: a page of text, a chart, and text in two scripts, 1440 x 900.
swift - "$SCRATCH/frames" <<'SWIFT' || { echo "the frames were not drawn" >&2; exit 1; }
import AppKit
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
func shot(_ name: String, _ draw: (CGContext) -> Void) {
    let ctx = CGContext(data: nil, width: 1440, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(gray: 0.97, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1440, height: 900))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    draw(ctx)
    let dest = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
}
func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat = 28) {
    (s as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black])
}
shot("1! Notes - Kitchen.png") { _ in
    text("Kitchen", 120, 760, 54)
    for (i, line) in ["Oak worktop, 38 mm, oiled.", "White tiles behind the sink only.", "Open shelves on the left wall.", "Keep the old pine table."].enumerated() {
        text(line, 120, 660 - CGFloat(i) * 60)
    }
}
shot("2! Numbers - Harvest.png") { ctx in
    text("Harvest by month, kg", 120, 780, 40)
    for (i, h) in [120.0, 210, 340, 460, 390, 250].enumerated() {
        ctx.setFillColor(CGColor(red: 0.2, green: 0.45 + Double(i) * 0.06, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 160 + Double(i) * 180, y: 140, width: 120, height: h))
    }
}
shot("3! Safari - Ferry times.png") { _ in
    text("Ferry to the island", 120, 760, 54)
    text("The first boat leaves at 6:40, the last at 21:15.", 120, 660)
    text("\u{7B2C}\u{4E00}\u{73ED}\u{8239} 6:40 \u{5F00}\u{FF0C}\u{672B}\u{73ED} 21:15\u{3002}", 120, 600)
}
SWIFT

# A launch reads its steps from the first: each has a folder of its own.
PID=0; RUNS=0; N=0; STEPS=; LOG=
start() {
  RUNS=$((RUNS + 1)); N=0; STEPS="$SCRATCH/steps-$RUNS"; LOG="$SCRATCH/stderr-$RUNS.log"; mkdir -p "$STEPS"
  OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$STEPS" OMNI_PERF_SCRIPT_SETTLE=0 "$APP/Contents/MacOS/Omni" \
    -omni.dbDir "$SCRATCH/index" -omni.addedFolders "(\"$SCRATCH/home/notes\")" -omni.modelDir "$NANO" \
    -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $PORT -omni.socketPath "$SCRATCH/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $((PORT + 100)) -omni.link.name shotdragprobe \
    -omni.clipboard.enabled NO -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$SCRATCH/ocr" -omni.stderrFile "$LOG" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES >> "$LOG.out" 2>&1 &
  PID=$!
  ( while kill -0 $PID 2>/dev/null; do
      kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && kill -9 $PID
      sleep 2
    done ) </dev/null >/dev/null 2>&1 &
  for i in {1..600}; do grep -aq "pass-done" "$LOG" 2>/dev/null && return 0; kill -0 $PID 2>/dev/null || break; sleep 0.5; done
  echo "Omni did not come up; see $LOG" >&2; exit 1
}
stop() { kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || break; sleep 0.25; done; kill -9 $PID 2>/dev/null || true; }
trap stop EXIT INT TERM

# Step lines to the listening app. A step the app died in is never done.
step() {
  printf '%s\n' "$@" > "$STEPS/$N.tmp" && mv "$STEPS/$N.tmp" "$STEPS/$N"
  for i in {1..400}; do [[ -e "$STEPS/$N.done" ]] && break; kill -0 $PID 2>/dev/null || break; sleep 0.05; done
  N=$((N + 1))
}
open_timeline() {
  step "frame:1280x800" "front"; sleep 1
  step "clear" "browse:$SCRATCH/index/Screenshots"; sleep 2
  step "shotselect:$1"; sleep 1.5
}
DIED=0
# try <label> <seconds to wait> <step...>: the steps, then what became of the app and of the selection.
try() {
  local label=$1 wait=$2 before
  before=$(grep -ac "shot-press [a-z]*|\|shot-menu" "$LOG")
  step "${@:3}"; sleep $wait
  if kill -0 $PID 2>/dev/null; then
    step "shotmenu"; sleep 0.4
    print -r -- "$label: alive  $(grep -a "shot-press [a-z]*|\|shot-menu" "$LOG" | tail -n +$((before + 1)) | sed 's/^.*shot-/shot-/' | tr '\n' ' ' | cut -c1-230)"
  else
    DIED=$((DIED + 1))
    sleep 1   # the report of what ended it is written as it goes
    print -r -- "$label: DIED  $(cat "$LOG" "$LOG.out" 2>/dev/null | grep -a -m1 "invalid parameter\|NSInternalInconsistency\|Fatal error" | sed 's/^.*reason: //' | cut -c1-170)"
    start; open_timeline 1
  fi
}

start
step "shotfeed:$SCRATCH/frames|1"
for i in {1..200}; do grep -aq "shotfeed stored=" "$LOG" && break; sleep 0.1; done
print -r -- "$(grep -a -m1 "shotfeed stored=" "$LOG" | sed 's/^.*shotfeed/shotfeed/')"
open_timeline 1

try "a drag that ends large"        2.5 "shotpress:slow|0.20,0.20|0.60,0.70"
try "a drag backwards"              2.5 "shotregion:none" "shotpress:slow|0.70,0.75|0.30,0.25"
try "a drag along a line"           2.5 "shotregion:none" "shotpress:slow|0.20,0.50|0.80,0.503"
try "a drag straight down"          2.5 "shotregion:none" "shotpress:slow|0.50,0.20|0.502,0.80"
try "a slip of the hand"            2.5 "shotregion:none" "shotpress:slow|0.40,0.40|0.404,0.405"
try "an edge pulled across its part" 2.5 "shotregion:0.30,0.30,0.30,0.30" "shotpress:slow|0.60,0.45|0.25,0.45"
try "a corner pulled onto its opposite" 2.5 "shotregion:0.30,0.30,0.30,0.30" "shotpress:slow|0.60,0.60|0.30,0.30"
try "rest: a part 5 points wide"    2.0 "front" "shotregion:0.30,0.30,0.004,0.30"
try "rest: a part 9 by 9 points"    2.0 "front" "shotregion:0.50,0.50,0.007,0.011"
try "rest: Select All"              2.0 "front" "shotregion:0,0,1,1"
try "another shot under a part"     2.0 "shotselect:2"
print "died: $DIED"
exit $(( DIED > 0 ))
