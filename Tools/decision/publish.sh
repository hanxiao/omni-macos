#!/bin/bash
# Publish the decision model's build (convert.py's output) as GitHub release assets, where
# DecisionModelCatalog looks for them. The files go up one by one, the manifest last, so a
# half-finished upload never names a shard that is not there. An asset takes the uploaded file's
# name, so each file is uploaded through a link that has the asset's.
#
#   Tools/decision/publish.sh <build dir>
set -euo pipefail

REPO="${DECISION_REPO:-hanxiao/omni-macos}"
TAG="${DECISION_TAG:-decision-weights-v1}"
PREFIX="jina-decision-v1-q4-mlx"          # DecisionModelCatalog.build
DIR="$(cd "${1:?usage: publish.sh <build dir>}" && pwd)"
[ -f "$DIR/omni-decision.json" ] || { echo "no omni-decision.json in $DIR"; exit 1; }

echo "checking $DIR against its manifest"
python3 - "$DIR" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]
for f in json.load(open(f"{d}/omni-decision.json"))["files"]:
    p = f"{d}/{f['name']}"
    h = hashlib.sha256()
    with open(p, "rb") as r:
        while b := r.read(1 << 24): h.update(b)
    assert os.path.getsize(p) == f["bytes"] < 2 << 30 and h.hexdigest() == f["sha256"], f"{f['name']} does not match"
PY

if ! gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  gh release create "$TAG" --repo "$REPO" --title "jina-decision-v1 MLX weights" --latest=false \
    --notes "MLX-Swift weights for the optional decision model in Omni, converted from [jinaai/jina-decision-v1](https://huggingface.co/jinaai/jina-decision-v1) by Tools/decision/convert.py. docs/DECISION.md has the quantization and what it costs. License: CC BY-NC 4.0, as the original; for commercial use see the model card."
fi

LINKS="$(mktemp -d)"; trap 'rm -rf "$LINKS"' EXIT
have="$(gh api --paginate "/repos/$REPO/releases/tags/$TAG" -q '.assets[] | "\(.name) \(.size)"')"
for f in $(python3 -c 'import json,sys; print("\n".join(f["name"] for f in json.load(open(sys.argv[1]))["files"]))' "$DIR/omni-decision.json") omni-decision.json; do
  name="$PREFIX-$f"
  if [ "$f" != omni-decision.json ] && grep -qx "$name $(stat -f %z "$DIR/$f")" <<<"$have"; then echo "   $name is there"; continue; fi
  echo "   $name"
  ln -s "$DIR/$f" "$LINKS/$name"
  gh release upload "$TAG" "$LINKS/$name" --repo "$REPO" --clobber
done
echo "done: https://github.com/$REPO/releases/tag/$TAG"
