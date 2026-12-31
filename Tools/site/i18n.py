"""hanxiao.io/omni in eight languages: a translated page is the English page with its words exchanged.

build.py makes each English page as before and hands it to `localize`, which reads the page into units, looks each
up in Tools/site/i18n/<lang>.json and writes the same page under /omni/<lang>/. Nothing of a page is written twice,
so a layout change, a new asset hash or a new benchmark row is in every language at once, and a sentence that
changed in English is a unit with no translation: the build names it and stops (`--draft` writes the English there).

A UNIT is what one translator's sentence is: the inner HTML of the smallest element that holds words and no block
of its own (a heading, a paragraph, a cell, a link's text), with its inline tags (<code>, <a>, <b>) left in, and
the attributes a reader meets (alt, aria-label, a description). The key is the English, so there are no ids to keep:

  "Open one and you are there: Preview on the page ..."      a paragraph
  "Type <code>type:image</code>, ... among your words."      inline tags stay, in any order
  "{1} runs on {2} Macs, ... as of {3}."                     <data> and <time> are numbered: what changes with the
                                                             data is not part of the key, and a date is written as
                                                             its language writes one

Never a unit: <pre>, <code>, <script>, <kbd>, anything under translate="no" (a demo's query is what the recording
shows being typed). Guides and films are English only; a translated page links to them and says so.
"""
import html, json, os, re
from html.parser import HTMLParser

HERE = os.path.dirname(os.path.abspath(__file__))
TABLES = os.path.join(HERE, "i18n")
# The folder under /omni/, the language tag (html lang, hreflang), its own name.
LANGS = [("zh-hans", "zh-Hans", "简体中文"), ("zh-hant", "zh-Hant", "繁體中文"), ("ja", "ja", "日本語"), ("ko", "ko", "한국어"),
         ("de", "de", "Deutsch"), ("fr", "fr", "Français"), ("es", "es", "Español")]
# The pages that exist in every language, as paths under /omni/. Every other page is English.
PAGES = ["", "help/", "benchmarks/"]

VOID = {"meta", "link", "img", "source", "br", "input", "hr", "track", "wbr", "path", "circle", "rect"}
INLINE = {"a", "b", "i", "em", "strong", "code", "span", "small", "kbd", "br", "data", "time", "sup", "sub", "svg", "img", "abbr", "wbr"}
NEVER = {"script", "style", "pre", "code", "svg", "kbd", "picture", "img", "br", "wbr", "path", "source", "template-off"}
HOLDER = {"data", "time"}          # numbered in a key: {1}, {2}
STAMPS = {"dl-ver", "dl-md5"}       # and what a release stamps into the page (Tools/site/stamp.sh)
ATTRS = {"alt", "aria-label", "title", "placeholder"}
META = {"description", "og:title", "og:description", "og:image:alt", "og:site_name", "twitter:title", "twitter:description"}
LETTER = re.compile(r"[^\W\d_]")
COMMENT = re.compile(r"<!--.*?-->|<![A-Za-z][^>]*>", re.S)
TAG = re.compile(r"</?[a-zA-Z][^>]*>")


class Node:
    def __init__(self, tag, attrs, start, inner):
        self.tag, self.attrs, self.start, self.inner, self.close, self.end, self.kids = tag, attrs, start, inner, inner, inner, []


