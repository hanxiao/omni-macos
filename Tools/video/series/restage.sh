#!/bin/zsh
# The demo home on stage as the films show it: no code folder, no caps lock badge. usage: restage.sh <demo home> <new scratch dir>
D=${1:A}
export ROOTS="(\"$D/Pictures\",\"$D/Documents\",\"$D/Papers\",\"$D/Movies\",\"$D/Recordings\")"
export EXTRA='-omni.searchColumns relevance,match,excerpt,folder -TSMLanguageIndicatorEnabled NO'
exec ${0:A:h}/stage.sh open $D $2 1280x800
