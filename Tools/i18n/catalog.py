#!/usr/bin/env python3
"""The app's String Catalog, kept in step with the code and with its eight languages (ui.md, "Eight languages").

  Tools/i18n/catalog.py sync                 after Scripts/build-app.sh: take every localizable string the compiler met
                                             (the app's, OmniKit's, OmniLink's) into App/Localizable.xcstrings, turn the
                                             comments that begin `Plural. One: "..."` into English plural variations,
                                             mark what has no words (a bare number, "%@") as not for translation, and
                                             remove a key the code no longer has
  Tools/i18n/catalog.py status               keys, and how many each language still lacks
  Tools/i18n/catalog.py export <lang> <out>  what <lang> still lacks, as JSON: the English, the comment, where it is used
  Tools/i18n/catalog.py export --all <lang> <out>   every key, translated ones with their translation (for a review)
  Tools/i18n/catalog.py import <lang> <in>   merge translations: export's rows with "translation" filled in; for a plural
                                             {"one": "...", "other": "..."} (the forms the language has: status prints them)
  Tools/i18n/catalog.py validate <lang> <in> the same checks, and nothing written
  Tools/i18n/catalog.py check                exit 1 when a key lacks a language, a plural lacks a form its language has,
                                             or a translation's placeholders are not the English ones

The catalog is the one source: no per-language files are kept beside it.
"""
import difflib, glob, json, os, re, subprocess, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CATALOG = os.path.join(ROOT, "App", "Localizable.xcstrings")
# What macOS itself shows of Omni: the permission prompts (keyed by Info.plist key) and the Services menu item.
OTHERS = {"InfoPlist": os.path.join(ROOT, "App", "InfoPlist.xcstrings"), "ServicesMenu": os.path.join(ROOT, "App", "ServicesMenu.xcstrings"),
          # What Siri and Spotlight take as a request for one of Omni's shortcuts: each key has a set of phrases.
          "AppShortcuts": os.path.join(ROOT, "App", "AppShortcuts.xcstrings")}
INTERMEDIATES = os.path.join(ROOT, ".build", "xcode-rel", "Build", "Intermediates.noindex", "Omni.build", "Release")
TARGETS = ["Omni.build", "OmniKit.build", "OmniKit-t.build", "OmniLink.build", "OmniLink-t.build"]
LANGS = ["zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"]
# The plural forms a translation must give (CLDR). French and Spanish also have "many" (a million): it falls back to other.
FORMS = {"zh-Hans": ["other"], "zh-Hant": ["other"], "ja": ["other"], "ko": ["other"],
         "de": ["one", "other"], "fr": ["one", "other"], "es": ["one", "other"], "en": ["one", "other"]}
SPEC = re.compile(r"%(?:(\d+)\$)?[-+ 0#]*\d*(?:\.\d+)?(lld|llu|ld|lu|lf|d|u|f|@|s|x|X|c|e|g|a)")
PLURAL = re.compile(r'^Plural\. One: "((?:[^"\\]|\\.)*)"\.?\s*')


def load(path=CATALOG):
    return json.load(open(path, encoding="utf-8"))


def save(cat, path=CATALOG):
    # As Xcode writes it: sorted keys, " : " separators, two spaces. A catalog Xcode opened and one this wrote do not differ.
    text = json.dumps(cat, ensure_ascii=False, indent=2, sort_keys=True, separators=(",", " : "))
    # Whole or not at all: a reader beside this (a translator's `validate`) never meets half a file.
    with open(path + ".tmp", "w", encoding="utf-8") as f: f.write(text)
    os.replace(path + ".tmp", path)


def tables():
    """Every catalog: ("" for Localizable, else its table's name) -> path."""
    return {"": CATALOG, **OTHERS}


def stringsdata():
    files = []
    for t in TARGETS:
        files += glob.glob(os.path.join(INTERMEDIATES, t, "Objects-normal", "arm64", "*.stringsdata"))
    return files


def places():
    """key -> ["App/SettingsView.swift:21", ...], from the compiler's own record."""
    out = {}
    for f in stringsdata():
        d = json.load(open(f, encoding="utf-8"))
        src = os.path.relpath(d.get("source", ""), ROOT)
        for e in d.get("tables", {}).get("Localizable", []):
            if "location" in e: out.setdefault(e["key"], []).append(f"{src}:{e['location']['startingLine']}")
    return out


def specs(text):
    """The placeholders of a format string, by argument position: ["lld", "@"]."""
    found, auto = {}, 0
    for m in SPEC.finditer(text.replace("%%", "")):
        if m.group(1): pos = int(m.group(1))
        else: auto += 1; pos = auto
        kind = m.group(2)
        kind = {"ld": "lld", "d": "lld", "lu": "llu", "u": "llu", "lf": "f"}.get(kind, kind)
        found[pos] = kind
    return [found[k] for k in sorted(found)]


