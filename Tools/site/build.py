#!/usr/bin/env python3
"""Fills in what hanxiao.io/omni derives from data, so every page reads whole without JavaScript.

  python3 Tools/site/build.py [--refresh]

  index.html      the questions (faq.json), the speed table (bench.json), and a content hash on every
                  asset's address, since Cloudflare keeps an asset for hours
  help/           every question in faq.json
  benchmarks/     every row of every Mac's benchmark
  index.md        the home page as Markdown, for agents
  sitemap.xml

--refresh reads the community benchmark first and keeps the last copy when it cannot be reached.
The deploy workflows run it with --refresh; run it after editing index.html, faq.json or an asset.
"""
import hashlib, html, json, os, re, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
SITE = os.path.join(HERE, "..", "..", "site", "omni")
BENCH = os.path.join(HERE, "bench.json")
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
        if d["bench"]["machines"]:
            json.dump({"updatedAt": d["updatedAt"], "bench": d["bench"]}, open(BENCH, "w"), indent=0, sort_keys=True); print("benchmark refreshed")
    except Exception as e:
        print("benchmark not refreshed:", e)

chip = lambda m: re.sub(r"^Apple ", "", m["chip"])
gb = lambda m: f"{m['memoryBytes'] / 2**30:.0f} GB"
size = lambda m: {"nano": "Nano", "small": "Small"}.get(m["model"], m["model"])
ver = lambda v: [int(x) for x in v.split(".")]

def cell(m, key, field="p50"):
    c = m["cells"].get(key) or {}
    return c.get("value", c.get(field))

def ms(v): return "–" if v is None else f"{v:.0f} ms" if v >= 9.95 else f"{v:.1f} ms"

def speeds(b):
    rows = [(1000 / cell(m, "Indexing/Index one image"), m) for m in b["machines"] if cell(m, "Indexing/Index one image")]
    rows.sort(key=lambda r: (r[1]["model"] != "nano", -r[0]))
    vs = sorted({v for m in b["machines"] for v in m["appVersions"]}, key=ver)
    span = f"v{vs[0]}" if len(vs) == 1 else f"v{vs[0]} to v{vs[-1]}"
    return rows, span

def speed_html(b):
    rows, span = speeds(b); top = max(r for r, _ in rows)
    body = "".join(
        f'<tr><th scope="row">{esc(chip(m))} <small>{gb(m)}, {size(m)}</small></th>'
        f'<td class="meter"><span><i style="--w:{100 * r / top:.0f}%;--n:{i}"></i>{r:.0f}</span></td>'
        f'<td>{ms(cell(m, "Queries/Text query"))}</td><td class="opt">{ms(cell(m, "Queries/Image query"))}</td>'
        f'<td class="opt">{ms(cell(m, "Indexing/Save one edit"))}</td></tr>' for i, (r, m) in enumerate(rows))
    return (f'<p class="intro">The same benchmark on {len(rows)} Macs, median per Mac, on an index of 946,568 passages. '
            f'Nano is the model Omni installs; Small finds more and takes longer.</p>'
            '<table class="speed"><thead><tr><th scope="col">Mac</th><th scope="col" class="meter">Photos indexed a second</th>'
            '<th scope="col">Search with words</th><th scope="col" class="opt">Search with a picture</th><th scope="col" class="opt">Index one saved edit</th></tr></thead>'
            f'<tbody>{body}</tbody></table><p class="fine">Omni {span}. <a href="benchmarks/">All results</a></p>')

def answer(a): return re.sub(r"(https?://[^\s)]+[^\s).,])", r"<code>\1</code>", esc(a, quote=False))

# ------------------------------------------------------------------ the pages
def subpage(title, description, path, body):
    return f'''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
  <title>{title}</title>
  <meta name="description" content="{description}" />
  <link rel="canonical" href="{URL}{path}/" />
  <meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)" />
  <meta name="theme-color" content="#111113" media="(prefers-color-scheme: dark)" />
  <meta property="og:type" content="website" />
  <meta property="og:site_name" content="Omni" />
  <meta property="og:title" content="{title}" />
  <meta property="og:description" content="{description}" />
  <meta property="og:url" content="{URL}{path}/" />
  <meta property="og:image" content="{URL}assets/og-image.jpg" />
  <meta name="twitter:card" content="summary_large_image" />
  <link rel="icon" type="image/png" href="../assets/favicon.png" />
  <link rel="stylesheet" href="../assets/site.css" />
</head>
<body>
  <header class="bar" id="bar"><div class="wrap">
    <a class="brand" href="../"><img src="../assets/mole-mark.webp" alt="" width="30" height="28" />Omni</a>
    <nav aria-label="Pages"><a href="../">Overview</a><a href="../help/">Help</a><a href="../benchmarks/">Benchmarks</a><a href="https://github.com/hanxiao/omni-macos">GitHub</a></nav>
    <a class="btn go small" href="../#download">Download</a>
  </div></header>
  <main class="wrap doc">
{body}
  </main>
  <script src="../assets/site.js" defer></script>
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
    return subpage("Omni Help", "How to search, filter, index, link Macs, transcribe scans and connect agents with Omni, the Mac app that finds files by meaning.",
                   "help", f'<h1>Help</h1>\n<div class="cols"><ul class="toc">{toc}</ul><div>{topics}</div></div>')

def bench_page(b, updated):
    ms_ = b["machines"]
    def num(v):
        if not isinstance(v, (int, float)): return "–"
        a = abs(v); return f"{v:,.0f}" if a >= 100 else f"{v:.1f}" if a >= 10 else f"{v:.2f}"
    head = "".join(f'<th scope="col">{esc(chip(m))}<small>{m.get("releaseYear") or ""} · {gb(m)}</small><small>{size(m)} · {m["runs"]} run{"s" if m["runs"] != 1 else ""}</small></th>' for m in ms_)
    body, group = "", None
    for r in b["rows"]:
        key, load = r["g"] + "/" + r["t"], r["g"] == "Search under load"
        if r["kind"] == "conditions": continue
        if r["g"] != group: group = r["g"]; body += f'<tr class="grp"><th scope="colgroup" colspan="{len(ms_) + 1}">{esc(group)}</th></tr>'
        tds = ""
        for m in ms_:
            c = m["cells"].get(key)
            tds += "<td>–</td>" if not c else f'<td>{num(cell(m, key))}{" / " + num(c.get("max")) if load else ""}</td>'
        body += f'<tr><th scope="row">{esc(r["t"])}<span class="u">{"ms, median / worst" if load else esc(r["u"])}</span></th>{tds}</tr>'
    day = time.strftime("%B %-d, %Y", time.gmtime(updated / 1000))
    return subpage("Omni benchmarks", "Indexing speed, search latency, memory and search under load of Omni on Macs from M1 to M5, measured on the same generated data.", "benchmarks",
                   f'''<h1>Benchmarks</h1>
