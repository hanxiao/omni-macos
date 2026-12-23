#!/bin/zsh
# The site's clips of the app, light and dark: site/omni/assets/clips/<name>-<light|dark>.mp4, each
# with its last frame as a WebP poster.
#
#   Tools/readme/demo-home.sh <home>                       # once: a home of public material
#   Tools/readme/clips.sh <home> <new scratch dir> [Omni.app] [name...]
#
# The window is recorded as it is on a virtual 2x display (demo-app.sh, Tools/video/recwin.swift) while
# the perf script types and clicks: nothing is staged after it, and no time is cut. With names, only
# those are taken (boats ferry table attention rocket chinese similar ocr timeline;
# map only by name).
set -euo pipefail
cd "$(dirname "$0")/../.."
DEMO=${1:?usage: clips.sh <demo home> <new scratch dir> [Omni.app] [name...]}
RUN=${2:?usage: clips.sh <demo home> <new scratch dir> [Omni.app] [name...]}
APP=${3:-.build/xcode-rel/Build/Products/Release/Omni.app}
ONLY=(${@:4})
DEMO=${DEMO:A}; RUN=${RUN:A}; APP=${APP:A}
OUT=${CLIPS_OUT:-$PWD/site/omni/assets/clips}
mkdir -p "$RUN/mov" "$OUT"
FRAME=1120x700   # near its size on the page
MORE_ARGS=(-omni.searchColumns "relevance,match,excerpt,folder")
source Tools/readme/demo-app.sh
zmodload zsh/datetime

wanted() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
# A query typed a key at a time, each key as the search field takes it.
typed() {  # <query>  -> KEYS
  KEYS=(); local n
  for (( n = 1; n <= ${#1}; n++ )); do KEYS+=("edit:${1[1,n]}" "wait:${KEY:-0.07}"); done
}
# The empty window, with the thumbnails of the coming results already drawn once.
ready() { step "clear" "view:$1" "search:$2"; sleep 1.8; step "clear"; sleep 1 }
# take <name> <seconds> <step...>: record, send the steps, cut from just before the first of them.
take() {
  local mov="$RUN/mov/$1-$LOOK.mov" log="$RUN/mov/$1-$LOOK.log" secs=$2 at zero
  step "front"; sleep 0.8
  "$RUN/bin/recwin" $PID $((secs + 4)) "$mov" 700 display > "$log" 2>&1 & local rec=$!
  for i in {1..100}; do grep -q "first frame" "$log" 2>/dev/null && break; sleep 0.1; done
  sleep 1; at=$EPOCHREALTIME
  step "${@:3}"
  wait $rec
  zero=$(awk '/first frame at/ { print $4 }' "$log")
  # Four reference frames: the slowest presets use up to sixteen, and Chrome's hardware decoder then
  # leaves blocks of an old frame standing at this size (seen on an M3 Ultra; ffmpeg decodes it clean).
  ffmpeg -v error -y -ss $((at - zero - 0.4)) -t $secs -i "$mov" -an -vf "fps=${FPS:-30}" \
    -c:v libx264 -preset slow -refs 4 -level 5.1 -g 150 -crf ${CRF:-22} -pix_fmt yuv420p -profile:v high \
    -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart "$OUT/$1-$LOOK.mp4"
  ffmpeg -v error -y -sseof -0.1 -i "$OUT/$1-$LOOK.mp4" -frames:v 1 "$RUN/mov/$1-$LOOK.png"
  cwebp -quiet -q 82 -m 6 -sharp_yuv "$RUN/mov/$1-$LOOK.png" -o "$OUT/$1-$LOOK.webp"
  echo "$1-$LOOK $(stat -f %z "$OUT/$1-$LOOK.mp4") $(stat -f %z "$OUT/$1-$LOOK.webp")"
}

if wanted ocr; then   # the workspace shown once before: its page rail takes its own width the second time
  step "ocr"; sleep 1.5; step "ocropen:$SCAN" "ocrview:triple"; sleep 12; step "ocrclear" "ocrleave"; sleep 1.5
fi
for LOOK in light dark; do
  look $LOOK
  wanted boats && { ready grid "rowing boats on a lake"; typed "rowing boats on a lake"; take boats 6 $KEYS }
  wanted chinese && { ready grid "雪山倒映在湖里"; KEY=0.16 typed "雪山倒映在湖里"; take chinese 5 $KEYS }
  wanted ferry && { ready list "what time is the ferry"; typed "what time is the ferry"; take ferry 8 $KEYS "wait:0.8" "select:0" "wait:0.4" "key:space"; step "key:space"; sleep 0.6 }
  wanted rocket && { ready list "rocket lifting off"; typed "rocket lifting off"; take rocket 10 $KEYS "wait:0.8" "select:0" "wait:0.4" "key:space"; step "key:space"; sleep 0.6 }
  wanted table && { ready list "who sits at which table"; typed "who sits at which table"; take table 7 $KEYS "wait:0.9" "select:0" "wait:0.3" "key:right" }
  wanted attention && { ready list "how does attention scale with sequence length"; typed "how does attention scale with sequence length"; take attention 8.5 $KEYS "wait:0.9" "select:0" "wait:0.3" "key:right" }
  if wanted similar; then   # a photo among search results, then what is like it
    step "clear" "view:grid" "similar:$PHOTO"; sleep 2; step "clear" "search:wooden jetty at sunset"; sleep 2; step "select:0"; sleep 0.5
    take similar 6 "wait:1.2" "similar:$PHOTO"
  fi
  if wanted ocr; then       # a scanned page read into Markdown, at the speed it is read
    # A copy per take, a few bytes longer: a page read before comes back from the cache at once.
    mkdir -p "$RUN/scans/$LOOK"; page="$RUN/scans/$LOOK/${SCAN:t}"; cp "$SCAN" "$page"; echo "% $LOOK" >> "$page"
    step "clear" "ocr"; sleep 1.5; step "ocropen:$SCAN"; sleep 8   # the model loaded, which a first page waits for
    step "ocrview:triple" "ocrclosetab:0" "ocrclear"; sleep 1.5
    take ocr 9 "ocropen:$page" "ocrview:triple"
    step "ocrleave"; sleep 1
  fi
  if (( ${ONLY[(Ie)map]} )); then   # a still, asked for by name: the map of MAPDIR, a fuller folder (ROOTS)
    step "clear" "map:${MAPDIR:-$DEMO}"; sleep ${MAPWAIT:-20}; step "front"; sleep 0.5
    step "shotwin:main|$RUN/mov/map-$LOOK.png|noshadow"; sleep 0.5
    cwebp -quiet -q 86 -m 6 -sharp_yuv "$RUN/mov/map-$LOOK.png" -o "$OUT/map-$LOOK.webp"
    step "browse:$DEMO/Papers" "clear"; sleep 1
  fi
  if wanted timeline; then  # a day's screens, walked along the track
    [[ -d "$RUN/frames" ]] || feed_day
    step "browse:$RUN/index/Screenshots"; sleep 2; step "shotselect:1"; sleep 1.5
    walk=(); for k in 2 3 4 5 6 7 8 9 10 11 12 13 14; do walk+=("shotselect:$k" "wait:0.36"); done
    take timeline 7.5 "wait:0.4" $walk
    step "browse:$DEMO/Papers" "clear"; sleep 1
  fi
done
quit; trap - EXIT
echo "clips: $OUT"
