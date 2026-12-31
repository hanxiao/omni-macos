#!/usr/bin/env python3
"""Fills in what hanxiao.io/omni derives from data, so every page reads whole without JavaScript.

  python3 Tools/site/build.py [--refresh]

  index.html      the questions (faq.json), the speed table (bench.json), and a content hash on every
                  asset's address, since Cloudflare keeps an asset for hours
  help/           every question in faq.json
  benchmarks/     every row of every Mac's benchmark
  guides/         a page for each file of Tools/site/guides, and the same text as Markdown beside it
  films/          a page for each film of films.json (Tools/video/series/publish.py writes it), with what is said in it
  index.md        the home page as Markdown, for agents
  SKILL.md        the skill of this repository (skills/), at an address of its own
  sitemap.xml     every page, with the day its words last changed (pages.json)
  <lang>/         index.html, help/ and benchmarks/ in each language of i18n.py: the English page with its words
                  exchanged from Tools/site/i18n/<lang>.json. Guides and films are English only

A sentence changed in English has no translation any more. The build says which, writes the English in its place,
and ends with status 1 (0 with --draft, which the deploys pass: a release never waits for a translation):

  python3 Tools/site/build.py --missing de out.json     what German lacks, with the pages it is on
  python3 Tools/site/build.py --merge de in.json        {"English": "Deutsch"} into Tools/site/i18n/de.json, each checked

Run it after editing index.html, faq.json or an asset. --refresh first takes the benchmark's table from the
collector (worker/), and says what is new in it. Anyone can send a run, so that is done by hand, and bench.json
is read and committed: a deploy publishes what is committed and asks the collector nothing.
"""
import hashlib, html, json, os, re, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import i18n
SITE = os.path.join(HERE, "..", "..", "site", "omni")
BENCH = os.path.join(HERE, "bench.json")
GUIDES = os.path.join(HERE, "guides")
PAGES = os.path.join(HERE, "pages.json")
FILMS = os.path.join(HERE, "films.json")
SKILL = os.path.join(HERE, "..", "..", "skills", "search-mac-files", "SKILL.md")
URL = "https://hanxiao.io/omni/"
HOME_QUESTIONS = ["Does anything leave my Mac?", "How is Omni different from Spotlight?", "Which Macs does Omni run on?",
                  "What does Omni download on first launch?", "How long does the first index take?",
                  "How do I connect Claude Code or another MCP client?", "What does Omni cost?", "How do I remove Omni?"]
esc = html.escape
read = lambda *p: open(os.path.join(SITE, *p), encoding="utf-8").read()

def write(text, *p):
    path = os.path.join(SITE, *p); os.makedirs(os.path.dirname(path), exist_ok=True)
    if not os.path.exists(path) or open(path, encoding="utf-8").read() != text:
        open(path, "w", encoding="utf-8").write(text); print("wrote", os.path.relpath(path, SITE))

def fill(page, name, text):
    out, n = re.subn(rf"(<!-- build:{name} -->).*?(<!-- /build:{name} -->)", lambda m: m[1] + text + m[2], page, flags=re.S)
    assert n == 1, f"marker {name} found {n} times"
    return out

def digest(*paths):
    h = hashlib.sha256()
    for p in paths: h.update(open(p, "rb").read())
    return h.hexdigest()[:8]

def hashed(page, prefix=""):
    """`assets/x` gets `?v=<hash of x>`; the script gets one that also covers the clips it loads itself."""
    clips = os.path.join(SITE, "assets", "clips")
    def one(m):
        f = os.path.join(SITE, m[2])
        assert os.path.exists(f), f"no such asset: {m[2]}"
        files = [f] + (sorted(os.path.join(clips, c) for c in os.listdir(clips)) if m[2].endswith("site.js") else [])
        return f"{m[1]}{m[2]}?v={digest(*files)}"
    return re.sub(rf"((?:src|href|srcset|data-film|data-vtt)=\"{re.escape(prefix)}|content=\"{re.escape(URL)})(assets/[\w./-]+)(?:\?v=\w+)?", one, page)

# ------------------------------------------------------------------ the data
def refresh():
    try:
        r = urllib.request.Request(URL + "profiling", headers={"User-Agent": "Mozilla/5.0 (omni site build)"})
        d = json.load(urllib.request.urlopen(r, timeout=30))
        b = d["bench"]
        # A run on a copy of the weights that has no name says `unknown`, and is in nobody's column. Nano first, then Small.
        b["machines"] = sorted((m for m in b["machines"] if m["model"] in SIZES), key=lambda m: m["model"] != "nano")
        b["runs"] = sum(m["runs"] for m in b["machines"])
        if b["machines"]:
            had = {(m["chip"], m["model"]): m["runs"] for m in json.load(open(BENCH))["bench"]["machines"]}
            for m in b["machines"]:
                if had.get((m["chip"], m["model"])) != m["runs"]: print(f'to read: {m["chip"]}, {m["model"]}, {m["runs"]} runs (had {had.get((m["chip"], m["model"]), 0)})')
            json.dump({"updatedAt": d["updatedAt"], "bench": b}, open(BENCH, "w"), indent=0, sort_keys=True); print("benchmark refreshed")
    except Exception as e:
        print("benchmark not refreshed:", e)

SIZES = {"nano": "Nano", "small": "Small"}
chip = lambda m: re.sub(r"^Apple ", "", m["chip"])
gb = lambda m: f"{m['memoryBytes'] / 2**30:.0f} GB"
size = lambda m: SIZES[m["model"]]
macs = lambda b: len({(m["chip"], m["memoryBytes"]) for m in b["machines"]})   # one that ran both sizes is one Mac
ver = lambda v: [int(x) for x in v.split(".")]

