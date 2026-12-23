#!/bin/zsh
# The Linked Macs film's app takes: two isolated instances linked over loopback, "Mac Studio" (this Mac)
# and "MacBook Pro", recorded on a virtual 2x display (Tools/readme/demo-app.sh). The MacBook Pro holds
# the demo home's mountain photos in a folder of its own and the Mac Studio the rest.
#   takes.sh <demo home> <new scratch dir> <Omni.app>
# Writes ../work/linked/takes/: L1.mov (one search, both Macs), L2.mov (the linked Mac's folder),
# code.png, ask.png and linked.png (the Link a Mac sheets), cli.txt (what `omni search` prints).
set -euo pipefail
cd "$(dirname "$0")/../../.."
HOME_DIR=${1:A}; RUN=${2:A}; APP=${3:A}; OUT=$PWD/Tools/video/work/linked/takes
THEIRS=(IMG_2092 IMG_2094 IMG_2097 IMG_2101 IMG_2773 IMG_2779 IMG_2333 IMG_2346)
mkdir -p "$RUN/mov" "$OUT"; rm -rf "$RUN/a" "$RUN/b"; cp -cR "$HOME_DIR" "$RUN/a"; mkdir -p "$RUN/b/Pictures/Hiking"
for f in $THEIRS; do [[ -e "$RUN/a/Pictures/Camera/$f.jpg" ]] && mv "$RUN/a/Pictures/Camera/$f.jpg" "$RUN/b/Pictures/Hiking/"; done
DEMO="$RUN/a"; FRAME=1280x800; LINK_NAME="Mac Studio"; MORE_ARGS=()
source Tools/readme/demo-app.sh
zmodload zsh/datetime

mkdir -p "$RUN/bside"/{index,steps}; rm -rf "$RUN"/bside/steps/*(N); rm -f "$RUN/bside/stderr.log"
open -n -g "$RUN/Omni.app" --env CFFIXED_USER_HOME="$RUN/b" --env OMNI_PERF_LOG=1 --env OMNI_PERF_SCRIPT="listen:$RUN/bside/steps" \
  --env OMNI_PERF_SCRIPT_SETTLE=0 --args -omni.dbDir "$RUN/bside/index" -omni.modelDir "$MODEL" -omni.addedFolders "(\"$RUN/b/Pictures/Hiking\")" \
  -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port 51398 -omni.socketPath "$RUN/bside/omni.sock" \
  -omni.link.bonjour NO -omni.link.port 51498 -omni.link.name "MacBook Pro" -omni.clipboard.enabled NO -omni.computeUnit gpu \
  -omni.computeChoicePending NO -omni.benchmark.shareResults NO -omni.stderrFile "$RUN/bside/stderr.log" -NSAppSleepDisabled YES
sleep 2; BPID=$(pgrep -f "$RUN/bside/index"); trap 'kill $BPID 2>/dev/null; quit' EXIT
M=0
bstep() {
  printf '%s\n' "$@" > "$RUN/bside/steps/$M.tmp" && mv "$RUN/bside/steps/$M.tmp" "$RUN/bside/steps/$M"
  for i in {1..2400}; do [[ -e "$RUN/bside/steps/$M.done" ]] && break; sleep 0.05; done; M=$((M + 1))
}
for i in {1..600}; do grep -aq "pass-done" "$RUN/bside/stderr.log" 2>/dev/null && break; sleep 0.5; done
bstep "appearance:light" "frame:1280x800"

# The pairing, pictured at each state: this Mac shows the code, the MacBook Pro is asked for it.
rm -f "$RUN/code"
step "linkwindow:open"; bstep "linkwindow:open"; sleep 1.5
step "front" "linkcode:$RUN/code" "linkpair:127.0.0.1:51498"; for i in {1..100}; do [[ -s "$RUN/code" ]] && break; sleep 0.1; done; sleep 1
step "shotwin:sheet|$OUT/code.png"; bstep "front"; sleep 0.8; bstep "shotwin:sheet|$OUT/ask.png"
bstep "linkaccept:$RUN/code"; sleep 2; step "front"; sleep 0.8; step "shotwin:sheet|$OUT/linked.png"
step "linkwindow:close"; bstep "linkwindow:close"; cp "$RUN/code" "$OUT/code.txt"; sleep 3
[[ -n ${SHEETS_ONLY:-} ]] && exit 0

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
Q="snowy mountains by a lake"
step "clear" "view:grid" "search:$Q"; sleep 4; step "clear"; sleep 1
KEYS=(); for (( n = 1; n <= ${#Q}; n++ )); do KEYS+=("edit:${Q[1,n]}" "wait:0.1"); done
take L1 20 "wait:0.4" $KEYS
step "shotwin:main|$RUN/mov/l1.png|noshadow"
step "clear" "linkmac:0"; sleep 3; step "browse:$DEMO/Papers" "clear" "view:list"; sleep 1.5
take L2 14 "wait:1.5" "linkmac:0" "wait:2.2" "linkmac:0:$RUN/b/Pictures/Hiking"
"$RUN/Omni.app/Contents/Helpers/omni" --socket "$RUN/omni.sock" search "$Q" --kinds image --top-k 2 > "$OUT/cli.txt" 2>&1 || true
