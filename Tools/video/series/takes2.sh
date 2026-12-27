#!/bin/zsh
# Video, OCR and timeline takes. usage: takes2.sh <stage scratch> <demo home> <out dir> [name...]
set -uo pipefail
cd ${0:A:h}; R=${1:A}; D=${2:A}; T=${3:A}; ONLY=(${@:4}); st() { ./stage.sh "$@"; }
want() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
keys() { K=("${(@f)$(./stage.sh typed "$1" ${2:-0.07})}") }
warm() { st do $R "clear" "view:$1" "search:$2" "wait:1.6" "clear" "wait:0.8" }
SCAN="$D/Documents/Scans/Field notes on dense retrieval.pdf"
want moon && { Q="an animal in a space suit climbing out of a rocket"; warm list $Q; keys $Q 0.05; st take $R $T/moon.mov 13 $K "wait:0.9" "select:0" "wait:0.7" "key:space"; st do $R "key:space" "wait:0.6" }
want mixed && { warm list "a trip by boat"; keys "a trip by boat" 0.07; st take $R $T/mixed.mov 7 $K "wait:1.4" "select:0"; }
want ocr && {
  mkdir -p $R/scans/a $R/scans/b; page="$R/scans/a/${SCAN:t}"; [[ -e $page ]] || { cp $SCAN $page; echo "% a $RANDOM" >> $page }
  st do $R "clear" "ocr" "wait:1.5" "ocropen:$SCAN" "ocrview:triple" "wait:14" "ocrclosetab:0" "ocrclear" "wait:1.5"
  st take $R $T/ocr.mov 13 "ocropen:$page" "ocrview:triple"
  st do $R "shotwin:main|$R/shots/ocr.png|noshadow" "ocrdump:$R/ocr.json" "ocrleave" "wait:1" }
want scanfind && { warm list "storage per vector"; keys "storage per vector" 0.05; st take $R $T/scanfind.mov 9 $K "wait:0.9" "select:0" "wait:0.7" "key:space"; st do $R "key:space" "wait:0.5" }
if want feed; then
  [[ -d $R/frames ]] || swift ../../readme/frames.swift $D $R/frames $R/Omni.app/Contents/Helpers/omni-pages > /dev/null
  now=$(date +%s) midnight=$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%Y-%m-%d) 00:00:00" +%s); last=$(tail -1 $R/frames/times.txt | awk '{ print $2 }'); scale=$(( (now - midnight - 1200.0) / (last * 60.0) )); (( scale > 1 )) && scale=1.0
  while read -r folder minute; do fed=$(grep -ac "shotfeed stored=" $R/stderr.log || true); st do $R "shotfeed:$R/frames/$folder|$(( ((last - minute) * scale + 10) / 60.0 ))"
    for i in {1..200}; do (( $(grep -ac "shotfeed stored=" $R/stderr.log || true) > fed )) && break; sleep 0.1; done; done < $R/frames/times.txt
  st do $R "clear" "wait:1" "browse:$R/index/Screenshots" "wait:3" "shotselect:1" "wait:1" "shotwin:main|$R/shots/tl1.png|noshadow" "shotselect:8" "wait:0.7" "shotwin:main|$R/shots/tl2.png|noshadow"
fi
true