def cell(m, key, field="p50"):
    c = m["cells"].get(key) or {}
    return c.get("value", c.get(field))

def ms(v): return "–" if v is None else f"{v:.0f} ms" if v >= 9.95 else f"{v:.1f} ms"

def photos(m): return cell(m, "Indexing/Image indexing")

def speeds(b):
    rows = [(photos(m), m) for m in b["machines"] if photos(m)]
    rows.sort(key=lambda r: (r[1]["model"] != "nano", -r[0]))
    vs = sorted({v for m in b["machines"] for v in m["appVersions"]}, key=ver)
    span = f"v{vs[0]}" if len(vs) == 1 else f"v{vs[0]} to v{vs[-1]}"
    return rows, span

def speed_html(b):
    rows, span = speeds(b); top = max(r for r, _ in rows)
    # <data> around what the benchmark's table decides: a translation keeps its place and not its value (i18n.py).
    held = lambda v: "–" if v is None else f"<data>{ms(v)[:-3]}</data> ms"
    body = "".join(
        f'<tr><th scope="row" translate="no">{esc(chip(m))} <small>{gb(m)}, {size(m)}</small></th>'
        f'<td class="meter"><span><i style="--w:{100 * r / top:.0f}%;--n:{i}"></i>{r:.0f}</span></td>'
        f'<td>{held(cell(m, "Queries/Text query"))}</td><td class="opt">{held(cell(m, "Queries/Image query"))}</td>'
        f'<td class="opt">{held(cell(m, "Indexing/Save one edit"))}</td></tr>' for i, (r, m) in enumerate(rows))
    span = " to ".join(f"<data>{v}</data>" for v in span.split(" to "))
    return (f'<p class="intro">The same benchmark on <data>{macs(b)}</data> Macs, on an index of 946,568 passages. '
            f'Nano is the model Omni installs; Small finds more and takes longer.</p>'
            '<table class="speed"><thead><tr><th scope="col">Mac</th><th scope="col" class="meter">Photos indexed a second</th>'
            '<th scope="col">Search with words</th><th scope="col" class="opt">Search with a picture</th><th scope="col" class="opt">Index one saved edit</th></tr></thead>'
            f'<tbody>{body}</tbody></table><p class="fine">Omni {span}. <a href="benchmarks/">All results</a></p>')

def answer(a): return re.sub(r"(https?://[^\s)]+[^\s).,])", r"<code>\1</code>", esc(a, quote=False))

# ------------------------------------------------------------------ the pages
def menu(up):
    """The title bar's, the same on every page. What it leaves out is in the footer."""
    return f'<a href="{up}films/">Films</a><a href="{up}guides/">Guides</a><a href="{up}help/">Help</a><a href="https://github.com/hanxiao/omni-macos">GitHub</a>'

def subpage(title, description, path, body, h1=None, ld=None, md=None, kind="", image="assets/og-image.jpg", size=(2400, 1260), script=""):
    up = "../" * (path.count("/") + 1)
    ld = [{"@type": "BreadcrumbList", "itemListElement": [
        {"@type": "ListItem", "position": n + 1, "name": name, "item": URL + at} for n, (name, at) in enumerate(
            [("Omni", "")] + ([("Guides", "guides/")] if path.startswith("guides/") else [("Films", "films/")] if path.startswith("films/") else []) + [(h1 or title, path + "/")])]}] + (ld or [])
    data = json.dumps({"@context": "https://schema.org", "@graph": ld}, ensure_ascii=False).replace("</", "<\\/")
    alternate = f'\n  <link rel="alternate" type="text/markdown" href="{URL}{md}" title="This page as Markdown" />' if md else ""
    if path + "/" in i18n.PAGES: alternate += i18n.alternates(path + "/", URL)
    title, description = esc(title), esc(description)
    return f'''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <title>{title}</title>
  <meta name="description" content="{description}" />
  <link rel="canonical" href="{URL}{path}/" />{alternate}
  <meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="#111113" media="(prefers-color-scheme: dark)" />
  <meta property="og:type" content="{'article' if kind == 'guide' else 'website'}" />
  <meta property="og:site_name" content="Omni" />
  <meta property="og:title" content="{title}" />
  <meta property="og:description" content="{description}" />
  <meta property="og:url" content="{URL}{path}/" />
  <meta property="og:image" content="{URL}{image}" />
  <meta property="og:image:width" content="{size[0]}" />
  <meta property="og:image:height" content="{size[1]}" />
  <meta name="twitter:card" content="summary_large_image" />
  <link rel="icon" type="image/png" href="{up}assets/favicon.png" />
  <link rel="apple-touch-icon" href="{up}assets/apple-touch-icon.png" />
  <link rel="stylesheet" href="{up}assets/site.css" />
  <script type="application/ld+json">{data}</script>
</head>
<body>
  <header class="bar" id="bar"><div class="wrap">
    <a class="brand" href="{up}"><img src="{up}assets/mole-mark.webp" alt="" width="30" height="28" />Omni</a>
    <nav aria-label="Pages">{menu(up)}</nav>
    {i18n.switcher(up, path + "/")}
    <a class="btn go small" href="{up}#download">Download</a>
  </div></header>
  <main class="wrap doc{' ' + kind if kind else ''}">
{body}
  </main>
  <footer class="wrap foot"><a href="{up}">Overview</a><a href="{up}films/">Films</a><a href="{up}guides/">Guides</a><a href="{up}help/">Help</a><a href="{up}benchmarks/">Benchmarks</a><a href="{up}llms.txt">For agents</a><a href="https://github.com/hanxiao/omni-macos">Source on GitHub</a></footer>
  <script src="{up}assets/site.js" defer></script>
</body>
</html>
'''

