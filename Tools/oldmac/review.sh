#!/bin/zsh
# The app on an older macOS, in a virtual machine: its windows as that system draws them.
#
# The guest is a Tart machine made from a Cirrus Labs image (user admin, password admin, logged in
# at the console, Remote Login on), already running:
#
#   tart clone ghcr.io/cirruslabs/macos-sequoia-vanilla:latest seq    # macos-sonoma-vanilla for 14
#   tart set seq --cpu 6 --memory 12288 --display 1920x1200
#   tart run seq --no-graphics &
#   Tools/oldmac/review.sh seq <renamed Omni.app> <new out dir> [documents dir]
#
# The app (a renamed copy, Scripts/chaos-app.sh), the Nano model, the OCR model when this Mac has
# one, and a folder of documents are copied in; Tools/oldmac/guest-review.sh drives the copy there
# through the perf script and pictures each window; the pictures and the guest's log come back to
# <out dir>. The folder is added PAUSED: the guest's virtual GPU loads the model, passes its
# self-test and embeds a query, and hangs under an indexing pass ("[METAL] Command buffer execution
# failed: Caused GPU Hang Error", the app gone). So the results list is empty there; everything
# around it is the older system's own drawing.
#
# TART names the tart binary when it is not on the PATH; TART_HOME is tart's own.
set -euo pipefail
cd "${0:A:h}/../.."
VM=${1:?tart machine name}; APP=${2:?a renamed copy of Omni.app}; OUT=${3:?new out dir}; DOCS=${4:-}
TART=${TART:-tart}
NANO="$HOME/Library/Application Support/Omni/nano"
OCR="$HOME/Library/Application Support/Omni/jina-ocr-v1-q8-mtp-mlx"
[[ -e $OUT ]] && { echo "$OUT exists" >&2; exit 1; }
[[ -d $NANO ]] || { echo "no Nano model at $NANO" >&2; exit 1; }
IP=$($TART ip "$VM") || { echo "machine $VM is not running" >&2; exit 1; }
mkdir -p "$OUT"
KEY="$OUT/key"; ssh-keygen -q -t ed25519 -N "" -C oldmac-review -f "$KEY"
ASK="$OUT/askpass.sh"; printf '#!/bin/sh\necho admin\n' > "$ASK"; chmod +x "$ASK"
O=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10)
SSH_ASKPASS="$ASK" SSH_ASKPASS_REQUIRE=force DISPLAY=none ssh $O -o PreferredAuthentications=password -o PubkeyAuthentication=no \
  admin@$IP 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys' < "$KEY.pub"
O+=(-i "$KEY")
RUN=review-$(date +%H%M%S)
ssh $O admin@$IP "mkdir -p ~/omni/nano ~/omni/docs ~/omni/$RUN"
rsync -a -e "ssh $O" "$APP" admin@$IP:omni/$RUN/
rsync -a -e "ssh $O" "$NANO/" admin@$IP:omni/nano/
[[ -d $OCR ]] && { ssh $O admin@$IP 'mkdir -p "$HOME/Library/Application Support/Omni"'; rsync -a -e "ssh $O" "$OCR" 'admin@'$IP':Library/Application\ Support/Omni/'; }
[[ -n $DOCS ]] && rsync -a -e "ssh $O" "$DOCS/" admin@$IP:omni/docs/
rsync -a -e "ssh $O" Tools/oldmac/guest-review.sh admin@$IP:omni/
ssh $O admin@$IP "cd ~/omni && ./guest-review.sh ~/omni/$RUN/${APP:t} ~/omni/nano ~/omni/docs ~/omni/$RUN/run 2>&1" | tee "$OUT/guest.log" | grep -v '^\[perf\] listen\|^\[perf\] shotwin' || true
rsync -a -e "ssh $O" admin@$IP:omni/$RUN/run/png/ "$OUT/"
rm -f "$KEY" "$KEY.pub" "$ASK"
ls "$OUT"
