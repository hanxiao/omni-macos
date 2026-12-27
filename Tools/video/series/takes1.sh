#!/bin/zsh
# The search and map takes. usage: takes1.sh <stage scratch> <demo home> <out dir> [name...]
set -uo pipefail
cd ${0:A:h}; R=${1:A}; D=${2:A}; T=${3:A}; ONLY=(${@:4}); st() { ./stage.sh "$@"; }
want() { (( ${#ONLY} == 0 )) || (( ${ONLY[(Ie)$1]} )) }
keys() { K=("${(@f)$(./stage.sh typed "$1" ${2:-0.07})}") }
warm() { st do $R "clear" "view:$1" "search:$2" "wait:1.6" "clear" "wait:0.8" }   # its thumbnails drawn once before
st do $R "frame:1280x800"
want frisbee && { warm grid "dog catching a frisbee"; keys "dog catching a frisbee" 0.05; st take $R $T/frisbee.mov 6 $K "wait:1.2" "select:0" }
want attention && { warm list "how does attention scale with sequence length"; keys "how does attention scale with sequence length" 0.04; st take $R $T/attention.mov 9 $K "wait:0.9" "select:0" "wait:0.4" "key:right" "wait:1.4" "key:space"; st do $R "key:space" "wait:0.5" }
want ferry && { warm list "what time is the ferry"; keys "what time is the ferry" 0.055; st take $R $T/ferry.mov 9 $K "wait:0.9" "select:0" "wait:0.5" "key:space"; st do $R "key:space" "wait:0.5" }
want live && { warm grid "a red bus in the rain"; warm grid "sunset over the sea"; warm grid "an old steam train"; keys "sunset over the sea" 0.09; A=($K); keys "an old steam train" 0.09; B=($K); keys "a cat asleep on a laptop" 0.09
  st take $R $T/live.mov 14 $A "wait:1.0" "clear" "wait:0.3" $B "wait:1.0" "clear" "wait:0.3" $K }
want map && { st do $R "clear" "map:$D/Pictures" "wait:4" "mapview:whole" "wait:1.5"; st take $R $T/map.mov 17 "wait:2.5" "mapview:zoom:2.2" "wait:2.4" "mapview:zoom:5" "wait:2.6" "mapview:whole" "wait:2" "mapview:at:Waterfront" "wait:2.5" }
want near && { st do $R "map:$D/Pictures" "wait:3" "mapview:whole" "wait:1"; st take $R $T/near.mov 11 "wait:1.5" "mapview:at:Waterfront" "wait:2.2" "mapview:hover:IMG_2054.jpg" "wait:1" "mapview:file:IMG_2054.jpg" "wait:4" }
want mapopen && { st do $R "clear" "browse:$D/Pictures/Camera" "view:grid" "wait:2"; st take $R $T/mapopen.mov 8 "wait:2" "map:$D/Pictures" "wait:4" }
st do $R "browse:$D/Papers" "clear"
