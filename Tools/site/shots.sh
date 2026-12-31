#!/bin/zsh
# The site's pages in each language, in a browser, to look at (ui.md, "Eight languages").
#
#   Tools/site/shots.sh <new scratch dir> [code...]     (default: every language's code; "en" is the English pages)
#   PAGES="home help" WIDTHS="1280 520" Tools/site/shots.sh ...
#
# Serves site/ of this checkout on a local port and photographs the top of the home, help and benchmarks pages with
# headless Chrome, at a desktop's width and at a narrow one. Chrome gets a profile of its own in the scratch folder:
# without one it joins the Chrome that is running and photographs what that one has open. Its window is never
# narrower than about 500 points, so the narrow picture is 520 wide, not a phone's 390.
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT=${1:?usage: shots.sh <new scratch dir> [code...]}; shift
[[ -e $OUT ]] && { echo "$OUT exists" >&2; exit 1; }
mkdir -p "$OUT/profile"; OUT=${OUT:A}
CODES=("$@"); (( $#CODES )) || CODES=(en zh-hans zh-hant ja ko de fr es)
PAGES=(${=PAGES:-home help benchmarks}); WIDTHS=(${=WIDTHS:-1280 520})
PORT=${PORT:-8765}
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
[[ -x $CHROME ]] || { echo "no Chrome at $CHROME" >&2; exit 1; }
python3 -m http.server $PORT --bind 127.0.0.1 --directory site > "$OUT/server.log" 2>&1 & SERVER=$!
trap 'kill $SERVER 2>/dev/null || true' EXIT INT TERM
for i in {1..40}; do curl -s -o /dev/null "http://127.0.0.1:$PORT/omni/" && break; sleep 0.1; done
for code in $CODES; do
  for page in $PAGES; do
    base=/omni/; [[ $code == en ]] || base=/omni/$code/
    [[ $page == home ]] || base=$base$page/
    for w in $WIDTHS; do
      "$CHROME" --headless=new --user-data-dir="$OUT/profile" --hide-scrollbars --force-device-scale-factor=1 \
        --window-size=$w,${HEIGHT:-1500} --virtual-time-budget=4000 --screenshot="$OUT/$code-$page-$w.png" \
        "http://127.0.0.1:$PORT$base" > /dev/null 2>&1 || echo "no picture: $code $page $w" >&2
    done
  done
  echo "$code: $(ls "$OUT"/$code-*.png 2>/dev/null | wc -l | tr -d ' ') pictures"
done
