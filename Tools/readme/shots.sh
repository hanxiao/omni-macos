#!/bin/zsh
# The README's pictures, light and dark: docs/assets/readme/<name>-<light|dark>.webp.
#
#   Tools/readme/demo-home.sh <home>                       # once: a home of public material
#   Tools/readme/shots.sh <home> <new scratch dir> [Omni.app] [name...]
#
# One isolated instance on a virtual 2x display (demo-app.sh). Each window is written by the app itself
# as the window server draws it (the perf script's `shotwin`: glass, corners, shadow). With names, only
# those pictures are taken (search passages office similar map ocr timeline models).
set -euo pipefail
cd "$(dirname "$0")/../.."
DEMO=${1:?usage: shots.sh <demo home> <new scratch dir> [Omni.app] [name...]}
RUN=${2:?usage: shots.sh <demo home> <new scratch dir> [Omni.app] [name...]}
APP=${3:-.build/xcode-rel/Build/Products/Release/Omni.app}
ONLY=(${@:4})
DEMO=${DEMO:A}; RUN=${RUN:A}; APP=${APP:A}
OUT=$PWD/docs/assets/readme
command -v cwebp >/dev/null || { echo "cwebp not found: brew install webp" >&2; exit 1; }
mkdir -p "$RUN/png" "$OUT"
MORE_ARGS=()
source Tools/readme/demo-app.sh

wanted() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
# A window's picture as PNG, then WebP beside the README.
shot() {  # <window> <name> <appearance>
  step "shotwin:$1|$RUN/png/$2-$3.png"; sleep 0.3
  [[ -s "$RUN/png/$2-$3.png" ]] || { echo "no picture: $2-$3" >&2; exit 1; }
  cwebp -quiet -q 86 -alpha_q 100 -m 6 -sharp_yuv "$RUN/png/$2-$3.png" -o "$OUT/$2-$3.webp"
  echo "$2-$3.webp $(sips -g pixelWidth -g pixelHeight "$RUN/png/$2-$3.png" | awk '/pixel/ { printf "%s ", $2 }')"
}
# One state in both appearances: nothing but the appearance moves between the two pictures.
# Steps after the name are sent one at a time after each change of appearance.
both() {  # <window> <name> [step...]
  local look; for look in light dark; do
    look $look
    for s in "${@:3}"; do step "$s"; sleep 0.8; done
    [[ $1 == main ]] && { step "front"; sleep 0.5 }
    shot $1 $2 $look
  done
  look light
}
if wanted search; then        # one query, every kind of file; a result opened to its passages
  search "rowing boats on a lake"; search "what time is the ferry"
  search "notes on retrieval" 0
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
if wanted similar; then       # Find Similar on a photo, as pictures
  step "clear" "view:grid" "similar:$PHOTO"; sleep 3
  both main similar
  step "view:list"
fi
if wanted map; then           # the folder map of the whole home, or of MAPDIR
  step "clear" "map:${MAPDIR:-$DEMO}"
  for i in {1..240}; do grep -aq "map fit=" "$RUN/stderr.log" && break; sleep 0.5; done
  sleep 3
  both main folder-map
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
  feed_day
  step "clear"; step "browse:$RUN/index/Screenshots"; sleep 2
  step "shotselect:13"; sleep 1.5
  both main timeline
fi
if wanted models; then   # Settings > Models, where the Neural Engine (ANE) switch is
  step "settings:models"; sleep 1.5
  both settings models
fi
quit; trap - EXIT
echo "pictures: $OUT"