slug = lambda t: re.sub(r"[^a-z0-9]+", "-", t.lower()).strip("-")

def help_page(faq):
    toc = "".join(f'<li><a href="#{slug(c["title"])}">{esc(c["title"])}</a></li>' for c in faq["categories"])
    def one(i):
        k = f' <kbd>{esc(i["shortcut"])}</kbd>' if i.get("shortcut") else ""
        return f'<article id="{slug(i["q"])}"><h3>{esc(i["q"], quote=False)}{k}</h3><p>{answer(i["a"])}</p></article>\n'
    topics = "".join(f'<section class="topic" id="{slug(c["title"])}"><h2>{esc(c["title"])}</h2>\n{"".join(map(one, c["items"]))}</section>\n' for c in faq["categories"])
    return subpage("Omni help: search, filters, indexing, Linked Macs, agents", "How to search, filter, index, link Macs, transcribe scans and connect agents with Omni, the Mac app that finds files by meaning.",
                   "help", f'<h1>Help</h1>\n<p class="intro">Step by step: <a href="../guides/">guides</a> to finding photos, scenes, scans and screenshots, and to connecting agents.</p>\n<div class="cols"><ul class="toc">{toc}</ul><div>{topics}</div></div>', h1="Help")

# ------------------------------------------------------------------ the guides
def inline(t, up):
    """`code`, **bold** and [links](address) of a guide; an address on this site becomes a relative one."""
    code = []
    t = re.sub(r"`([^`]+)`", lambda m: code.append(m[1]) or f"\0{len(code) - 1}\0", t)
    t = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", esc(t, quote=False))
    t = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", lambda m: f'<a href="{(up + m[2][len(URL):]) if m[2].startswith(URL) else m[2]}">{m[1]}</a>', t)
    return re.sub(r"\0(\d+)\0", lambda m: f"<code>{esc(code[int(m[1])], quote=False)}</code>", t)

def plain(t): return re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", t.replace("**", "").replace("`", ""))

def photo_rows(b):
    """Ten thousand photos on each Mac of the benchmark that runs Nano, fastest first."""
    rows = [(1000 / photos(m), m) for m in b["machines"] if m["model"] == "nano" and photos(m)]
    return ["| Mac | Photos a second | 10,000 photos |", "| --- | --- | --- |"] + [
        f"| {chip(m)}, {gb(m)} | {1000 / v:.0f} | {v / 6:.0f} minutes |" for v, m in sorted(rows, key=lambda r: r[0])]

def guides(b):
    out = []
    for f in sorted(os.listdir(GUIDES)):
        if not f.endswith(".md"): continue
        head, body = open(os.path.join(GUIDES, f), encoding="utf-8").read().split("\n\n", 1)
        g = dict(l.split(": ", 1) for l in head.splitlines())
        g["slug"], g["text"] = f[:-3], body.replace("{{photos}}", "\n".join(photo_rows(b))).strip()
        assert len(g["description"]) <= 200, f
        out.append(g)
    order = ["spotlight-cannot-find-file", "spotlight-alternatives-mac", "raycast-file-search-mac", "local-ai-file-search-mac", "find-photos-by-description-mac", "search-inside-videos-mac", "search-scanned-pdfs-mac",
             "search-screenshots-mac", "rewind-alternative-mac", "search-mac-files-from-claude-codex-cursor", "mcp-server-local-files-mac",
             "local-rag-mac", "search-files-on-another-mac"]
    return sorted(out, key=lambda g: order.index(g["slug"]))

def guide_body(g, up):
    """The guide's Markdown as HTML: what it uses and nothing else. Also its steps and its first picture."""
    out, steps, shot, block = [], [], None, None
    for block in re.split(r"\n\n(?=\S)", re.sub(r"```\n(.*?)\n```", lambda m: "```\n" + m[1].replace("\n\n", "\n") + "\n```", g["text"], flags=re.S)):
        lines = block.splitlines()
        if block.startswith("## "):
            t = block[3:].replace(" {steps}", ""); out.append(f'<h2 id="{slug(t)}">{esc(t, quote=False)}</h2>')
        elif block.startswith("!["):
            # On a phone the window is cut to its results; `name:100` says from where, in percent (its left edge is the sidebar).
            name, at, caption = re.fullmatch(r"!\[([\w-]+)(?::(\d+))?\]\((.*)\)", block).groups()
            shot = shot or name; a = f"{up}assets/clips/{name}"
            out.append(f'<figure><picture><source media="(prefers-color-scheme: dark)" srcset="{a}-dark.webp"><img src="{a}-light.webp" width="2240" height="1400" loading="{"eager" if shot == name else "lazy"}" style="--at:{at or 48}%" alt="{esc(caption)}"></picture><figcaption>{inline(caption, up)}</figcaption></figure>')
        elif block.startswith("```"):
            code = esc("\n".join(lines[1:-1]), quote=False)
            out.append(f'<div class="cmd code"><code>{code}</code><button data-copy>Copy</button></div>')
        elif block.startswith("|"):
            rows = [[c.strip() for c in l.strip("|").split("|")] for l in lines]
            tight = all(len(plain(c)) <= 18 for r in rows for c in r)
            out.append(f'<table class="rows{" tight" if tight else ""}"><thead><tr>' + "".join(f'<th scope="col">{inline(c, up)}</th>' for c in rows[0]) + "</tr></thead><tbody>" + "".join(
                f'<tr><th scope="row">{inline(r[0], up)}</th>' + "".join(f'<td data-is="{esc(plain(h))}">{inline(c, up)}</td>' for h, c in zip(rows[0][1:], r[1:])) + "</tr>" for r in rows[2:]) + "</tbody></table>")
        elif block.startswith("- "):
            out.append("<ul>" + "".join(f"<li>{inline(l[2:], up)}</li>" for l in lines) + "</ul>")
        elif re.match(r"1\. ", block):
            items = [re.sub(r"^\d+\. ", "", l) for l in lines]
            if "{steps}" in g["text"] and out and out[-1].startswith("<h2") and re.search(r"## [^\n]*\{steps\}\n\n" + re.escape(block), g["text"]): steps = items
            out.append("<ol>" + "".join(f"<li>{inline(i, up)}</li>" for i in items) + "</ol>")
        else:
            out.append(f'<p{"" if out else " class=" + chr(34) + "intro" + chr(34)}>{inline(" ".join(lines), up)}</p>')
    toc = "".join(f'<li><a href="#{i}">{t}</a></li>' for i, t in re.findall(r'<h2 id="([^"]+)">(.*?)</h2>', "\n".join(out)))
    return out[0], "\n".join(out[1:]), toc, steps, shot

