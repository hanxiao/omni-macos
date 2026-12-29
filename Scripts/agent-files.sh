#!/bin/zsh
# The files agents find Omni by, made from what the app says of itself, and checked against it:
#   skills/search-mac-files/SKILL.md    what `npx skills add hanxiao/omni-macos` and `gh skill install` read
#   plugins/omni/                        the plugin for Claude and Codex, with the same skill in it
#   server.json                          the entry for the MCP Registry
#
#   Scripts/agent-files.sh [--check] [SKILL.md printed by `omni skill`]
#   Scripts/agent-files.sh --version <x.y.z>      in every manifest (the release workflow does this)
#   Scripts/agent-files.sh --export <new dir>     the plugin as a repository of its own, hanxiao/omni-macos-plugin, in the form
#                                                 Claude's directory takes: under 50 MiB, the skill without the MCP server
#                                                 (a local one is for Verified organizations), and not called "Omni", which
#                                                 is another connector there. Its workflow runs this at each release
#                                                 (Scripts/plugin-repo.yml, there as .github/workflows/sync.yml)
#
# The skill is the text of `omni skill` and one section for a Mac that has no Omni yet. Without a file it asks the
# installed app, and only while that is running: `omni` would start it. --check changes nothing and fails on a
# difference; run it, and then this, when a release changes the tools.
set -euo pipefail
ROOT=${0:A:h:h} OMNI=/Applications/Omni.app/Contents/Helpers/omni
CHECK= SAID=
if [ "${1:-}" = --version ]; then
  cd "$ROOT"
  python3 - "${2:?a version}" <<'PY'
import json, re, sys
v = sys.argv[1]
assert re.fullmatch(r"\d+\.\d+\.\d+", v), v
for f in ("plugins/omni/.claude-plugin/plugin.json", "plugins/omni/plugin.json", "server.json"):
    d = json.load(open(f)); old = d["version"]; d["version"] = v
    for p in d.get("packages", []):     # its hash is the release's: mcp-registry.yml fills it in
        p["version"] = v; p["identifier"] = p["identifier"].replace(old, v)
    open(f, "w").write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")
print("manifests say", v)
PY
  exit
elif [ "${1:-}" = --export ]; then
  OUT=${2:?a new folder}; [ ! -e "$OUT" ] || { echo "agent-files.sh: $OUT exists" >&2; exit 2; }
  mkdir -p "$OUT"
  ( cd "$ROOT" && cp -R .claude-plugin .agents plugins skills LICENSE "$OUT/" )
  rm "$OUT/plugins/omni/.mcp.json" "$OUT/plugins/omni/mcp.json"
  cp "$ROOT/plugins/omni/assets/icon.png" "$OUT/plugins/omni/.claude-plugin/icon.png"
  python3 - "$ROOT/plugins/omni/README.md" "$OUT" <<'PY'
import json, sys
source, out = sys.argv[1:]
def edit(name, change):
    with open(f"{out}/{name}", encoding="utf-8") as f: d = json.load(f)
    change(d)
    with open(f"{out}/{name}", "w", encoding="utf-8") as f: f.write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")
own = {"displayName": "Omni for Mac"}
edit("plugins/omni/.claude-plugin/plugin.json", lambda d: d.update(own, icon="./.claude-plugin/icon.png", repository="https://github.com/hanxiao/omni-macos-plugin",
    privacyPolicyUrl="https://hanxiao.io/omni/#privacy", supportUrl="https://github.com/hanxiao/omni-macos/issues",
    documentationUrl="https://hanxiao.io/omni/help/"))
edit(".claude-plugin/marketplace.json", lambda d: d["plugins"][0].update(own))
text = open(source, encoding="utf-8").read()
def swap(old, new):
    global text
    assert text.count(old) == 1, old
    text = text.replace(old, new)
swap("hanxiao/omni-macos --sparse .claude-plugin plugins\n", "hanxiao/omni-macos-plugin\n")
swap("hanxiao/omni-macos --sparse .agents --sparse plugins\n", "hanxiao/omni-macos-plugin\n")
swap("`--sparse` fetches the plugin alone, about 1 MB. Without it, a copy of the whole repository stays on your disk.\n\n", "")
swap("# Omni\n", "# Omni for Mac\n")
swap("[How to connect other agents](https://hanxiao.io/omni/guides/search-mac-files-from-claude-codex-cursor/)", "[Help](https://hanxiao.io/omni/help/)")
swap("from Claude Code, Cowork or Codex", "from Claude Code or Codex")   # Cowork cannot run a command on the Mac
swap("The plugin holds a skill that uses the `omni` command, and the same tools as a local MCP server for apps that cannot run a command.",
     "The plugin is one skill, which uses the `omni` command.")
