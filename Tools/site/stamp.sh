#!/bin/zsh
# Writes a release's version, checksum and date into a deployed copy of site/omni (release.yml and
# site.yml both run it, on the target tree and never on this repository's).
#   stamp.sh <dir> <version> <md5> [YYYY-MM-DD]
set -euo pipefail
DIR=$1 V=$2 MD5=$3 DAY=${4:-$(date +%F)}
LONG=$(date -j -f %F "$DAY" "+%B %-d, %Y")
sed -i '' -E \
  -e "s#(class=\"dl-ver\">)v[0-9.]+<#\1v$V<#g" \
  -e "s#(href=\")Omni-[0-9.]+\.dmg\"#\1Omni-$V.dmg\"#g" \
  -e "s#(class=\"dl-md5\">)[0-9a-f]+<#\1$MD5<#g" \
  -e "s#(name=\"twitter:data1\" content=\")[^\"]*\"#\1v$V\"#" \
  -e "s#(name=\"twitter:data2\" content=\")[^\"]*\"#\1$LONG\"#" \
  -e "s#(\"softwareVersion\": \")[^\"]*\"#\1$V\"#" \
  -e "s#(\"dateModified\": \")[^\"]*\"#\1$DAY\"#" \
  -e "s#(\"downloadUrl\": \"https://hanxiao.io/omni/)Omni-[0-9.]+\.dmg\"#\1Omni-$V.dmg\"#" "$DIR/index.html"
# The same page in the other languages (Tools/site/i18n.py), one folder down: their link to the disk image climbs.
for PAGE in "$DIR"/*/index.html; do
  grep -q 'class="dl-ver"' "$PAGE" || continue
  sed -i '' -E \
    -e "s#(class=\"dl-ver\">)v[0-9.]+<#\1v$V<#g" \
    -e "s#(href=\"\.\./)Omni-[0-9.]+\.dmg\"#\1Omni-$V.dmg\"#g" \
    -e "s#(class=\"dl-md5\">)[0-9a-f]+<#\1$MD5<#g" \
    -e "s#(\"softwareVersion\": \")[^\"]*\"#\1$V\"#" \
    -e "s#(\"dateModified\": \")[^\"]*\"#\1$DAY\"#" \
    -e "s#(\"downloadUrl\": \"https://hanxiao.io/omni/)Omni-[0-9.]+\.dmg\"#\1Omni-$V.dmg\"#" "$PAGE"
  grep -qF "href=\"../Omni-$V.dmg\"" "$PAGE" || { echo "stamp.sh: $PAGE has no place for the disk image" >&2; exit 1; }
done
sed -i '' -E -e "s#Omni-[0-9.]+\.dmg#Omni-$V.dmg#g" -e "s#v[0-9]+\.[0-9]+\.[0-9]+, for Apple silicon#v$V, for Apple silicon#" "$DIR/index.md" "$DIR/llms.txt"
for want in "class=\"dl-ver\">v$V<" "href=\"Omni-$V.dmg\"" "class=\"dl-md5\">$MD5<" "\"softwareVersion\": \"$V\""; do
  grep -qF "$want" "$DIR/index.html" || { echo "stamp.sh: the page has no place for $want" >&2; exit 1; }
done
# In the site's own repository, the index agents find skills by (/.well-known/agent-skills, Cloudflare's discovery draft
# 0.2). It names the skill's hash, so it can only be written where the skill is published.
if [ -e "$DIR/../.nojekyll" ] && [ -e "$DIR/SKILL.md" ]; then
  mkdir -p "$DIR/../.well-known/agent-skills"
  python3 - "$DIR/SKILL.md" "$DIR/../.well-known/agent-skills/index.json" <<'PY'
import hashlib, json, os, re, sys
text = open(sys.argv[1], "rb").read()
says = lambda k: re.search(rf"^{k}: (.*)$", text.decode(), flags=re.M)[1]
url = "https://hanxiao.io/omni/SKILL.md"
omni = {"name": says("name"), "type": "skill-md", "description": says("description"), "url": url,
        "digest": "sha256:" + hashlib.sha256(text).hexdigest()}
path = sys.argv[2]
doc = {}
if os.path.exists(path):
    try:
        loaded = json.load(open(path, encoding="utf-8"))
        if isinstance(loaded, dict):
            doc = loaded
    except ValueError:
        pass
skills = doc.get("skills") if isinstance(doc.get("skills"), list) else []
out, placed = [], False
for s in skills:
    if isinstance(s, dict) and (s.get("url") == url or s.get("name") == omni["name"]):
        if not placed:
            out.append(omni)
            placed = True
        continue
    out.append(s)
if not placed:
    out.insert(0, omni)
doc["$schema"] = "https://schemas.agentskills.io/discovery/0.2.0/schema.json"
doc["skills"] = out
with open(path, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
PY
fi
echo "stamped v$V (md5 $MD5, $DAY)"