class Tree(HTMLParser):
    """Elements with where they are in the source: a unit is cut out of the page and put back by position."""
    def __init__(self, text):
        super().__init__(convert_charrefs=False)
        self.text = text; self.lines = [0]
        for m in re.finditer("\n", text): self.lines.append(m.end())
        self.root = Node("", {}, 0, 0); self.stack = [self.root]
        self.feed(text); self.close()
        self.root.close = self.root.end = len(text)

    def at(self):
        line, col = self.getpos(); return self.lines[line - 1] + col

    def handle_starttag(self, tag, attrs):
        start = self.at(); n = Node(tag, dict(attrs), start, start + len(self.get_starttag_text()))
        self.stack[-1].kids.append(n)
        if tag in VOID or self.get_starttag_text().endswith("/>"): n.close = n.end = n.inner
        else: self.stack.append(n)

    def handle_startendtag(self, tag, attrs):
        start = self.at(); n = Node(tag, dict(attrs), start, start + len(self.get_starttag_text()))
        self.stack[-1].kids.append(n)

    def handle_endtag(self, tag):
        if tag in VOID: return
        for i in range(len(self.stack) - 1, 0, -1):
            if self.stack[i].tag == tag:
                at = self.at()
                for n in self.stack[i:]: n.close = at; n.end = at
                self.stack[i].end = self.text.index(">", at) + 1
                del self.stack[i:]
                return


def holder(n):
    return n.tag in HOLDER or n.attrs.get("class") in STAMPS


def never(n):
    if holder(n): return False
    return n.tag in NEVER or n.attrs.get("translate") == "no" or (n.tag not in VOID and n.close == n.inner)


def worded(tree, n):
    """Does this element hold words to translate?"""
    if never(n) or holder(n): return False
    return any(kind == "text" or worded(tree, item) for kind, item in pieces(tree, n) if kind != "gap")


def pieces(tree, n):
    """An element's content in order: ("text", (a, b)) for a run with letters, ("gap", (a, b)) for one without, ("el", node)."""
    out, at = [], n.inner
    for k in n.kids + [None]:
        b = k.start if k else n.close
        if b > at:
            raw = COMMENT.sub(lambda m: " " * len(m[0]), tree.text[at:b])
            out.append(("text" if LETTER.search(re.sub(r"&\w+;", " ", raw)) else "gap", (at, b)))
        if k: out.append(("el", k)); at = k.end
    return out


def spans(tree, n=None, out=None):
    """Every unit of the page as a source span (a, b), in order."""
    n = n or tree.root; out = [] if out is None else out
    if never(n) or holder(n): return out
    items = pieces(tree, n)
    if all(k[1].tag in INLINE for k in items if k[0] == "el"):
        has = [i for i, (kind, item) in enumerate(items) if kind == "text" or (kind == "el" and worded(tree, item))]
        if not has: return out
        first, last = items[has[0]], items[has[-1]]
        # Numbers that belong to the sentence stay with it: "{1} runs on {2} Macs".
        lo, hi = has[0], has[-1]
        held = lambda i: items[i][0] == "el" and holder(items[i][1])
        while lo > 0 and (items[lo - 1][0] == "gap" or held(lo - 1)): lo -= 1
        while hi < len(items) - 1 and (items[hi + 1][0] == "gap" or held(hi + 1)): hi += 1
        while lo < has[0] and not held(lo): lo += 1          # a number at an end belongs to the sentence; a dot or a dash does not
        while hi > has[-1] and not held(hi): hi -= 1
        if lo == hi and items[lo][0] == "el": return spans(tree, items[lo][1], out)     # one element holds it all: its inside is the unit
        a = items[lo][1][0] if items[lo][0] != "el" else items[lo][1].start
        b = items[hi][1][1] if items[hi][0] != "el" else items[hi][1].end
        raw = tree.text[a:b]; a += len(raw) - len(raw.lstrip()); b -= len(raw) - len(raw.rstrip())
        # THE SENTENCE'S OWN FULL STOP GOES WITH IT. A unit that ends in a date or a link left the stop behind it in
        # the page, and a translation then ended "...2026.." (the translator's and the page's), or in a Latin stop
        # after a Chinese sentence.
        if hi + 1 < len(items) and items[hi + 1][0] == "gap":
            stop = STOP.match(tree.text[items[hi + 1][1][0]:items[hi + 1][1][1]])
            if stop and b == items[hi + 1][1][0]: b += stop.end()
        out.append((a, b))
    else:
        for kind, item in items:
            if kind == "el": spans(tree, item, out)
            elif kind == "text":
                a, b = item; raw = tree.text[a:b]
                out.append((a + len(raw) - len(raw.lstrip()), b - (len(raw) - len(raw.rstrip()))))
    return out


