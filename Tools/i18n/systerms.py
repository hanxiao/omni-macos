#!/usr/bin/env python3
"""macOS's own words in Omni's seven languages, measured on this Mac (Tools/i18n/GLOSSARY.md, "The words").

  systerms.py build [terms.json]          every English string of Finder, AppKit, System Settings, Photos, Preview, Shortcuts and
                                          the privacy pane with what the system says for it (default: $TMPDIR/omni-system-terms.json)
  systerms.py check [terms.json]          Omni's catalog keys whose English IS a system string and whose translation is none of
                                          the system's, per language
  systerms.py rows <lang> <rows.json> [terms.json]   the same for one language's rows ({key, english, translation})

Reads the system's tables and the catalog; writes only the terms file. Most differences are right (another sense of the
word); the list is for a reader to decide, not a gate."""
import collections, glob, json, os, subprocess, sys
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CATALOG = os.path.join(ROOT, "App", "Localizable.xcstrings")
def terms_path(i): return sys.argv[i] if len(sys.argv) > i else os.path.join(os.environ.get("TMPDIR", "."), "omni-system-terms.json")
LANGS = {"zh-Hans": "zh_CN", "zh-Hant": "zh_TW", "ja": "ja", "ko": "ko", "de": "de", "fr": "fr", "es": "es"}
ROOTS = ["/System/Library/CoreServices/Finder.app/Contents/Resources", "/System/Library/Frameworks/AppKit.framework/Resources",
         "/System/Applications/System Settings.app/Contents/Resources", "/System/Applications/Photos.app/Contents/Resources",
         "/System/Applications/Preview.app/Contents/Resources", "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/Resources",
         "/System/Library/PrivateFrameworks/FinderKit.framework/Resources", "/System/Applications/Shortcuts.app/Contents/Resources",
         "/System/Library/Frameworks/SwiftUI.framework/Resources", "/System/Library/PrivateFrameworks/UIFoundation.framework/Resources"]
if sys.argv[1] == "build":
    terms = collections.defaultdict(lambda: collections.defaultdict(collections.Counter))
    for root in ROOTS:
        for f in glob.glob(root + "/*.loctable"):
            try: d = json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", f], capture_output=True).stdout)
            except Exception: continue
            for k, v in d.get("en", {}).items():
                if not isinstance(v, str) or not (1 < len(v) < 80): continue
                for tag, sys_lang in LANGS.items():
                    t = d.get(sys_lang, {}).get(k)
                    if isinstance(t, str) and t.strip(): terms[v][tag][t] += 1
    out = {v: {tag: dict(c) for tag, c in by.items()} for v, by in terms.items()}
    json.dump(out, open(terms_path(2), "w", encoding="utf-8"), ensure_ascii=False)
    print(len(out), "English strings of the system")
elif sys.argv[1] == "rows":
    # systerms.py rows <lang> <rows.json>: the same for a list of {key, english, translation} rows of one language
    terms = json.load(open(terms_path(4), encoding="utf-8"))
    tag = sys.argv[2]; norm = lambda s: s.replace("...", "…").strip(); n = 0
    for r in json.load(open(sys.argv[3], encoding="utf-8")):
        en, ours = r.get("english"), r.get("translation")
        if not isinstance(en, str) or not isinstance(ours, str): continue
        theirs = (terms.get(en) or terms.get(norm(en)) or {}).get(tag)
        if not theirs or norm(ours) in {norm(t) for t in theirs}: continue
        n += 1
        top = sorted(theirs.items(), key=lambda kv: -kv[1])[:4]
        print(f"{en!r}: Omni {ours!r}   macOS " + ", ".join(f"{t!r} x{c}" for t, c in top))
    print(n, "rows whose English is a string of macOS itself and whose translation is not macOS's")
else:
    terms = json.load(open(terms_path(2), encoding="utf-8"))
    cat = json.load(open(CATALOG, encoding="utf-8"))["strings"]
    norm = lambda s: s.replace("...", "…").strip()
    n = 0
    for key in sorted(cat):
        e = cat[key]
        en = e.get("localizations", {}).get("en", {}).get("stringUnit", {}).get("value", key)
        system = terms.get(en) or terms.get(norm(en))
        if not system: continue
        for tag in LANGS:
            unit = e.get("localizations", {}).get(tag, {}).get("stringUnit")
            if not unit or tag not in system: continue
            ours = unit["value"]; theirs = system[tag]
            if norm(ours) not in {norm(t) for t in theirs}:
                n += 1
                top = sorted(theirs.items(), key=lambda kv: -kv[1])[:4]
                print(f"{tag:8} {en!r}: Omni {ours!r}   system " + ", ".join(f"{t!r}x{c}" for t, c in top))
    print(n, "differ")
