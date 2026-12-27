#!/bin/zsh
# The app on stage: one isolated instance over the demo home that stays up between takes (Tools/readme/demo-app.sh).
#   stage.sh open <demo home> <new scratch dir> [WxH]      runs until `stage.sh close <scratch>`; run it in the background
#   stage.sh do <scratch> <step...>                        steps, waited for (App/PerfScript.swift)
#   stage.sh take <scratch> <out.mov> <seconds> <step...>  the window recorded while the steps run; zero is 0.5 s before the first
#   stage.sh typed <query> [seconds a key]                 the steps that type a query, one a line
#   stage.sh close <scratch>
set -euo pipefail
zmodload zsh/datetime
ROOT=${0:A:h:h:h:h}; cmd=$1; shift
send() {  # <scratch> <step...>
  local run=$1 n; shift; n=$(cat "$run/n"); echo $((n + 1)) > "$run/n"
  printf '%s\n' "$@" > "$run/steps/$n.tmp" && mv "$run/steps/$n.tmp" "$run/steps/$n"
  for i in {1..2400}; do [[ -e "$run/steps/$n.done" ]] && return 0; sleep 0.05; done
  echo "step $n not done: $*" >&2; return 1
}
case $cmd in
open)
  cd $ROOT; DEMO=${1:A}; mkdir -p $2; RUN=${2:A}; FRAME=${3:-1120x700}; APP=${APP:-/Applications/Omni.app}
  typeset -p MORE_ARGS >/dev/null 2>&1 || MORE_ARGS=(${=EXTRA:-})
  source Tools/readme/demo-app.sh
  echo $N > "$RUN/n"; echo $PID > "$RUN/pid"; touch "$RUN/ready"; echo "on stage"
  while [[ ! -e "$RUN/stop" ]] && kill -0 $PID 2>/dev/null; do sleep 0.5; done
  touch "$RUN/closed" ;;
do) send ${1:A} "${@:2}" ;;
typed) for (( n = 1; n <= ${#1}; n++ )); do print -r -- "edit:${1[1,n]}"; print -r -- "wait:${2:-0.07}"; done ;;
take)
  RUN=${1:A}; out=${2:A}; secs=$3; mov="$RUN/rec-$$.mov"; log="$RUN/rec-$$.log"
  send $RUN front; sleep 0.6
  "$RUN/bin/recwin" $(cat "$RUN/pid") $((secs + 3)) "$mov" ${WIDE:-700} ${MODE-display} > "$log" 2>&1 & rec=$!
  for i in {1..100}; do grep -q "first frame" "$log" 2>/dev/null && break; sleep 0.1; done
  sleep 1.2; at=$EPOCHREALTIME; send $RUN "${@:4}"; wait $rec
  zero=$(awk '/first frame at/ { print $4 }' "$log")
  ffmpeg -v error -y -ss $((at - zero - 0.5)) -t $secs -i "$mov" -an -vf fps=60 -c:v libx264 -crf 9 -preset fast -pix_fmt yuv444p "$out"
  echo "${out:t} $(ffprobe -v error -show_entries stream=width,height -of csv=p=0 $out)" ;;
close) touch "${1:A}/stop"; sleep 1.5; for i in {1..20}; do [[ ! -e "$1/closed" ]] || break; sleep 0.3; done ;;
esac
