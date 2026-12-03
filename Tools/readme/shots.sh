#!/bin/zsh
# The README's pictures, light and dark: docs/assets/readme/<name>-<light|dark>.webp.
#
#   Tools/readme/demo-home.sh <home>                       # once: a home of public material
#   Tools/readme/shots.sh <home> <new scratch dir> [Omni.app] [name...]
#
# One isolated instance of a renamed copy of the built app (Scripts/chaos-app.sh): its own index
# and preferences in the scratch dir, port 51399, the demo home as its home folder. The user's
# Omni is never touched, and nothing of the user's is on a picture. Each window is written by the
# app itself as the window server draws it (the perf script's `shotwin`: glass, corners, shadow),
# at the display's own scale, so a Retina display gives 2x pictures. With names, only those
# pictures are taken (search passages office similar map ocr timeline performance).
set -euo pipefail
cd "$(dirname "$0")/../.."
DEMO=${1:?usage: shots.sh <demo home> <new scratch dir> [Omni.app] [name...]}
RUN=${2:?usage: shots.sh <demo home> <new scratch dir> [Omni.app] [name...]}
APP=${3:-.build/xcode-rel/Build/Products/Release/Omni.app}
ONLY=(${@:4})
DEMO=${DEMO:A}; RUN=${RUN:A}
OUT=$PWD/docs/assets/readme
NANO="$HOME/Library/Application Support/Omni/nano"
[ -d "$NANO" ] || { echo "no Nano model at $NANO: launch Omni once" >&2; exit 1; }
command -v cwebp >/dev/null || { echo "cwebp not found: brew install webp" >&2; exit 1; }
mkdir -p "$RUN"/{index,steps,ocr,png} "$OUT"
rm -rf "$RUN"/steps/*(N) "$RUN/stderr.log" "$RUN/frames"

./Scripts/chaos-app.sh "$APP" "$RUN/Omni.app" >/dev/null
CFFIXED_USER_HOME="$DEMO" OMNI_PERF_LOG=1 OMNI_PERF_SCRIPT="listen:$RUN/steps" OMNI_PERF_SCRIPT_SETTLE=0 \
"$RUN/Omni.app/Contents/MacOS/Omni" \
  -omni.dbDir "$RUN/index" -omni.modelDir "$NANO" \
  -omni.addedFolders "(\"$DEMO/Projects\",\"$DEMO/Papers\",\"$DEMO/Media\",\"$DEMO/Documents\")" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port 51399 -omni.socketPath "$RUN/omni.sock" \
  -omni.link.bonjour NO -omni.link.port 51499 -omni.link.name demo -omni.clipboard.enabled NO \
  -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
  -omni.ocr.cache.dir "$RUN/ocr" -omni.stderrFile "$RUN/stderr.log" -NSAppSleepDisabled YES > "$RUN/omni.log" 2>&1 &
PID=$!
quit() { kill $PID 2>/dev/null || true; for i in {1..40}; do kill -0 $PID 2>/dev/null || return 0; sleep 0.25; done; kill -9 $PID 2>/dev/null || true }
trap quit EXIT
# A runaway instance is stopped, never left: 16 GB is several times what this index needs.
( while kill -0 $PID 2>/dev/null; do
    kb=$(footprint -p $PID 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
    [[ -n $kb ]] && (( kb > 16 * 1048576 )) && kill -9 $PID
    sleep 3
  done ) </dev/null >/dev/null 2>&1 &

# Step lines to the listening app, waited on.
N=0
step() {
  printf '%s\n' "$@" > "$RUN/steps/$N.tmp" && mv "$RUN/steps/$N.tmp" "$RUN/steps/$N"
  for i in {1..1200}; do [[ -e "$RUN/steps/$N.done" ]] && break; sleep 0.1; done
  [[ -e "$RUN/steps/$N.done" ]] || { echo "step $N not done: $*" >&2; exit 1; }
  N=$((N + 1))
}
wanted() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
# A window's picture as PNG, then WebP beside the README.
shot() {  # <window> <name> <appearance>
  step "shotwin:$1|$RUN/png/$2-$3.png"; sleep 0.3
  [[ -s "$RUN/png/$2-$3.png" ]] || { echo "no picture: $2-$3" >&2; exit 1; }
  cwebp -quiet -lossless -z 9 "$RUN/png/$2-$3.png" -o "$OUT/$2-$3.webp"
  echo "$2-$3.webp $(sips -g pixelWidth -g pixelHeight "$RUN/png/$2-$3.png" | awk '/pixel/ { printf "%s ", $2 }')"
}
# One state in both appearances: nothing but the appearance moves between the two pictures.
# Steps after the name are sent one at a time after each change of appearance.
both() {  # <window> <name> [step...]
  for look in light dark; do
    step "appearance:$look"; sleep 1
    for s in "${@:3}"; do step "$s"; sleep 0.8; done
    [[ $1 == main ]] && { step "front"; sleep 0.5 }
    shot $1 $2 $look
  done
  step "appearance:light"
}
# A search, kept in History as Return keeps it, its n-th result opened to its passages.
search() {  # <query> [result to open]
  step "clear" "view:list" "search:$1"; sleep 2.5
  step "remember"
  [[ -n ${2:-} ]] && { step "select:$2" "key:right"; sleep 1.2 }
  return 0
}

echo "indexing the demo home"
for i in {1..1200}; do grep -aq "pass-done" "$RUN/stderr.log" 2>/dev/null && break; sleep 0.5; done
grep -aq "pass-done" "$RUN/stderr.log" || { echo "the index pass did not finish" >&2; exit 1; }
sleep 2

SCAN="$DEMO/Documents/Scans/Field notes on dense retrieval.pdf"
PAINTING=$(ls "$DEMO/Media/Paintings/"*Wheat* 2>/dev/null | head -1)
# 1280 x 800, the first window's size, and from under the pointer: a hover is not part of a picture.
step "appearance:light" "frame:1280x800@clear"; sleep 1

if wanted search; then        # one query, every kind of file; a result opened to its passages
  search "boats on the water"; search "loan payment schedule"
  search "notes on retrieval" 1
  both main search
fi
if wanted passages; then      # text results at their page, the passage under the name
  search "how does attention scale with sequence length" 0
  both main passages
fi
if wanted office; then        # a workbook at its cell ranges, above a slide and two Numbers sheets
  search "in:Work who sits at which table" 0
  both main office
fi
if wanted similar && [[ -n $PAINTING ]]; then   # Find Similar on a painting, as pictures
  step "clear" "view:grid" "similar:$PAINTING"; sleep 3
  both main similar
  step "view:list"
fi
if wanted map; then           # the folder map of the whole home
  step "clear" "map:$DEMO"
  for i in {1..240}; do grep -aq "map fit=" "$RUN/stderr.log" && break; sleep 0.5; done
  sleep 3
  both main map
  step "browse:$DEMO/Papers" "clear"   # a search or a folder leaves the map; `clear` alone does not
fi
if wanted ocr; then           # the OCR workspace: the page, its Markdown, the rendered result
  step "clear" "ocr"; sleep 1.5
  step "ocropen:$SCAN"
  for i in {1..720}; do grep -aq "ocr-run-done" "$RUN/stderr.log" && break; sleep 0.5; done
  grep -aq "ocr-run-done" "$RUN/stderr.log" || { echo "the OCR run did not finish" >&2; exit 1; }
  step "ocrview:triple"; sleep 8   # the run's readout withdraws a few seconds after it: neither picture has it
  # The view switched away and back: an appearance set on the app (only this script does that)
  # left a toolbar group drawn in the old one until the toolbar was next laid out.
  both main ocr "ocrview:split" "ocrview:triple"
  step "ocrleave"
fi
if wanted timeline; then      # a day on the screenshot timeline, fed from prepared frames, never the screen
  swift Tools/readme/frames.swift "$DEMO" "$RUN/frames" "$RUN/Omni.app/Contents/Helpers/omni-pages" >/dev/null
  # The day's last shot ten minutes ago, its first no earlier than this morning.
  now=$(date +%s); midnight=$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y-%m-%d) 00:00:00" +%s)
  last=$(tail -1 "$RUN/frames/times.txt" | awk '{ print $2 }')
  scale=$(( (now - midnight - 1200.0) / (last * 60.0) )); (( scale > 1 )) && scale=1.0; (( scale < 0.02 )) && scale=0.02
  while read -r folder minute; do
    fed=$(grep -ac "shotfeed stored=" "$RUN/stderr.log" || true)
    step "shotfeed:$RUN/frames/$folder|$(( ((last - minute) * scale + 10) / 60.0 ))"
    for i in {1..200}; do (( $(grep -ac "shotfeed stored=" "$RUN/stderr.log" || true) > fed )) && break; sleep 0.1; done
  done < "$RUN/frames/times.txt"
  step "browse:$RUN/index/Screenshots"; sleep 2
  step "shotselect:2"; sleep 1.5
  both main timeline
fi
if wanted performance; then   # Settings > Performance
  step "settings:performance"; sleep 1.5
  both settings performance
fi
quit; trap - EXIT
echo "pictures: $OUT"