day = lambda d: time.strftime("%B %-d, %Y", time.strptime(d, "%Y-%m-%d"))

def guide_page(g, every, changed, films):
    up, path = "../../", f"guides/{g['slug']}"
    intro, body, toc, steps, shot = guide_body(g, up)
    article = {"@type": "TechArticle", "headline": g["h1"], "description": g["description"], "url": f"{URL}{path}/", "mainEntityOfPage": f"{URL}{path}/",
               "datePublished": g["date"], "dateModified": changed, "inLanguage": "en", "image": f"{URL}assets/clips/{shot}-light.webp" if shot else f"{URL}assets/og-image.jpg",
               "author": {"@type": "Person", "name": "Han Xiao", "url": "https://hanxiao.io/"},
               "about": {"@type": "SoftwareApplication", "@id": URL + "#app", "name": "Omni", "operatingSystem": "macOS 14 or later", "applicationCategory": "UtilitiesApplication", "url": URL}}
    ld = [article]
    if steps:
        ld.append({"@type": "HowTo", "name": g["h1"], "description": g["description"], "tool": {"@type": "HowToTool", "name": "Omni"},
                   "step": [{"@type": "HowToStep", "position": n + 1, "text": plain(t)} for n, t in enumerate(steps)]})
    f = next((f for f in films if f["guide"] == g["slug"]), None); film = f'<h2 id="film">The film</h2><div class="film-box">{film_player(f, up)}<p>{esc(f["line"], quote=False)}</p></div>' if f else ""
    if f: ld.append(film_ld(f))
    more = "".join(f'<li><a href="../{o["slug"]}/">{esc(o["h1"], quote=False)}</a> {esc(o["short"], quote=False)}</li>' for o in every if o is not g)
    return subpage(g["title"], g["description"], path, f'''<p class="crumbs"><a href="{up}">Omni</a> <span aria-hidden="true">/</span> <a href="../">Guides</a></p>
<h1>{esc(g["h1"], quote=False)}</h1>
{intro}
<div class="cols"><ul class="toc">{toc}</ul><div class="text">
{body}
{film}
<p class="fine">Last changed {day(changed)}. Something wrong here? <a href="https://github.com/hanxiao/omni-macos/issues">Tell us</a>.</p>
<nav class="others" aria-label="Other guides"><h2>Other guides</h2><ul>{more}</ul></nav>
</div></div>''', h1=g["h1"], ld=ld, md=f"{path}.md", kind="guide")

def guide_index(every):
    items = "".join(f'<li><a href="{g["slug"]}/">{esc(g["h1"], quote=False)}</a> {esc(g["short"], quote=False)}</li>' for g in every)
    ld = [{"@type": "ItemList", "itemListElement": [{"@type": "ListItem", "position": n + 1, "name": g["h1"], "url": f"{URL}guides/{g['slug']}/"} for n, g in enumerate(every)]}]
    return subpage("Guides: finding files on a Mac by what is in them", "How to find photos, video scenes, scans, screenshots and documents on a Mac by describing them, and how to let agents search them. What macOS does, and what Omni adds.", "guides",
                   f'''<h1>Guides</h1>
<p class="intro">How to find something on a Mac when its name does not help: what macOS does, what Omni adds, and what either gets wrong.</p>
<ul class="list">{items}</ul>''', h1="Guides", ld=ld, kind="guide")

def guide_markdown(g, changed):
    t = re.sub(r"!\[([\w-]+)(?::\d+)?\]\((.*)\)", lambda m: f"![{m[2]}]({URL}assets/clips/{m[1]}-light.webp)", g["text"].replace(" {steps}", ""))
    return f"# {g['h1']}\n\n{t}\n\nLast changed {changed}. {URL}guides/{g['slug']}/\n"

def lastmod(pages):
    """The day each page's words last changed. Kept in pages.json by their hash, because an asset's hash or a benchmark
    refreshed at every deploy is no change a reader would notice."""
    seen = json.load(open(PAGES)) if os.path.exists(PAGES) else {}
    out = {}
    for path, text in pages.items():
        h = hashlib.sha256(re.sub(r"\s+", " ", text).encode()).hexdigest()[:12]
        out[path] = seen[path] if seen.get(path, {}).get("hash") == h else {"hash": h, "day": time.strftime("%Y-%m-%d")}
    if out != seen: json.dump(out, open(PAGES, "w"), indent=1, sort_keys=True); open(PAGES, "a").write("\n"); print("wrote pages.json")
    return {p: v["day"] for p, v in out.items()}