swap("npx skills add hanxiao/omni-macos`", "npx skills add hanxiao/omni-macos-plugin`")
for name in ("README.md", "plugins/omni/README.md"): open(f"{out}/{name}", "w", encoding="utf-8").write(text)
# The directory refuses a plugin whose words lead to a server it does not declare.
for name in ("skills", "plugins/omni/skills"):
    name = f"{out}/{name}/search-mac-files/SKILL.md"
    text = open(name, encoding="utf-8").read()
    swap("Where the command below cannot be run, as in a sandbox, the same tools are the MCP server `/Applications/Omni.app/Contents/Helpers/omni mcp`. `decide` is", "`decide` is")
    assert "MCP" not in text, name
    open(name, "w", encoding="utf-8").write(text)
with open(f"{out}/README.md", "a", encoding="utf-8") as f:
    f.write("\nThis repository is made from [hanxiao/omni-macos](https://github.com/hanxiao/omni-macos) at each release. Changes go there.\n")
PY
  find "$OUT" -name .DS_Store -delete
  echo "$OUT: $(find "$OUT" -type f | wc -l | tr -d ' ') files, $(du -sh "$OUT" | cut -f1)"
  exit
fi
for a in "$@"; do [ "$a" = --check ] && CHECK=1 || SAID=$a; done
if [ -z "$SAID" ]; then
  pgrep -xq Omni || { echo "agent-files.sh: Omni is not running; open it, or give a file that holds what 'omni skill' prints" >&2; exit 2; }
  SAID=$(mktemp); trap 'rm -f "$SAID"' EXIT
  "$OMNI" skill > "$SAID"
fi
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "${OMNI:h:h}/Info.plist" 2>/dev/null || true)
ROOT=$ROOT CHECK=$CHECK SAID=$SAID VERSION=$VERSION python3 - <<'PY'
import json, os, sys
root, check = os.environ["ROOT"], bool(os.environ["CHECK"])
said = open(os.environ["SAID"], encoding="utf-8").read().rstrip("\n") + "\n"
assert said.startswith("---\nname: search-mac-files\n") and said.count("\n## Using it\n") == 1, "not what `omni skill` prints"
end = said.index("\n---\n")
# An unquoted YAML value may not hold ": " or " #": the skill's front matter then reads as nothing, and no agent finds it.
for line in said[4:end].split("\n"):
    key, _, value = line.partition(": ")
    assert value and ": " not in value and " #" not in value, f"not a plain YAML value: {line[:80]}"
skill = (said[:end] + "\nlicense: Apache-2.0\ncompatibility: macOS 14 or later on Apple silicon, with the free Omni app (https://hanxiao.io/omni)" + said[end:]).replace("\n## Using it\n", """
## If Omni is not there yet

`ls /Applications/Omni.app` says whether it is installed. If it is not, ask the user first, then `brew install omni`. The user opens it once, lets it download its search model (0.4 GB) and adds the folders to search. Do not answer macOS permission prompts for them.

Where the command below cannot be run, as in a sandbox, the same tools are the MCP server `/Applications/Omni.app/Contents/Helpers/omni mcp`. `decide` is there once the user has downloaded the decision model.

## Using it
""")
files = {"skills/search-mac-files/SKILL.md": skill, "plugins/omni/skills/search-mac-files/SKILL.md": skill,
         "plugins/omni/LICENSE": open(os.path.join(root, "LICENSE"), encoding="utf-8").read()}
wrong = []
for name, text in files.items():
    path = os.path.join(root, name)
    if os.path.exists(path) and open(path, encoding="utf-8").read() == text: continue
    wrong.append(name)
    if not check:
        os.makedirs(os.path.dirname(path), exist_ok=True); open(path, "w", encoding="utf-8").write(text); print("wrote", name)
# One version in every manifest, and no less than the app's own.
versions = {}
for name, at in (("plugins/omni/.claude-plugin/plugin.json", ["version"]), ("plugins/omni/plugin.json", ["version"]), ("server.json", ["version"])):
    path = os.path.join(root, name)
    if os.path.exists(path): versions[name] = json.load(open(path))["version"]
if len(set(versions.values())) > 1: print("versions differ:", versions); wrong.append("versions")
if check and wrong: sys.exit("agent-files.sh: out of date: " + ", ".join(wrong) + "\n  run Scripts/agent-files.sh, then python3 Tools/site/build.py")
print("up to date" if not wrong else "done")
PY