def wordless(key):
    """Nothing for a translator: no letters, and not two values with something between them (a comma or a dash that
    another language writes differently)."""
    rest = SPEC.sub("", key)
    return not re.search(r"[A-Za-z]{2,}", rest) and not (len(SPEC.findall(key)) >= 2 and rest.strip())


def singular(key, example):
    """The key's form for one, from an example of it ("Invoices, 1 file" for "%@, %lld files"): what the example
    writes where the key has a placeholder is the placeholder again, and the words are the example's."""
    held = SPEC.findall(key) and [m[0] for m in SPEC.finditer(key)]
    marked = key
    for i, h in enumerate(held or []): marked = marked.replace(h, chr(0xE000 + i), 1)
    for i, h in enumerate(held or []): example = example.replace(h, chr(0xE000 + i), 1)        # an example may keep one as it is
    out = []
    for op, a0, a1, b0, b1 in difflib.SequenceMatcher(None, marked, example, autojunk=False).get_opcodes():
        marks = [c for c in marked[a0:a1] if 0xE000 <= ord(c) < 0xE100]
        if op == "equal": out.append(marked[a0:a1])
        elif marks: out.append("".join(marks))                 # the example's value stands where the placeholder is
        elif op in ("replace", "insert"): out.append(example[b0:b1])
    text = "".join(out)
    for i, h in enumerate(held or []): text = text.replace(chr(0xE000 + i), h)
    return text


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def english(entry, key):
    en = entry.get("localizations", {}).get("en", {})
    if "stringSet" in en: return list(en["stringSet"]["values"])
    if "variations" in en:
        p = en["variations"]["plural"]
        return {k: v["stringUnit"]["value"] for k, v in p.items()}
    return en.get("stringUnit", {}).get("value", key)


def translation(entry, lang):
    loc = entry.get("localizations", {}).get(lang)
    if not loc: return None
    if "stringSet" in loc: return list(loc["stringSet"]["values"]) if loc["stringSet"].get("state") == "translated" else None
    if "variations" in loc:
        return {k: v["stringUnit"]["value"] for k, v in loc["variations"]["plural"].items()}
    u = loc.get("stringUnit")
    return u["value"] if u and u.get("state") == "translated" else None


def wanted(cat):
    """The keys a translator owes: extracted or manual, with words, not stale."""
    return [k for k, e in cat["strings"].items()
            if e.get("shouldTranslate", True) and e.get("extractionState") != "stale"]


def sync():
    files = stringsdata()
    if not files: sys.exit(f"no .stringsdata under {INTERMEDIATES}: build first (Scripts/build-app.sh Release)")
    for path in (CATALOG, OTHERS["AppShortcuts"]):
        if not os.path.exists(path): json.dump({"sourceLanguage": "en", "strings": {}, "version": "1.0"}, open(path, "w"))
        args = ["xcrun", "xcstringstool", "sync", path]
        for f in files: args += ["--stringsdata", f]
        subprocess.run(args, check=True, stderr=subprocess.DEVNULL if path != CATALOG else None)
    save(load(OTHERS["AppShortcuts"]), OTHERS["AppShortcuts"])
    cat = load()
    # A key the code no longer has goes, with its translations: nothing draws it, and a catalog that keeps it has a
    # translator read it again at every review. (Xcode keeps such a key as "stale".)
    gone = sorted(k for k, e in cat["strings"].items() if e.get("extractionState") == "stale")
    for key in gone: del cat["strings"][key]
    plurals = made = 0
    for key, e in cat["strings"].items():
        if wordless(key):
            e["shouldTranslate"] = False
            continue
        m = PLURAL.match(e.get("comment", ""))
        if m:
            plurals += 1
            one = singular(key, m.group(1).replace('\\"', '"'))
            if sorted(SPEC.findall(one)) != sorted(SPEC.findall(key)): sys.exit(f"the form for one lost a placeholder: {key!r} -> {one!r}")
            en = {"variations": {"plural": {"one": unit(one), "other": unit(key)}}}
            if e.get("localizations", {}).get("en") != en:
                e.setdefault("localizations", {})["en"] = en; made += 1
    save(cat)
    keys = wanted(cat)
    print(f"{len(cat['strings'])} keys: {len(keys)} to translate, {plurals} plural ({made} new), {len(gone)} no longer in the code and removed")
    for key in gone: print(f"  removed {key!r}")


def status():
    cats = {t: load(p) for t, p in tables().items()}
    keys = [(t, k) for t, c in cats.items() for k in wanted(c)]
    words = sum(len(re.findall(r"[A-Za-z']+", str(english(cats[t]["strings"][k], k)))) for t, k in keys)
    print(f"{len(keys)} keys to translate, {words} words")
    for lang in LANGS:
        missing = [k for t, k in keys if translation(cats[t]["strings"][k], lang) is None]
        print(f"  {lang:8} lacks {len(missing)}")