STOP = re.compile(r"[.!?:;]+(?=\s|$)")

HOLD = re.compile(r'<(data|time)\b[^>]*>.*?</\1>|<(span|code) class="dl-(?:ver|md5)">[^<]*</\2>', re.S)

def keyed(raw):
    """A unit's key and what its {n} stand for."""
    held = []
    key = HOLD.sub(lambda m: held.append(m[0]) or "{%d}" % len(held), raw)
    return re.sub(r"\s+", " ", key), held


def attributes(tree):
    """Attribute units: (a, b) of the value inside the source, for alt, aria-label and the head's descriptions."""
    out = []
    def walk(n):
        if n.tag and not (n.tag in ("script", "style") or n.attrs.get("translate") == "no"):
            head = tree.text[n.start:n.inner]
            names = [k for k in n.attrs if (k in ATTRS and n.tag != "link") or k.startswith("data-t-")]
            if n.tag == "meta" and (n.attrs.get("name") in META or n.attrs.get("property") in META): names.append("content")
            for name in names:
                m = re.search(rf'\s{re.escape(name)}="([^"]*)"', head)
                if m and LETTER.search(m[1]): out.append((n.start + m.start(1), n.start + m.end(1)))
        for k in n.kids: walk(k)
    walk(tree.root)
    return out


def units(page):
    """[(a, b, key, held)] for every unit of a page, attributes included, in source order."""
    tree = Tree(page)
    out = []
    for a, b in spans(tree) + attributes(tree):
        key, held = keyed(page[a:b])
        if LETTER.search(TAG.sub("", key).replace("{", " ")): out.append((a, b, key, held))
    return sorted(out)


def table(code):
    path = os.path.join(TABLES, code + ".json")
    return json.load(open(path, encoding="utf-8")) if os.path.exists(path) else {}


def problems(key, text):
    """What is wrong with a translation of `key`: its tags and its {n} must be the key's."""
    out = []
    if sorted(TAG.findall(key)) != sorted(TAG.findall(text)): out.append(f"tags differ: {key!r} -> {text!r}")
    if sorted(re.findall(r"\{\d+\}", key)) != sorted(re.findall(r"\{\d+\}", text)): out.append(f"{{n}} differ: {key!r} -> {text!r}")
    if "<" in TAG.sub("", text) or not text.strip(): out.append(f"a stray < or nothing: {key!r} -> {text!r}")
    return out


MONTHS = {"de": "Januar Februar März April Mai Juni Juli August September Oktober November Dezember".split(),
          "fr": "janvier février mars avril mai juin juillet août septembre octobre novembre décembre".split(),
          "es": "enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre".split()}

def day(iso, tag):
    y, m, d = (int(x) for x in iso.split("-"))
    if tag in ("zh-Hans", "zh-Hant", "ja"): return f"{y}年{m}月{d}日"
    if tag == "ko": return f"{y}년 {m}월 {d}일"
    if tag == "de": return f"{d}. {MONTHS['de'][m - 1]} {y}"
    if tag == "fr": return f"{'1er' if d == 1 else d} {MONTHS['fr'][m - 1]} {y}"
    if tag == "es": return f"{d} de {MONTHS['es'][m - 1]} de {y}"
    raise ValueError(tag)


def number(text, tag):
    """An English number as the language writes it: 1,234.5 is 1.234,5 in German and Spanish, 1 234,5 in French."""
    if tag in ("de", "es"): return text.translate(str.maketrans(",.", ".,"))
    if tag == "fr": return text.replace(",", "\u202f").replace(".", ",")
    return text


NUMBER = re.compile(r"(?<![\w.])\d[\d,]*(?:\.\d+)?(?!\w)")