def bench_page(b, updated):
    ms_ = b["machines"]
    def num(v):
        if not isinstance(v, (int, float)): return "–"
        a = abs(v); return f"{v:,.0f}" if a >= 100 else f"{v:.1f}" if a >= 10 else f"{v:.2f}"
    head = "".join(f'<th scope="col"><span translate="no">{esc(chip(m))}</span><small translate="no">{m.get("releaseYear") or ""} · {gb(m)}</small>'
                   f'<small><span translate="no">{size(m)} ·</span> <data>{m["runs"]}</data> run{"s" if m["runs"] != 1 else ""}</small></th>' for m in ms_)
    held = lambda v: f"<data>{v}</data>" if v != "–" else v
    body, group = "", None
    for r in b["rows"]:
        key, load = r["g"] + "/" + r["t"], r["g"] == "Search under load"
        if r["kind"] == "conditions": continue
        if r["g"] != group: group = r["g"]; body += f'<tr class="grp"><th scope="colgroup" colspan="{len(ms_) + 1}">{esc(group)}</th></tr>'
        tds = ""
        for m in ms_:
            c = m["cells"].get(key)
            tds += "<td>–</td>" if not c else f'<td>{held(num(cell(m, key)))}{" / " + held(num(c.get("max"))) if load else ""}</td>'
        body += f'<tr><th scope="row">{esc(r["t"])}<span class="u">{"ms, median / worst" if load else esc(r["u"])}</span></th>{tds}</tr>'
    day = time.strftime('<time datetime="%Y-%m-%d">%B %-d, %Y</time>', time.gmtime(updated / 1000))
    chips = sorted(int(re.search(r"M(\d+)", m["chip"])[1]) for m in ms_); chips = f"M{chips[0]} to M{chips[-1]}"
    return subpage(f"Omni benchmarks on Macs from {chips}", f"Indexing speed, search latency, memory, search under load and the Neural Engine of Omni on Macs from {chips}, measured on the same generated data.", "benchmarks",
                   f'''<h1>Benchmarks</h1>
<p class="intro"><data>{b["runs"]}</data> runs on <data>{macs(b)}</data> Macs, with the same generated data on each: text, images, audio, video and an index of 946,568 passages. Values are medians over a Mac's runs, as of {day}.</p>
<div class="sheet" tabindex="0" role="region" aria-label="Benchmark results"><table><thead><tr><th scope="col">Task</th>{head}</tr></thead><tbody>{body}</tbody></table></div>
<p class="fine">Search under load: during a bulk change a search starts every 50 ms, and in the first two rows each comes 180 ms after a keystroke. Energy is what the whole Mac draws, less what it draws at rest. Mechanisms: the same work with one part of Omni's design on and off; a one-bit scan speedup below 1 means the exact scan is faster at that size. The runs share the Mac with whatever else is open on it.</p>
<p class="after">To add yours, run <code>omni benchmark --share</code> in Terminal; Settings &gt; Serving &gt; Install puts <code>omni</code> on your PATH. It takes 15 to 30 minutes on most Macs, and search and indexing wait until it is done. A shared run is looked at before it is added here.</p>''')

