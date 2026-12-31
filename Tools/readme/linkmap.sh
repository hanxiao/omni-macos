#!/bin/zsh
# The README's moving picture of Settings > Linked Macs, light and dark:
# docs/assets/readme/linked-macs-<light|dark>.webp.
#
#   Tools/readme/linkmap.sh <new scratch dir> [Omni.app]
#
# Three isolated instances of a renamed copy of the app (Scripts/chaos-app.sh) linked over loopback,
# each with a home of one note and a Mac's picture of its own: a MacBook Air (this Mac, the one
# recorded), a Mac Studio that relays for the two linked with it, and a MacBook Pro the Air reaches
# through the Studio. The Air and the Studio, and the MacBook Pro and the Studio, are linked by their
# six digits as their users would; the two laptops then link by themselves. The Air's Settings
# window is recorded on a virtual 2x display as it is, at 60 frames a second, with the MacBook Pro
# selected: nothing is staged after it and no time is cut. The user's Omni is never touched.
#
# KEEP=1 leaves the instances up until <scratch>/stop exists (to look at the map, or to record it
# again: `linkmap.sh <scratch> take <name> <seconds> [step...]` from another shell).
# The takes are in <scratch>/mov: `uv run Tools/readme/linkmap.py check <take>` reads one for frames
# that break the motion (a drawing that stands somewhere else for a frame), and `linkmap.py <scratch>`
# writes the README's pictures from them.
set -euo pipefail
cd "$(dirname "$0")/../.."
RUN=${1:?usage: linkmap.sh <new scratch dir> [Omni.app]}
zmodload zsh/datetime