def export(lang, out, everything=False):
    where = places(); rows = []
    for table, path in tables().items():
        cat = load(path)
        for key in sorted(wanted(cat)):
            e = cat["strings"][key]; have = translation(e, lang)
            if have is not None and not everything: continue
            row = {"key": key, "english": english(e, key)}
            if isinstance(row["english"], dict): row["forms"] = FORMS[lang]
            if table: row["table"] = table
            if e.get("comment"): row["comment"] = e["comment"]
            if not table and key in where: row["used"] = where[key][:4]
            if have is not None: row["translation"] = have
            rows.append(row)
    json.dump(rows, open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print(f"{len(rows)} keys -> {out}")


def problems(key, entry, lang, value):
    out = []
    source = english(entry, key)
    if isinstance(source, list):          # a shortcut's phrases: as many as the language wants, each naming the app
        if not isinstance(value, list) or not value: return [f"{lang}: a list of phrases is needed: {key!r}"]
        return [f"{lang}: a phrase without ${{applicationName}}: {v!r}" for v in value if "${applicationName}" not in v or not v.strip()]
    plural = isinstance(source, dict)
    want = specs(source["other"] if plural else source)
    if plural:
        if not isinstance(value, dict): return [f"{lang}: a plural needs its forms: {key!r}"]
        for form in FORMS[lang]:
            if not value.get(form): out.append(f"{lang}: no '{form}' form: {key!r}")
        texts = list(value.values())
    else:
        if isinstance(value, dict): return [f"{lang}: forms given for a key that is not a plural: {key!r}"]
        texts = [value]
    for t in texts:
        if not t.strip(): out.append(f"{lang}: empty: {key!r}")
        got = specs(t)
        named = lambda x: sorted(re.findall(r"\$\{\w+\}", x))
        if named(t) != named(source["other"] if plural else source): out.append(f"{lang}: ${{names}} differ: {key!r} -> {t!r}")
        # A plural's form may leave the number out ("one": "Past Day"); nothing may add or retype a placeholder.
        if got != want and not (plural and len(got) < len(want) and all(g in want for g in got)):
            out.append(f"{lang}: placeholders {got} for {want}: {key!r} -> {t!r}")
        if t != t.strip(): out.append(f"{lang}: space at an end: {key!r} -> {t!r}")
    return out


def merge(lang, path, write=True):
    """A list of export's rows with "translation" filled in (a row's "table" says which catalog), or {"key": text} for
    the app's own."""
    assert lang in LANGS, lang
    given = json.load(open(path, encoding="utf-8"))
    if isinstance(given, dict): given = [{"key": k, "translation": v} for k, v in given.items()]
    cats = {t: load(p) for t, p in tables().items()}
    done = 0; bad = []
    for row in given:
        key, value, table = row["key"], row.get("translation"), row.get("table", "")
        if value is None: continue
        e = cats.get(table, {"strings": {}})["strings"].get(key)
        if e is None: bad.append(f"{lang}: not a key of the catalog: {key!r}"); continue
        errs = problems(key, e, lang, value)
        if errs: bad += errs; continue
        loc = ({"variations": {"plural": {f: unit(v) for f, v in value.items()}}} if isinstance(value, dict)
               else {"stringSet": {"state": "translated", "values": value}} if isinstance(value, list) else unit(value))
        e.setdefault("localizations", {})[lang] = loc; done += 1
    if write:
        for t, p in tables().items(): save(cats[t], p)
    lacking = sum(1 for t, c in cats.items() for k in wanted(c) if translation(c["strings"][k], lang) is None)
    print(f"{lang}: {lacking} keys still lack a translation")
    print(f"{lang}: {done} merged, {len(bad)} refused")
    for b in bad[:60]: print("  " + b)
    return not bad


def check():
    bad = []; n = 0
    for table, path in tables().items():
        cat = load(path)
        for key in wanted(cat):
            e = cat["strings"][key]; n += 1
            for lang in LANGS:
                value = translation(e, lang)
                if value is None: bad.append(f"{lang}: missing: {key!r}"); continue
                bad += problems(key, e, lang, value)
    for b in bad[:80]: print(b)
    print(f"{n} keys, {len(LANGS)} languages, {len(bad)} problems")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["sync"]: sync()
    elif a[:1] == ["status"]: status()
    elif a[:1] == ["export"] and "--all" in a and len(a) == 4: export(a[2], a[3], everything=True)
    elif a[:1] == ["export"] and len(a) == 3: export(a[1], a[2])
    elif a[:1] == ["import"] and len(a) == 3: sys.exit(0 if merge(a[1], a[2]) else 1)
    elif a[:1] == ["validate"] and len(a) == 3: sys.exit(0 if merge(a[1], a[2], write=False) else 1)
    elif a[:1] == ["check"]: check()
    else: sys.exit(__doc__)