def markdown(home, faq, b, films):
    """The home page's own words, tables included, then every question."""
    text = lambda s: re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", "", re.sub(r"</?code>", "`", re.sub(r'<span class="in-en">.*?</span>', "", s))))).strip()
    grab = lambda pat, s: [text(x) for x in re.findall(pat, s, flags=re.S)]
    sec = lambda i: re.search(rf'<section class="sec" id="{i}".*?</section>', home, flags=re.S)[0]
    def table(s):
        rows = [grab(r"<t[hd][^>]*>(.*?)</t[hd]>", r) for r in re.findall(r"<tr>(.*?)</tr>", s, flags=re.S)]
        return "\n".join(["| " + " | ".join(rows[0]) + " |", "|" + " --- |" * len(rows[0])] + ["| " + " | ".join(r) + " |" for r in rows[1:]])
    title = lambda s: grab(r"<h2[^>]*>(.*?)</h2>", s)[0]
    intro = lambda s: (grab(r'<p class="intro">(.*?)</p>', s) or [""])[0]
    v = re.search(r'class="dl-ver">(v[\d.]+)<', home)[1]
    claim = grab(r"<h1[^>]*>(.*?)</h1>", home)[0].rstrip(".")
    out = ["# Omni: " + claim[0].lower() + claim[1:], text(re.search(r'<p class="lede">(.*?)</p>', home, flags=re.S)[1]),
           f"Free and open source. {v}, for Apple silicon and macOS 14 or later. Download: {URL}Omni-{v[1:]}.dmg. Source: https://github.com/hanxiao/omni-macos"]
    s = sec("places"); out += [f"## {title(s)}", intro(s), table(s)]
    s = sec("features"); out += [f"## {title(s)}", "\n".join(f"- {h}: {p}" for h, p in zip(grab(r"<h3>(.*?)</h3>", s), grab(r"<h3>.*?</h3><p>(.*?)</p>", s))),
                                 "\n".join(f"- {h}: {p}" for h, p in zip(grab(r"<dt>(.*?)</dt>", s), grab(r"<dd>(.*?)</dd>", s)))]
    s = sec("films"); out += [f"## {title(s)}", intro(s), "\n".join(f"- [{f['h']}]({URL}films/{f['slug']}/) ({mmss(round(f['length']))}): {f['line']} {f['description']}" for f in films)]
    s = sec("agents"); out += [f"## {title(s)}", intro(s), "\n".join(f"- {h}: `{c}`" for h, c in zip(grab(r"<dt>(.*?)</dt>", s), grab(r'<dd class="cmd"><code>(.*?)</code>', s))), grab(r'<p class="fine[^"]*">(.*?)</p>', s)[0],
                                 "\n".join(f"- {h}: {p}" for h, p in zip(grab(r"<dt>(<code>.*?</code>)</dt>", s), grab(r"<dt><code>.*?</code></dt><dd>(.*?)</dd>", s)))]
    s = sec("privacy"); out += [f"## {title(s)}", intro(s), table(s)]
    rows, span = speeds(b)
    out += ["## Speed", f"The same benchmark on {macs(b)} Macs, on an index of 946,568 passages, Omni {span}.",
            "\n".join(["| Mac | Memory | Model | Photos indexed a second | Search with words | Search with a picture | Index one saved edit |", "|" + " --- |" * 7]
                      + [f'| {chip(m)} | {gb(m)} | {size(m)} | {r:.0f} | {ms(cell(m, "Queries/Text query"))} | {ms(cell(m, "Queries/Image query"))} | {ms(cell(m, "Indexing/Save one edit"))} |' for r, m in rows])]
    out += ["## Questions"]
    for c in faq["categories"]:
        out += [f"### {c['title']}"] + [f"**{i['q']}** {i['a']}" for i in c["items"]]
    return "\n\n".join(o for o in out if o) + "\n"

# ------------------------------------------------------------------ the films
mmss = lambda t: f"{int(t) // 60}:{int(t) % 60:02d}"
iso = lambda t: f"PT{int(round(t)) // 60}M{int(round(t)) % 60}S"
def said(t):
    """A length as it is read aloud: "48 seconds", "1 minute", "1 minute 1 second" (it said "1 minute 1 seconds")."""
    def some(n, word): return f"{n} {word}{'' if n == 1 else 's'}"
    minutes, seconds = divmod(int(round(t)), 60)
    return " ".join(([some(minutes, "minute")] if minutes else []) + ([some(seconds, "second")] if seconds or not minutes else []))
PLAY = '<svg viewBox="0 0 12 12" aria-hidden="true"><path d="M2 .5v11l9-5.5z"/></svg>'

def film_player(f, up, eager=False, link=True):
    """The film's first frame, which plays in its place. Without a script, and on a phone, it leads to the film's own page."""
    a = f"{up}assets/films/{f['slug']}"; href = f"{up}films/{f['slug']}/" if link else f"{a}.mp4"
    return (f'<a class="film" href="{href}" data-film="{a}.mp4" data-vtt="{a}.vtt" aria-label="Play the film: {esc(f["h"])}, {said(f["length"])}"><img src="{a}.webp" width="1280" height="720" '
            f'{"fetchpriority=" + chr(34) + "high" + chr(34) if eager else "loading=" + chr(34) + "lazy" + chr(34)} alt="{esc(f["h"])}: a cut-paper scene with the mole from Omni\'s icon" /><span class="cue">{PLAY}{mmss(round(f["length"]))}</span></a>')

def film_card(f, up, lead=False):
    return f'<div class="film-box{" lead" if lead else ""}">{film_player(f, up)}<div><h3><a href="{up}films/{f["slug"]}/">{esc(f["h"], quote=False)}</a></h3><p>{esc(f["line"], quote=False)}</p></div></div>'

def film_ld(f):
    v = {"@type": "VideoObject", "@id": f"{URL}films/{f['slug']}/#video", "name": f["title"], "description": f["description"], "thumbnailUrl": [f"{URL}assets/films/{f['slug']}.jpg"], "uploadDate": f["date"] + "T12:00:00-08:00",
         "duration": iso(f["length"]), "contentUrl": f"{URL}assets/films/{f['slug']}.mp4", "inLanguage": "en", "transcript": " ".join(l["text"] for l in f["lines"]), "isFamilyFriendly": True,
         "publisher": {"@type": "Person", "name": "Han Xiao", "url": "https://hanxiao.io/"}, "about": {"@id": URL + "#app"},
         "hasPart": [{"@type": "Clip", "name": t, "startOffset": int(a), "endOffset": int(b), "url": f"{URL}films/{f['slug']}/#t={int(a)}"} for (a, t), (b, _) in zip(f["chapters"], f["chapters"][1:] + [[f["length"], ""]])]}
    if f["youtube"]: v["embedUrl"] = f"https://www.youtube.com/embed/{f['youtube']}"; v["sameAs"] = f"https://www.youtube.com/watch?v={f['youtube']}"
    return v

def film_page(f, every, gs):
    up = "../../"; body = ""
    for l in f["lines"]:
        h = next((t for a, t in f["chapters"] if abs(a - max(0, l["t"] - 0.3)) < 0.35 or (a == 0 and l is f["lines"][0])), None)
        body += (f'<h3>{esc(h, quote=False)}</h3>' if h else "") + f'<p><a class="at" href="#t={int(l["t"])}" data-at="{l["t"]}">{mmss(l["t"])}</a>{esc(l["text"], quote=False)}</p>'
    g = next((g for g in gs if g["slug"] == f["guide"]), None); links = [f'<li><a href="{up}guides/{g["slug"]}/">{esc(g["h1"], quote=False)}</a> {esc(g["short"], quote=False)}</li>'] if g else []
    links += ['<li><a href="https://arxiv.org/abs/2608.05543">The paper</a> The design and the measurements: omni-macos, NeurIPS 2026 Workshop on On-Device Intelligence.</li>']
    if f["youtube"]: links.append(f'<li><a href="https://www.youtube.com/watch?v={f["youtube"]}">This film on YouTube</a> With chapters and captions.</li>')
    text = "".join(f"<p>{esc(t, quote=False)}</p>" if not re.match(r"(MCP|Command line): ", t) else f'<div class="cmd code"><code>{esc(t.split(": ", 1)[1], quote=False)}</code><button data-copy>Copy</button></div>' for t in f["text"])
    others = "".join(film_card(o, up) for o in every if o is not f)
    return subpage(f["title"], f["description"], f"films/{f['slug']}", f'''<p class="crumbs"><a href="{up}">Omni</a> <span aria-hidden="true">/</span> <a href="../">Films</a></p>
<h1>{esc(f["h"], quote=False)}</h1>
<p class="intro">{esc(f["line"], quote=False)}</p>
<div class="film-box watch">{film_player(f, up, eager=True, link=False)}</div>
<div class="told"><div class="text">{text}</div>
<div class="text script"><h2>What the film says</h2>{body}</div></div>
<nav class="others" aria-label="Read more"><h2>Read more</h2><ul>{"".join(links)}</ul></nav>
<section class="others" aria-label="Other films"><h2>Other films</h2><div class="films nine">{others}</div></section>''', h1=f["h"], ld=[film_ld(f)], kind="film-page", image=f"assets/films/{f['slug']}.jpg", size=(1280, 720))

def film_index(data):
    every = data["films"]; ld = [{"@type": "ItemList", "itemListElement": [{"@type": "ListItem", "position": n + 1, "name": f["h"], "url": f"{URL}films/{f['slug']}/"} for n, f in enumerate(every)]}]
    more = f' Also on <a href="https://www.youtube.com/playlist?list={data["playlist"]}">YouTube</a>.' if data["playlist"] else ""
    old = "".join(f'<li><a href="../assets/{n}.mp4">{t}</a> {d}</li>' for n, t, d in [("omni-intro", "The launch film", "What Omni does and how it works, in 2 minutes 25 seconds."), ("omni-linked-macs", "Linked Macs, the first film", "Two Macs and a six-digit code, in 1 minute 17 seconds.")])
    return subpage("Films: what Omni does, and why it works", "Ten one-minute films about Omni for Mac: search inside videos, an index without a vector database, scans into Markdown, search for agents, linked Macs and more.", "films",
                   f'''<h1>Films</h1>
<p class="intro">Ten films of about a minute. Each shows one thing Omni does, in the app, and explains the design behind it.{more}</p>
<div class="films">{film_card(every[0], "../", lead=True)}</div><div class="films nine">{"".join(film_card(f, "../") for f in every[1:])}</div>
<nav class="others" aria-label="Earlier films"><h2>Earlier films</h2><ul>{old}</ul></nav>''', h1="Films", ld=ld)

def main():
    if "--refresh" in sys.argv: refresh()
    data = json.load(open(BENCH)); b = data["bench"]; faq = json.loads(read("faq.json"))
    every = {i["q"]: i["a"] for c in faq["categories"] for i in c["items"]}
    home = read("index.html")
    home = fill(home, "menu", menu(""))
    home = fill(home, "lang", i18n.switcher("", ""))
    home = fill(home, "alt", i18n.alternates("", URL))
    home = fill(home, "speed", speed_html(b))
    home = fill(home, "faq", "".join(f"<details><summary>{esc(q, quote=False)}</summary><div class=\"a\">{answer(every[q])}</div></details>" for q in HOME_QUESTIONS))
    home = fill(home, "more-faq", f'<p class="after"><a href="help/">All <data>{len(every)}</data> questions and answers</a>, and <a href="guides/">guides</a> to finding photos, scenes, scans and screenshots.</p>')
    ld = {"@context": "https://schema.org", "@type": "FAQPage", "mainEntity": [{"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": every[q]}} for q in HOME_QUESTIONS]}
    home = re.sub(r'(<script type="application/ld\+json" id="faq-ld">).*?(</script>)', lambda m: m[1] + json.dumps(ld, ensure_ascii=False).replace("</", "<\\/") + m[2], home, flags=re.S)
    reel = json.load(open(FILMS)); films = reel["films"]
    home = fill(home, "films", film_card(films[0], "", lead=True) + '</div><div class="films nine">' + "".join(film_card(f, "") for f in films[1:]))
    home = hashed(home)
    # The pages that exist in every language, as their English is: a translated one is made of it (i18n.py).
    english = {"": home, "help/": hashed(help_page(faq), "../"), "benchmarks/": hashed(bench_page(b, data["updatedAt"]), "../")}
    if translations(english): return
    write(home, "index.html")
    write(english["help/"], "help", "index.html")
    write(english["benchmarks/"], "benchmarks", "index.html")
    every = guides(b)
    words = lambda t: re.sub(r"<[^>]+>", " ", re.sub(r"<!-- build:speed -->.*?<!-- /build:speed -->|<script.*?</script>|class=\"dl-[\w-]+\">[^<]*<", " ", t, flags=re.S))
    missing, local = {}, {}
    for lang in i18n.LANGS:
        for path, page in english.items():
            local[lang[0] + "/" + path] = i18n.reaim(i18n.localize(page, path, lang, URL, missing.setdefault(lang[0], {})), lang, path)
    days = lastmod({"": words(home), "help/": json.dumps(faq), "guides/": "".join(g["h1"] + g["short"] for g in every), "films/": "".join(f["h"] + f["line"] for f in films), **{f"films/{f['slug']}/": json.dumps([f["title"], f["text"], f["lines"]]) for f in films},
                    **{f"guides/{g['slug']}/": open(os.path.join(GUIDES, g["slug"] + ".md"), encoding="utf-8").read() for g in every},
                    **{p: words(re.sub(r"<td>.*?</td>", " ", t)) for p, t in local.items()}})
    days["benchmarks/"] = time.strftime("%Y-%m-%d", time.gmtime(data["updatedAt"] / 1000))
    for p, text in local.items(): write(text, *p.split("/")[:-1], "index.html")
    write(hashed(guide_index(every), "../"), "guides", "index.html")
    for g in every:
        write(hashed(guide_page(g, every, days[f"guides/{g['slug']}/"], films), "../../"), "guides", g["slug"], "index.html")
        write(guide_markdown(g, days[f"guides/{g['slug']}/"]), "guides", g["slug"] + ".md")
    for old in os.listdir(os.path.join(SITE, "guides")):
        assert old == "index.html" or re.sub(r"\.md$", "", old) in [g["slug"] for g in every], f"guides/{old} has no source"
    write(hashed(film_index(reel), "../"), "films", "index.html")
    for f in films: write(hashed(film_page(f, films, every), "../../"), "films", f["slug"], "index.html")
    write(markdown(home, faq, b, films), "index.md")
    if os.path.exists(SKILL): write(open(SKILL, encoding="utf-8").read(), "SKILL.md")
    llms, n = re.subn(r"(## Guides, as Markdown\n\n).*?(?=## )", lambda m: m[1] + "".join(f"- [{g['h1']}]({URL}guides/{g['slug']}.md): {g['short']}\n" for g in every) + "\n", read("llms.txt"), flags=re.S)
    assert n == 1, "llms.txt has no place for the guides"
    llms, n = re.subn(r"(## Films, with transcripts\n\n).*?(?=## More)", lambda m: m[1] + "".join(f"- [{f['title']}]({URL}films/{f['slug']}/): {f['line']}\n" for f in films) + "\n", llms, flags=re.S)
    assert n == 1, "llms.txt has no place for the films"
    write(llms, "llms.txt")
    # A page that exists in every language names them all, as Google asks of a sitemap.
    def entry(p, d):
        base = next((p[len(c) + 1:] for c, _, _ in i18n.LANGS if p.startswith(c + "/")), p)
        links = "".join(f'<xhtml:link rel="alternate" hreflang="{tag}" href="{URL}{(code + "/") if code else ""}{base}"/>' for code, tag in [("", "en")] + [(c, t) for c, t, _ in i18n.LANGS] + [("", "x-default")]) if base in i18n.PAGES else ""
        return f"  <url><loc>{URL}{p}</loc><lastmod>{d}</lastmod>{links}</url>\n"
    write('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">\n'
          + "".join(entry(p, d) for p, d in sorted(days.items())) + "</urlset>\n", "sitemap.xml")
    lacking = {code: m for code, m in missing.items() if m}
    for code, m in lacking.items(): print(f"{code}: {len(m)} units have no translation and are in English: build.py --missing {code} <out.json>")
    if lacking and "--draft" not in sys.argv: sys.exit(1)


# Units no page has today and one will with other data: a Mac with a second run, a table from one version of Omni.
LATENT = ["{1} runs", "{1} run", 'Omni {1}. <a href="benchmarks/">All results</a>', 'Omni {1} to {2}. <a href="benchmarks/">All results</a>']

def translations(english):
    """--missing <lang> <out.json> and --merge <lang> <in.json>: what a language lacks, and its translations taken in
    (--validate <lang> <in.json>: checked as a merge checks them, nothing written)."""
    codes = [c for c, _, _ in i18n.LANGS]
    # What a table may hold: the pages' units, the JSON-LD strings that are no unit without its tags (one that is
    # follows its unit's translation), and what other data would bring.
    bare = lambda s: re.sub(r"\s+", " ", html.unescape(i18n.TAG.sub("", s))).strip()
    keys = {k for page in english.values() for _, _, k, _ in i18n.units(page)}
    keys |= {s for page in english.values() for s in i18n.structured_strings(page)} - {bare(k) for k in keys}
    keys |= set(LATENT)
    if "--missing" in sys.argv:
        code, out = sys.argv[sys.argv.index("--missing") + 1:][:2]; assert code in codes, code
        t = i18n.table(code); rows = {}
        for path, page in english.items():
            lacks = {}
            i18n.localize(page, path, next(l for l in i18n.LANGS if l[0] == code), URL, lacks)
            for key, where in lacks.items(): rows.setdefault(key, set()).update(where)
        for key in LATENT:
            if key not in t: rows.setdefault(key, set()).add("with other data")
        rows = {k: w for k, w in rows.items() if k in keys}
        json.dump([{"key": k, "on": sorted(w)} for k, w in rows.items()], open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        print(f"{code}: {len(rows)} units -> {out}"); return True
    if "--merge" in sys.argv or "--validate" in sys.argv:
        dry = "--validate" in sys.argv   # the same checks, and nothing written
        code, src = sys.argv[sys.argv.index("--validate" if dry else "--merge") + 1:][:2]; assert code in codes, code
        given = json.load(open(src, encoding="utf-8"))
        if isinstance(given, list): given = {r["key"]: r["translation"] for r in given if r.get("translation")}
        t = i18n.table(code); bad = []
        for key, text in given.items():
            errs = i18n.problems(key, text) if key in keys else [f"not a unit of any page: {key!r}"]
            if errs: bad += errs
            else: t[key] = text
        if not dry:
            os.makedirs(i18n.TABLES, exist_ok=True)
            json.dump({k: t[k] for k in sorted(t) if k in keys}, open(os.path.join(i18n.TABLES, code + ".json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1, sort_keys=True)
        print(f"{code}: {len(given) - len(bad)} {'accepted' if dry else 'merged'}, {len(bad)} refused, {len([k for k in keys if k not in t])} still lacking")
        for e in bad[:40]: print("  " + e)
        return True
    return False

main()
