#!/bin/zsh
# The MCP package (.mcpb) of Omni's tools: `omni mcp` with a manifest, for clients that install a
# server from a file (Claude Desktop) and for the MCP registry. It holds the app's own signed and
# notarized command, so it is built from the app that ships and works only beside it.
#   Scripts/build-mcpb.sh <Omni.app> <out.mcpb>
set -euo pipefail
APP=${1:?Omni.app} OUT=${2:?out.mcpb}
ROOT=${0:A:h:h}
OUT=${OUT:A}
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
DIR=$(mktemp -d)
trap 'rm -rf "$DIR"' EXIT
mkdir "$DIR/server"
cp "$APP/Contents/Helpers/omni" "$DIR/server/omni"
codesign --verify --strict "$DIR/server/omni"
cp "$ROOT/site/omni/assets/icon.png" "$DIR/icon.png"
VERSION=$VERSION python3 - "$DIR/manifest.json" <<'PY'
import json, os, sys
json.dump({
    "manifest_version": "0.3",
    "name": "omni",
    "display_name": "Omni",
    "version": os.environ["VERSION"],
    "description": "Search the files on this Mac by meaning: documents, code, photos, recordings and videos. Needs the free Omni app.",
    "long_description": "Omni indexes the folders you choose and finds files by what is in them, in any language, down to the page, line or moment. "
                        "Indexing and search run on the Mac. This package connects an MCP client to the Omni app, which has to be installed: "
                        "https://hanxiao.io/omni. It starts the app when it is closed.",
    "author": {"name": "Han Xiao", "url": "https://hanxiao.io"},
    "repository": {"type": "git", "url": "https://github.com/hanxiao/omni-macos"},
    "homepage": "https://hanxiao.io/omni",
    "support": "https://github.com/hanxiao/omni-macos/issues",
    "icon": "icon.png",
    "license": "Apache-2.0",
    "keywords": ["search", "files", "semantic search", "ocr", "photos", "macos", "local"],
    "server": {"type": "binary", "entry_point": "server/omni",
               "mcp_config": {"command": "${__dirname}/server/omni", "args": ["mcp"]}},
    "tools_generated": True,
    "compatibility": {"platforms": ["darwin"]},
}, open(sys.argv[1], "w"), indent=2)
PY
rm -f "$OUT"
# Fixed dates and no extra attributes: the same app makes the same file, and its hash is published.
find "$DIR" -exec touch -t 202601010000 {} +
( cd "$DIR" && zip -q -X "$OUT" manifest.json icon.png server/omni )
echo "$OUT $VERSION sha256 $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