<p class="intro">{b["runs"]} runs on {len(ms_)} Macs, with the same generated data on each: text, images, audio, video and an index of 946,568 passages. Values are medians over a Mac's runs, as of {day}.</p>
<div class="sheet" tabindex="0" role="region" aria-label="Benchmark results"><table><thead><tr><th scope="col">Task</th>{head}</tr></thead><tbody>{body}</tbody></table></div>
<p class="fine">Search under load is a search every 50 ms while the index takes one bulk change. The runs share the Mac with whatever else is open on it.</p>
<p class="after">To add yours, click the logo in Omni &gt; About Omni five times, open Settings &gt; Performance, turn on Share results and run the benchmark.</p>''')

def markdown(home, faq, b):
    """The home page's own words, tables included, then every question."""
    text = lambda s: re.sub(r"\s+", " ", html.unescape(re.sub(r"<[^>]+>", "", re.sub(r"</?code>", "`", s)))).strip()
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
    s = sec("films"); out += [f"## {title(s)}", "\n".join(f"- [{h}]({URL}{f}): {p}" for h, f, p in zip(grab(r"<h3>(.*?)</h3>", s), re.findall(r'data-film="([^"?]+)', s), grab(r"<h3>.*?</h3>\s*<p>(.*?)</p>", s)))]
    s = sec("agents"); out += [f"## {title(s)}", intro(s), "\n".join(f"- {h}: `{c}`" for h, c in zip(grab(r"<dt>(.*?)</dt>", s), grab(r'<dd class="cmd"><code>(.*?)</code>', s))), grab(r'<p class="fine[^"]*">(.*?)</p>', s)[0],
                                 "\n".join(f"- {h}: {p}" for h, p in zip(grab(r"<dt>(<code>.*?</code>)</dt>", s), grab(r"<dt><code>.*?</code></dt><dd>(.*?)</dd>", s)))]
    s = sec("privacy"); out += [f"## {title(s)}", intro(s), table(s)]
    rows, span = speeds(b)
    out += ["## Speed", f"The same benchmark on {len(rows)} Macs, medians, on an index of 946,568 passages, Omni {span}.",
            "\n".join(["| Mac | Memory | Model | Photos indexed a second | Search with words | Search with a picture | Index one saved edit |", "|" + " --- |" * 7]
                      + [f'| {chip(m)} | {gb(m)} | {size(m)} | {r:.0f} | {ms(cell(m, "Queries/Text query"))} | {ms(cell(m, "Queries/Image query"))} | {ms(cell(m, "Indexing/Save one edit"))} |' for r, m in rows])]
    out += ["## Questions"]
    for c in faq["categories"]:
        out += [f"### {c['title']}"] + [f"**{i['q']}** {i['a']}" for i in c["items"]]
    return "\n\n".join(o for o in out if o) + "\n"

def main():
    if "--refresh" in sys.argv: refresh()
    data = json.load(open(BENCH)); b = data["bench"]; faq = json.loads(read("faq.json"))
    every = {i["q"]: i["a"] for c in faq["categories"] for i in c["items"]}
    home = read("index.html")
    home = fill(home, "speed", speed_html(b))
    home = fill(home, "faq", "".join(f"<details><summary>{esc(q, quote=False)}</summary><div class=\"a\">{answer(every[q])}</div></details>" for q in HOME_QUESTIONS))
    home = fill(home, "more-faq", f'<p class="after"><a href="help/">All {len(every)} questions and answers</a></p>')
    ld = {"@context": "https://schema.org", "@type": "FAQPage", "mainEntity": [{"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": every[q]}} for q in HOME_QUESTIONS]}
    home = re.sub(r'(<script type="application/ld\+json" id="faq-ld">).*?(</script>)', lambda m: m[1] + json.dumps(ld, ensure_ascii=False).replace("</", "<\\/") + m[2], home, flags=re.S)
    home = hashed(home)
    write(home, "index.html")
    write(hashed(help_page(faq), "../"), "help", "index.html")
    write(hashed(bench_page(b, data["updatedAt"]), "../"), "benchmarks", "index.html")
    write(markdown(home, faq, b), "index.md")
    write('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
          + "".join(f"  <url><loc>{URL}{p}</loc></url>\n" for p in ("", "help/", "benchmarks/")) + "</urlset>\n", "sitemap.xml")

main()
