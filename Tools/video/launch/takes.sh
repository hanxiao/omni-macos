#!/bin/zsh
# The launch film's five app takes, for film.py's clips(): ../work/launch/takes/N1..N5.mov, each cut to
# start at its own zero. The window is recorded on a virtual 2x display over the README's demo home
# (Tools/readme/demo-app.sh), so nothing of the user's is in the film.
#   takes.sh <demo home> <new scratch dir> <Omni.app> [N1 ...]
set -euo pipefail
cd "$(dirname "$0")/../../.."
DEMO=${1:A}; RUN=${2:A}; APP=${3:A}; ONLY=(${@:4}); OUT=$PWD/Tools/video/work/launch/takes
FRAME=1280x800; MORE_ARGS=()
source Tools/readme/demo-app.sh
zmodload zsh/datetime
mkdir -p "$RUN/mov" "$OUT"
wanted() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
typed() { KEYS=(); local n; for (( n = 1; n <= ${#1}; n++ )); do KEYS+=("edit:${1[1,n]}" "wait:$2"); done }
warm() { step "clear" "view:$1" "search:$2"; sleep 2; step "clear"; sleep 1 }
take() {  # <name> <seconds> <step...>: zero is one second before the first step
  local mov="$RUN/mov/$1.mov" log="$RUN/mov/$1.log" at zero
  step "front"; sleep 0.8
  "$RUN/bin/recwin" $PID $(($2 + 4)) "$mov" 700 display > "$log" 2>&1 & local rec=$!
  for i in {1..100}; do grep -q "first frame" "$log" 2>/dev/null && break; sleep 0.1; done
  sleep 1.6; at=$EPOCHREALTIME; step "${@:3}"; wait $rec
  zero=$(awk '/first frame at/ { print $4 }' "$log")
  ffmpeg -v error -y -ss $((at - zero - 1.0)) -t $2 -i "$mov" -vf fps=60 -c:v libx264 -crf 10 -preset fast -pix_fmt yuv420p "$OUT/$1.mov"
  echo "$1 $(stat -f %z "$OUT/$1.mov")"
}
look light
# What the sidebar keeps from the days before: searches made here, on this home.
for q in "loan payment schedule" "bridge in the fog" "dogs at the beach" "rowing boats on a lake"; do search "$q"; done
wanted N1 && { warm grid "a lake below snowy mountains"; typed "a lake below snowy mountains" 0.145; take N1 12 "wait:0.6" $KEYS }
wanted N2 && { warm grid "Leuchtturm an der Küste"; typed "Leuchtturm an der Küste" 0.075; take N2 8 $KEYS }
wanted N3 && { step "clear" "view:grid" "similar:$PHOTO"; sleep 2; step "clear" "search:wooden jetty at sunset"; sleep 2; step "select:0"; sleep 0.5
  take N3 10 "wait:2.1" "similar:$PHOTO"; step "clear" }
wanted N4 && { step "clear" "view:grid" "browse:$DEMO/Pictures"; sleep 2; step "browse:$DEMO/Pictures/Camera"; sleep 3; step "browse:$DEMO/Pictures"; sleep 1.5
  take N4 10 "wait:0.6" "browse:$DEMO/Pictures/Camera" "wait:2.4" "view:list"; step "view:grid" }
wanted N5 && { step "browse:$DEMO/Papers" "clear" "view:grid"; sleep 1.5; take N5 9 "wait:0.5" "sidebarhistory:1"; }
quit; trap - EXIT
