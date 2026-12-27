#!/bin/zsh
# Timeline, Settings and a saved edit. usage: takes3.sh <stage scratch> <demo home> <out dir> [name...]
set -uo pipefail
cd ${0:A:h}; R=${1:A}; D=${2:A}; T=${3:A}; ONLY=(${@:4}); st() { ./stage.sh "$@"; }
want() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
keys() { K=("${(@f)$(./stage.sh typed "$1" ${2:-0.07})}") }
shots() { st do $R "clear" "wait:0.5" "browse:$R/index/Screenshots" "wait:2.5" "shotselect:$1" "wait:1" }
want scrub && { shots 1; W=(); for k in {2..25}; do W+=("shotselect:$k" "wait:0.17"); done; for k in {24..9}; do W+=("shotselect:$k" "wait:0.1"); done; st take $R $T/scrub.mov 12 "wait:0.6" $W "wait:0.5" }
want shotfind && { shots 1; keys "the slide about the warehouse" 0.06; Q=(); for k in $K; do Q+=("${k/edit:/edit:in:Screenshots }"); done; st take $R $T/shotfind.mov 8 "view:grid" $K "wait:1.2" "select:0" "wait:1" "shotopen" }
want region && { shots 2; st take $R $T/region.mov 8 "wait:0.8" "shotregion:0.10,0.05,0.35,0.50" "wait:1.6" "shotmenu" "wait:3" ; st do $R "shotregion:none" }
want ane && { st do $R "clear" "settings:performance" "wait:1.5"; RECWIN_TITLE=Performance WIDE=500 MODE=window st take $R $T/ane.mov 14 "settings:performance" "wait:1.2" "set:ane=on" "wait:9"; st do $R "set:ane=off" "wait:3" }
if want fresh; then
  N="$D/Documents/Notes/Allotment.md"; [[ -e $R/Allotment.md ]] || cp $N $R/Allotment.md
  printf '# Allotment\n\nTomatoes under glass until the middle of May.\nPumpkins go into the greenhouse on the first of June.\nSow beans in two rounds, three weeks apart.\nThe rain barrel leaks at the tap.\n' > $N
  sleep 4; st do $R "clear" "view:list" "wait:0.6"; keys "when do the pumpkins go in" 0.06
  st take $R $T/fresh.mov 8 $K "wait:1" "select:0" "wait:0.8" "key:space"; st do $R "key:space" "wait:0.5"
fi
st do $R "clear" "browse:$D/Papers" "clear"