def written(el, tag):
    """A <time> or a <data> as the language writes it; a release's stamp as it is."""
    m = re.fullmatch(r"<(data|time)\b([^>]*)>(.*?)</\1>", el, flags=re.S)
    if not m: return el
    if m[1] == "time":
        iso = re.search(r'datetime="(\d{4}-\d\d-\d\d)"', m[2])
        return f"<time{m[2]}>{day(iso[1], tag) if iso else m[3]}</time>"
    return f"<data{m[2]}>{NUMBER.sub(lambda n: number(n[0], tag), m[3])}</data>"


def relink(page, path):
    """A translated page lies one folder deeper. A link to a page that exists in the language keeps its relative
    address (it leads to that language's page); every other relative address (assets, guides, films, the disk image)
    climbs one more."""
    depth = path.count("/")
    def one(m):
        name, value = m[1], m[2]
        if re.match(r"[a-z][a-z0-9+.-]*:|//|#|/", value) or not value: return m[0]
        ups = 0; rest = value
        while rest.startswith("../"): ups += 1; rest = rest[3:]
        if rest.startswith("./"): rest = rest[2:]
        base = path.split("/")[:-1]; base = base[:len(base) - ups] if ups <= len(base) else None
        target = None if base is None else "/".join(base + [rest.split("#")[0].split("?")[0]])
        if target is not None and (target in PAGES or target + "/" in PAGES): return m[0]
        # A guide or a film is English only: the link says so (the stylesheet writes EN after it).
        english = name == "href" and target is not None and re.match(r"(guides|films)/", target + "/")
        return f'{name}="../{value}"' + (' hreflang="en"' if english else "")
    page = re.sub(r'\b(href|src|data-film|data-vtt|poster)="([^"]*)"', one, page)
    return re.sub(r'\bsrcset="([^"]*)"', lambda m: 'srcset="' + ", ".join(("../" + s.strip()) if not re.match(r"[a-z]+:|/", s.strip()) else s.strip() for s in m[1].split(",")) + '"', page)


def localize(page, path, lang, url, missing):
    """The English page at `path` (under /omni/) in `lang` = (folder, tag, name). Units without a translation are
    added to `missing` and left in English."""
    code, tag, _ = lang; t = table(code); out = []; at = 0
    for a, b, key, held in units(page):
        text = t.get(key)
        if text is None or problems(key, text):
            missing.setdefault(key, set()).add(path or "home"); text = key
        text = re.sub(r"\{(\d+)\}", lambda m: held[int(m[1]) - 1], text)
        out.append(page[at:a]); out.append(text); at = b
    page = "".join(out) + page[at:]
    page = HOLD.sub(lambda m: written(m[0], tag), page)        # every date and number, in a sentence or alone in a cell
    page = structured(page, t, missing, path)
    page = relink(page, path)
    page = re.sub(r'<html lang="en"', f'<html lang="{tag}"', page, count=1)
    page = page.replace(f'<link rel="canonical" href="{url}{path}"', f'<link rel="canonical" href="{url}{code}/{path}"')
    page = page.replace(f'<meta property="og:url" content="{url}{path}"', f'<meta property="og:url" content="{url}{code}/{path}"')
    page = re.sub(r'\n\s*<link rel="alternate" type="text/(?:markdown|plain)"[^>]*>', "", page)       # the Markdown and llms.txt are English
    page = re.sub(r'\n\s*<meta name="twitter:(?:label|data)\d"[^>]*>', "", page)
    return page


