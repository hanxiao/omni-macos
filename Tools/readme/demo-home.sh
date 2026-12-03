#!/bin/zsh
# A home folder of public material for the README's pictures (Tools/readme/shots.sh): this
# repository's own text, sixteen arXiv papers, paintings from The Met's Open Access (CC0), the
# office files of Tools/eval/office, the site's two films, one spoken note and one scanned page.
# Nothing of the user's is in it.
#   Tools/readme/demo-home.sh <new dir>
set -euo pipefail
cd "$(dirname "$0")/../.."
HOME_DIR=${1:?usage: demo-home.sh <new dir>}
mkdir -p "$HOME_DIR"/{Projects/omni,Papers,Media/Paintings,Media/Recordings,Documents/Work,Documents/Scans}

# The repository's text: sources and notes, without the weights' recipes and the pictures.
git archive HEAD README.md Package.swift project.yml Sources/OmniKit Sources/OmniCLI Sources/OmniLink App docs Scripts \
  | tar -x -C "$HOME_DIR/Projects/omni"
rm -rf "$HOME_DIR/Projects/omni/Sources/OmniKit/Resources" "$HOME_DIR/Projects/omni/App/Assets.xcassets" \
       "$HOME_DIR/Projects/omni/docs/assets"
find "$HOME_DIR/Projects/omni" \( -name '*.icns' -o -name '*.png' -o -name '*.icon' \) -prune -exec rm -rf {} +

cp Tools/eval/office/* "$HOME_DIR/Documents/Work/"
cp site/omni/assets/omni-intro.mp4 site/omni/assets/omni-linked-macs.mp4 "$HOME_DIR/Media/Recordings/"
say -o "$HOME_DIR/Media/Recordings/Field notes on retrieval.m4a" --data-format=aac \
  "Field notes on retrieval. A dense retriever embeds the query and every document into the same representation space, and ranks the documents by cosine similarity. Normalize the vectors once, at index time."
swift Tools/readme/scan.swift "$HOME_DIR/Documents/Scans/Field notes on dense retrieval.pdf"
rm -f "$HOME_DIR/Documents/Scans/Field notes on dense retrieval.png"

# Papers from arXiv, paintings that The Met marks public domain.
python3 - "$HOME_DIR" <<'PY'
import json, os, sys, time, urllib.request
home = sys.argv[1]
UA = {"User-Agent": "demo-home-fetch/1.0"}
def get(url, path, least):
    if os.path.exists(path) and os.path.getsize(path) >= least: return True
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=UA), timeout=60) as r: data = r.read()
    except Exception as e:
        print("failed", url, e); return False
    if len(data) < least: print("too small", url); return False
    open(path, "wb").write(data); return True
papers = {"1706.03762": "Attention Is All You Need", "1810.04805": "BERT", "1908.10084": "Sentence-BERT",
          "2004.12832": "ColBERT", "2103.00020": "CLIP", "2212.04356": "Whisper",
          "2205.13147": "Matryoshka Representation Learning", "1802.03426": "UMAP", "1603.09320": "HNSW",
          "2005.11401": "Retrieval-Augmented Generation", "2401.08281": "The Faiss Library",
          "2409.10173": "jina-embeddings-v3", "2412.08802": "jina-clip-v2", "2506.18902": "jina-embeddings-v4",
          "2106.09685": "LoRA", "2010.11929": "Vision Transformer"}
for pid, name in papers.items():
    print("paper", name, get(f"https://arxiv.org/pdf/{pid}", f"{home}/Papers/{name}.pdf", 100_000)); time.sleep(3)
clean = lambda s, n: "".join(c for c in s if c.isalnum() or c in " -")[:n].strip()
for oid in [436535, 45434, 437980, 436528, 438817, 436121, 437133, 435809, 436105, 459055,
            437853, 436965, 11417, 10481, 436947, 438722, 437329, 435882, 436532, 337069]:
    try:
        with urllib.request.urlopen(urllib.request.Request(
                f"https://collectionapi.metmuseum.org/public/collection/v1/objects/{oid}", headers=UA), timeout=30) as r:
            meta = json.load(r)
    except Exception as e:
        print("failed", oid, e); continue
    if not meta.get("isPublicDomain") or not meta.get("primaryImageSmall"): continue
    name = f"{clean(meta['title'], 60)} - {clean(meta.get('artistDisplayName') or 'Unknown', 40)}.jpg"
    print("painting", name, get(meta["primaryImageSmall"], f"{home}/Media/Paintings/{name}", 10_000)); time.sleep(1)
PY

# The OCR workspace reads its model from the home's Application Support: point it at the real one.
OCR="$HOME/Library/Application Support/Omni/jina-ocr-v1-q8-mtp-mlx"
if [ -d "$OCR" ]; then
  mkdir -p "$HOME_DIR/Library/Application Support/Omni"
  ln -sfn "$OCR" "$HOME_DIR/Library/Application Support/Omni/jina-ocr-v1-q8-mtp-mlx"
fi
echo "demo home: $HOME_DIR ($(find "$HOME_DIR" -type f | wc -l | tr -d ' ') files)"