# Step lines to a listening instance, waited on: send <key> <step...>
send() {
  local d="$RUN/$1" n; n=$(cat "$d/n"); echo $((n + 1)) > "$d/n"
  printf '%s\n' "${@:2}" > "$d/steps/$n.tmp" && mv "$d/steps/$n.tmp" "$d/steps/$n"
  for i in {1..2400}; do [[ -e "$d/steps/$n.done" ]] && return 0; sleep 0.05; done
  echo "$1: step $n not done: ${@:2}" >&2; return 1
}
# take <name> <seconds> [step...]: the Air's Settings window recorded while the steps run.
take() {
  local mov="$RUN/mov/$1.mov" log="$RUN/mov/$1.log" secs=$2
  RECWIN_TITLE="Linked Macs" "$RUN/bin/recwin" $(cat "$RUN/air/pid") $((secs + 2)) "$RUN/mov/$1-raw.mov" 400 display > "$log" 2>&1 & local rec=$!
  for i in {1..100}; do grep -q "first frame" "$log" 2>/dev/null && break; sleep 0.1; done
  sleep 0.5; (( $# > 2 )) && send air "${@:3}"
  wait $rec
  # Kept as recorded (qp 0): a coder's own key frames are steps in the picture that the check would have to tell from the map's.
  ffmpeg -v error -y -ss 0.5 -t $secs -i "$RUN/mov/$1-raw.mov" -an -vf fps=60 -c:v libx264 -qp 0 -preset fast -pix_fmt yuv444p "$mov"
  rm -f "$RUN/mov/$1-raw.mov"
  echo "$1 $(ffprobe -v error -show_entries stream=width,height,nb_frames -of csv=p=0 "$mov")"
}
if [[ ${2:-} == take ]]; then RUN=${RUN:A}; take "${@:3}"; exit; fi

[[ -e $RUN ]] && { echo "$RUN exists" >&2; exit 1; }
APP=${2:-.build/xcode-rel/Build/Products/Release/Omni.app}
MODEL=${MODEL:-"$(Tools/installed-model.sh)"}
mkdir -p "$RUN"/{mov,bin,png}; RUN=${RUN:A}; APP=${APP:A}
clang -fobjc-arc -framework AppKit Tools/readme/display.m -o "$RUN/bin/display"
swiftc -O Tools/video/recwin.swift -o "$RUN/bin/recwin" 2>/dev/null
./Scripts/chaos-app.sh "$APP" "$RUN/Omni.app" >/dev/null

"$RUN/bin/display" 1600 1000 > "$RUN/display.log" 2>&1 & DISPLAY_PID=$!
sleep 3
PIDS=()
# launch <key> <name> <model identifier> <link port> <serving port> [open's flags]
launch() {
  local d="$RUN/$1"; mkdir -p "$d"/{home/Notes,index,steps,ocr}; echo 0 > "$d/n"
  print "Notes kept on the $2." > "$d/home/Notes/$1.md"
  open -n ${=6:-} "$RUN/Omni.app" --env CFFIXED_USER_HOME="$d/home" --env OMNI_PERF_LOG=1 \
    --env OMNI_PERF_SCRIPT="listen:$d/steps" --env OMNI_PERF_SCRIPT_SETTLE=0 --args \
    -omni.dbDir "$d/index" -omni.modelDir "$MODEL" -omni.addedFolders "(\"$d/home/Notes\")" \
    -omni.ephemeralUIState YES -omni.serving.enabled NO -omni.serving.port $5 -omni.socketPath "$d/omni.sock" \
    -omni.link.bonjour NO -omni.link.port $4 -omni.link.name "$2" -omni.link.model "$3" -omni.link.tellsAddresses NO \
    -omni.link.relay NO -omni.link.auto NO -omni.clipboard.enabled NO \
    -omni.computeUnit gpu -omni.computeChoicePending NO -omni.benchmark.shareResults NO \
    -omni.ocr.cache.dir "$d/ocr" -omni.stderrFile "$d/stderr.log" -NSAppSleepDisabled YES -ApplePersistenceIgnoreState YES \
    -AppleLanguages "(en)" -AppleLocale en_US   # the README's pictures are English on any Mac, and the recorder finds "Linked Macs"
  local pid=
  for i in {1..60}; do pid=$(pgrep -f -- "-omni.dbDir $d/index" | head -1) && [[ -n $pid ]] && break; sleep 0.25; done
  [[ -n $pid ]] || { echo "$1 did not start" >&2; exit 1; }
  echo $pid > "$d/pid"; PIDS+=($pid)
  # A runaway instance is stopped, never left.
  ( while kill -0 $pid 2>/dev/null; do
      kb=$(footprint -p $pid 2>/dev/null | awk '/Footprint:/ { v=$(NF-5); u=$(NF-4); m=(u=="GB")?1048576:(u=="MB")?1024:1; print int(v*m); exit }')
      [[ -n $kb ]] && (( kb > 12 * 1048576 )) && { echo "$1 over 12 GB, stopped" >> "$RUN/watchdog.log"; kill -9 $pid }
      sleep 3
    done ) </dev/null >/dev/null 2>&1 &
}
quit() {
  for p in $PIDS; do kill $p 2>/dev/null || true; done
  for i in {1..40}; do local up=0; for p in $PIDS; do kill -0 $p 2>/dev/null && up=1; done; (( up )) || break; sleep 0.25; done
  for p in $PIDS; do kill -9 $p 2>/dev/null || true; done
  kill $DISPLAY_PID 2>/dev/null || true
}
trap quit EXIT
launch air "MacBook Air" Mac16,12 51491 51391
launch studio "Mac Studio" Mac15,14 51492 51392 -g
launch pro "MacBook Pro" Mac16,8 51493 51393 -g
for k in air studio pro; do
  for i in {1..600}; do grep -aq "pass-done" "$RUN/$k/stderr.log" 2>/dev/null && break; sleep 0.5; done
  grep -aq "pass-done" "$RUN/$k/stderr.log" || { echo "$k: the index pass did not finish" >&2; exit 1; }
done
state() { send $1 linkstate; sleep 0.3; grep -a "linkstate " "$RUN/$1/stderr.log" | tail -1 | sed 's/^.*linkstate //' }
# pair <asks> <is asked> <its port>: the first shows its six digits, the second's user types them.
pair() {
  rm -f "$RUN/code"
  send $1 "linkwindow:open"; send $2 "linkwindow:open"; sleep 1
  send $1 "linkcode:$RUN/code" "linkpair:127.0.0.1:$3"
  for i in {1..100}; do [[ -s "$RUN/code" ]] && break; sleep 0.1; done
  send $2 "linkaccept:$RUN/code"; sleep 2
  send $1 "linkwindow:close"; send $2 "linkwindow:close"; sleep 1
}
send air "appearance:light" "frame:1120x700"
pair air studio 51492
pair pro studio 51492
# The Studio carries; the two laptops take what it offers without a code.
send air "linkauto:on"; send pro "linkauto:on"; send studio "linkrelay:on"
for i in {1..60}; do [[ $(state air) == *"MacBook Pro:online"* ]] && break; sleep 0.5; done
print -r -- "air: $(state air)"
[[ $(state air) == *"MacBook Pro:online"* ]] || { echo "the MacBook Pro did not link through the Studio" >&2; exit 1; }
# Each lets the other search it from where it is, which a Mac behind another always is.
for k in air pro; do for n in 0 1; do send $k "linkelsewhere:$n:on" "linkgrant:$n:on"; done; done
sleep 2

look() { send air "appearance:$1"; kill -$([[ $1 == dark ]] && echo USR2 || echo USR1) $DISPLAY_PID; sleep 0.8 }
for LOOK in light dark; do
  look $LOOK
  send air "settings:files"; sleep 1.2
  send air "settings:macs"; sleep 0.3; send air "linkselect:MacBook Pro"; sleep 2.5
  take linked-macs-$LOOK ${SECONDS_TAKEN:-12}
  # The same window as the window server draws it, with its shadow and alone: the picture's corners and shadow.
  send air "shotwin:settings|$RUN/png/linked-macs-$LOOK.png" "shotwin:settings|$RUN/png/linked-macs-$LOOK-flat.png|noshadow"; sleep 0.5
  send air "settings:files"; sleep 0.5
done
if [[ -n ${KEEP:-} ]]; then
  send air "settings:macs"; echo "up: touch $RUN/stop to end"
  while [[ ! -e "$RUN/stop" ]]; do sleep 1; done
fi
quit; trap - EXIT
echo "takes: $RUN/mov"