def structured(page, t, missing, path):
    """The page's JSON-LD: its descriptions, its features and its questions with their answers, which are the page's
    own sentences without their tags. Changed in place, string by string, so what a release stamps stays findable."""
    bare = lambda s: re.sub(r"\s+", " ", html.unescape(TAG.sub("", s))).strip()
    plain = {bare(k): bare(v) for k, v in t.items()}
    def block(m):
        def one(s):
            english = json.loads(s[0])
            if english in plain: return json.dumps(plain[english], ensure_ascii=False).replace("</", "<\\/")
            if LETTER.search(english): missing.setdefault(english, set()).add((path or "home") + " (structured data)")
            return s[0]
        string = r'"(?:[^"\\]|\\.)*"'
        text = re.sub(rf'(?<="description": ){string}|(?<="text": ){string}|(?<="@type": "Question", "name": ){string}', one, m[2])
        text = re.sub(r'("featureList": \[)(.*?)(\])', lambda f: f[1] + re.sub(string, one, f[2]) + f[3], text, flags=re.S)
        # A crumb or a list entry that is one of the page's own headings follows it; a name that is not is left alone.
        text = re.sub(rf'(?<="name": ){string}', lambda s: json.dumps(plain[json.loads(s[0])], ensure_ascii=False) if json.loads(s[0]) in plain else s[0], text)
        return m[1] + text + m[3]
    return re.sub(r'(<script type="application/ld\+json"[^>]*>)(.*?)(</script>)', block, page, flags=re.S)


def structured_strings(page):
    """The JSON-LD strings `structured` translates that are no sentence of the page itself."""
    out = []
    string = r'"(?:[^"\\]|\\.)*"'
    for m in re.finditer(r'<script type="application/ld\+json"[^>]*>(.*?)</script>', page, flags=re.S):
        out += [json.loads(s) for s in re.findall(rf'(?:(?<="description": )|(?<="text": )|(?<="@type": "Question", "name": )){string}', m[1])]
        for f in re.finditer(r'"featureList": \[(.*?)\]', m[1], flags=re.S): out += [json.loads(s) for s in re.findall(string, f[1])]
    return [s for s in out if LETTER.search(s)]


def alternates(path, url):
    """The head's links between one page's languages."""
    rows = [("en", f"{url}{path}")] + [(tag, f"{url}{code}/{path}") for code, tag, _ in LANGS] + [("x-default", f"{url}{path}")]
    return "".join(f'\n  <link rel="alternate" hreflang="{tag}" href="{href}" />' for tag, href in rows)


GLOBE = '<svg viewBox="0 0 16 16" aria-hidden="true"><circle cx="8" cy="8" r="6.6"/><path d="M1.4 8h13.2M8 1.4c2.1 2 3.1 4.2 3.1 6.6S10.1 12.6 8 14.6C5.9 12.600 4.9 10.4 4.9 8S5.9 3.4 8 1.4z"/></svg>'

def switcher(up, path):
    """The header's language menu, as the English page at `path` has it (`up` leads to /omni/). `reaim` turns it for
    a translated page. A page that is English only leads to the other languages' home pages."""
    there = path if path in PAGES else ""
    items = ['<a href="./" lang="en" hreflang="en" aria-current="true" data-lang="en">English</a>'] + [
        f'<a href="{up}{code}/{there}" lang="{tag}" hreflang="{tag}" data-lang="{code}">{name}</a>' for code, tag, name in LANGS]
    return (f'<details class="lang" translate="no"><summary aria-label="Language" title="Language">{GLOBE}<span>English</span></summary>'
            f'<div class="lang-menu">{"".join(items)}</div></details>')


def reaim(page, lang, path):
    """The switcher on a translated page: its links were written for the English one."""
    code, tag, name = lang
    def menu(m):
        s = m[0]
        up = "../" * (path.count("/") + 1)
        s = re.sub(r'<a href="[^"]*" ([^>]*?)(?: aria-current="true")? data-lang="([\w-]+)">',
                   lambda a: f'<a href="{up}{"" if a[2] == "en" else a[2] + "/"}{path}" {a[1]}{" aria-current=" + chr(34) + "true" + chr(34) if a[2] == code else ""} data-lang="{a[2]}">', s)
        return s.replace("<span>English</span>", f"<span>{name}</span>")
    return re.sub(r'<details class="lang".*?</details>', menu, page, flags=re.S)
