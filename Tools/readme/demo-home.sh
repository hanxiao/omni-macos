#!/bin/zsh
# A home folder of public material for the README's pictures (Tools/readme/shots.sh) and the site's
# clips (Tools/readme/clips.sh): this repository's own text, sixteen arXiv papers, paintings from The
# Met's Open Access (CC0), CC0 and public domain photos (photos.tsv: name, address, licence, page),
# NASA's film of the Apollo 11 launch, the site's two films, the office files of Tools/eval/office,
# four notes, three spoken memos and one scanned page. Nothing of the user's is in it.
#   Tools/readme/demo-home.sh <new dir>
set -euo pipefail
cd "$(dirname "$0")/../.."
HOME_DIR=${1:?usage: demo-home.sh <new dir>}
mkdir -p "$HOME_DIR"/{Projects/omni,Papers,Pictures/Paintings,Pictures/Camera,Movies,Recordings,Documents/Work,Documents/Scans,Documents/Notes}

# A project folder: the engine's sources and the design documents.
git archive HEAD README.md Package.swift Sources/OmniKit Sources/OmniCLI docs/CLI.md docs/OCR.md docs/DECISION.md docs/clipboard.md \
  | tar -x -C "$HOME_DIR/Projects/omni"
find "$HOME_DIR/Projects/omni/Sources/OmniKit" -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +

cp Tools/eval/office/* "$HOME_DIR/Documents/Work/"
cp site/omni/assets/omni-intro.mp4 site/omni/assets/omni-linked-macs.mp4 "$HOME_DIR/Movies/"
# NASA's 70 mm film of the launch, from just before the ignition and without the film's own edges.
[ -s "$HOME_DIR/Movies/Apollo 11 launch.mp4" ] || ffmpeg -v error -ss 16.5 -t 60 \
  -i "https://images-assets.nasa.gov/video/KSC_69-71212-sRGB/KSC_69-71212-sRGB~medium.mp4" \
  -vf "crop=660:500:30:110" -c:v libx264 -crf 18 -pix_fmt yuv420p "$HOME_DIR/Movies/Apollo 11 launch.mp4"
note() { print -r -- "$2" > "$HOME_DIR/Documents/Notes/$1.md" }
note "Kitchen" $'# Kitchen\n\nOak worktop, 38 mm, oiled. White tiles behind the sink only.\nOpen shelves on the left wall, no upper cabinets.\nKeep the old pine table.'
note "Miso soup" $'# Miso soup\n\n- 800 ml dashi\n- 3 tbsp white miso, stirred in off the heat\n- silken tofu, wakame, spring onion\n\nDo not let it boil once the miso is in.'
note "Books to read" $'# Books to read\n\n- The Overstory\n- A Field Guide to Getting Lost\n- The Peregrine\n- Piranesi'
note "Allotment" $'# Allotment\n\nTomatoes under glass until the middle of May.\nSow beans in two rounds, three weeks apart.\nThe rain barrel leaks at the tap.'
say -v Samantha -o "$HOME_DIR/Recordings/Voice memo 12.m4a" --data-format=aac \
  "Quick note on the kitchen. The plumber can come on Tuesday at nine to move the sink. We are going with the oak worktop, not the marble, and the tiles arrive at the end of the month."
say -v Daniel -o "$HOME_DIR/Recordings/Voice memo 14.m4a" --data-format=aac \
  "Reminder for the trip. The ferry leaves at six forty in the morning, so we need to be at the harbour by six. Bring the passports and the big tent."
say -o "$HOME_DIR/Recordings/Field notes on retrieval.m4a" --data-format=aac \
  "Field notes on retrieval. A dense retriever embeds the query and every document into the same representation space, and ranks the documents by cosine similarity. Normalize the vectors once, at index time."
swift Tools/readme/scan.swift "$HOME_DIR/Documents/Scans/Field notes on dense retrieval.pdf"
rm -f "$HOME_DIR/Documents/Scans/Field notes on dense retrieval.png"

# Papers from arXiv, photos under CC0 or in the public domain, paintings that The Met marks public domain.
python3 - "$HOME_DIR" Tools/readme/photos.tsv <<'PY'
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
for line in open(sys.argv[2]):
    name, url = line.split("\t")[:2]; path = f"{home}/Pictures/Camera/{name}"
    if not os.path.exists(path): print("photo", name, get(url, path, 20_000)); time.sleep(3)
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
    print("painting", name, get(meta["primaryImageSmall"], f"{home}/Pictures/Paintings/{name}", 10_000)); time.sleep(1)
PY

# The OCR workspace reads its model from the home's Application Support: point it at the real one.
OCR="$HOME/Library/Application Support/Omni/jina-ocr-v1-q8-mtp-mlx"
if [ -d "$OCR" ]; then
  mkdir -p "$HOME_DIR/Library/Application Support/Omni"
  ln -sfn "$OCR" "$HOME_DIR/Library/Application Support/Omni/jina-ocr-v1-q8-mtp-mlx"
fi
echo "demo home: $HOME_DIR ($(find "$HOME_DIR" -type f | wc -l | tr -d ' ') files)"
