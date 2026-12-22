#!/bin/zsh
# The model the installed app has for a size (nano by default): Omni's own download, the newest
# generation first, as ModelLocator.resolve(variant:) finds it. The tools' default model: an upgrade
# removes the v5 folder ("nano"), so a path to it stops working the day the app moves to v5.1.
#   Tools/installed-model.sh [nano|small]
#   Tools/installed-model.sh name <model dir>   the model's name (EmbeddingModel.read), which names
#                                               the eval's index of it: <bed>/index-<name>-<width>-...
if [[ ${1:-} == name ]]; then
  python3 -I - "${2:?model dir}" <<'PY'
import json, sys
c = json.load(open(sys.argv[1] + "/config.json"))
n = c.get("omni_model")
if not n:
    size = {768: "nano", 1024: "small"}.get(c.get("text_config", {}).get("hidden_size"))
    n = {"jina_embeddings_v5_omni": "jina-embeddings-v5-omni-%s" % size,
         "jina_omni_%s_mlx" % size: "jina-embeddings-v5.1-omni-%s" % size}.get(c.get("model_type"))
print(n or "")
PY
  exit
fi
SIZE=${1:-nano}
D="$HOME/Library/Application Support/Omni"
for n in jina-embeddings-v5.1-omni-$SIZE $SIZE; do
  [[ -f "$D/$n/model.safetensors" && -f "$D/$n/config.json" ]] && { print -r -- "$D/$n"; exit 0; }
done
echo "no $SIZE model under $D" >&2; exit 1
