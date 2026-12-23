#!/bin/zsh
# The link preview (site/omni/assets/og-image.jpg, 2400 x 1260) and the repository's social preview
# (.github/social-preview.jpg, 1280 x 640, uploaded by hand in the repository's Settings: GitHub has
# no API for it), both from card.html.
set -euo pipefail
cd "$(dirname "$0")/../.."
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
shot() {  # <width> <height> <scale> <out.jpg>
  "$CHROME" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files --user-data-dir="$TMP/profile" \
    --force-device-scale-factor=$3 --window-size=$1,$2 --virtual-time-budget=4000 --screenshot="$TMP/shot.png" "file://$PWD/Tools/site/card.html" 2>/dev/null
  sips -s format jpeg -s formatOptions 88 "$TMP/shot.png" --out "$4" >/dev/null
  echo "$4 $(sips -g pixelWidth -g pixelHeight "$4" | awk '/pixel/ { printf "%s ", $2 }') $(stat -f %z "$4") bytes"
}
shot 1200 630 2 site/omni/assets/og-image.jpg
shot 1280 640 1 .github/social-preview.jpg
