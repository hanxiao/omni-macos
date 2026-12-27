# 05 Scans into Markdown: the reader, the small helper that guesses ahead, and the page kept beside the text.
from movie import Film
from kit import *
FILM = Film("05-ocr"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); SCAN = "pics/scan.png"

@FILM.scene(0)
def hook(c, t):
    shot(c, "05-cover", t, still=0.35, z=(1.0, 1.16), dur=7, speed=0.9, dx=-20 * smooth(t / 6))
    big_strips(c, ["Scans into", "Markdown."], 1010, 60, 132, t, 0, accent=A, still=True, rots=(-1.6, 1.4, 0), out=w("hook", "there") - 0.2)
    for i, s in enumerate(["no text", "no table", "nothing to copy"]): label(c, s, 1120, 70 + i * 104, t, [w("hook", "text"), w("hook", "table"), w("hook", "nothing")][i] - 0.1, 58, [CREAM, CREAM, A][i], [INK, INK, CREAM][i], weight=700, rot=[-1.5, 1, -1][i])

T1 = C.cut("write"); P = w("write", "open")
OCR = Stage("ocr", "shots/05-cover.jpg", T1, tmap=[(T1, 0.45), (w("write", "headings"), 2.0), (w("write", "formulas") + 0.6, 3.1), (w("write", "markdown") + 0.4, 5.2), (T1 + 11, 9.0)],
    look=[(T1, (640, 400, 1.0)), (w("write", "ocr") - 0.2, (640, 400, 1.0)), (w("write", "writes") + 0.4, (740, 250, 1.5)), (w("write", "tables"), (740, 250, 1.5)), (w("write", "formulas") + 0.3, (800, 480, 1.55)), (w("write", "markdown"), (800, 480, 1.55)), (w("write", "beside") + 0.5, (640, 400, 1.0))])
@FILM.scene(T1, "left")
def write(c, t):
    OCR.draw(c, t); q = w("write", "beside") + 0.5
    for i, (s, x) in enumerate([("the page", 215), ("Markdown", 760), ("as it reads", 1110)]): label(c, s, *OCR.pt([200, 382, 545][i] + [215, 365, 560][i] * 0 + [230, 330, 480][i] * 0.5, 720), t, q + i * 0.14, 44, [CREAM, A, CREAM][i], [INK, CREAM, INK][i], align="center", weight=680, rot=[-1.5, 1, -1][i])

# ---- one piece at a time: every piece a trip through the whole network
T2 = C.cut("slow"); WORDS = ["A", "dense", "retriever", "embeds", "a", "query", "and", "a", "document", "into", "the", "same", "space"]; LAY = 12
def network(c, t, x0, y, u, color=TEAL, n=LAY, h=330, small_=False):
    """A stack of paper layers; `u` 0..1 is a pulse going through."""
    for i in range(n):
        x = x0 + i * 62; hot = max(0, 1 - abs(u * n - i - 0.5) / 1.3) if 0 < u < 1 else 0; strip(c, x, y - h / 2 - 10 * hot, 44, h + 20 * hot, mix(mix(SOIL, CREAM, 0.12 + 0.03 * (i % 3)), color, hot), seed=i + 3, shadow=0.7)
def tokens(c, words, x, y, size=46, colors=None, t=None, times=None, wrap=1500):
    x0 = x
    for i, s in enumerate(words):
        ww = text_width(s, size, 620, "mono") + size * 0.7
        if times and t < times[i]: x += ww + 12; continue
        if x + ww > x0 + wrap: x, y = x0, y + size * 1.9
        k = spring(t - times[i], 1.6, 8) if times else 1; c.save(); c.translate(x + ww / 2, y); c.scale(k, k); strip(c, -ww / 2, -size * 0.8, ww, size * 1.55, colors[i] if colors else CREAM, seed=i + 2, shadow=0.6); draw_text(c, s, 0, size * 0.32, size, 620, INK if not colors or colors[i] != A else CREAM, 1, "center", "mono"); c.restore(); x += ww + 12
@FILM.scene(T2, "up")
def slow(c, t):
    strata(c, A, seed=8, t=t); go = w("slow", "writes") - 0.1; step = 0.82; n = int(max(0, (t - go) / step)); u = ((t - go) / step) % 1 if t > go else 0; k = spring(t - T2 - 0.15, 1.2, 6)
    c.save(); c.translate(0, (1 - k) * 600); network(c, t, 590, 400, u); c.restore(); times = [go + (i + 1) * step for i in range(13)]; tokens(c, WORDS, 180, 720, 48, None, t, times)
    if t > go: x = lerp(560, 1370, u); glow(c, x, 400, 90, TEAL, 0.8); disc(c, x, 400, 20, CREAM, seed=2)
    label(c, "one piece", 200, 366, t, w("slow", "piece") - 0.1, 50, CREAM, INK, weight=680); label(c, "one full pass", 1420, 366, t, w("slow", "full") - 0.1, 50, A, CREAM, weight=700)

T3 = C.cut("guess")
@FILM.scene(T3, "left")
def guess(c, t):
    shot(c, "05-guess", t, start=T3, z=(1.0, 1.10), dur=9, speed=0.62)
    label(c, "a small helper guesses three", 80, 90, t, w("guess", "guesses") - 0.1, 56, CREAM, INK, weight=700, rot=-1.2); label(c, "one pass checks them all", 80, 205, t, w("guess", "checks") - 0.1, 56, A, CREAM, weight=700, rot=1); label(c, "what is right stays", 80, 320, t, w("guess", "keeps") - 0.05, 56, CREAM, INK, weight=700, rot=-1)

# ---- two at three, three at once: the same words sooner, and what a long scan takes
T4 = C.cut("speed"); SAME = w("speed", "scan") - 0.25
@FILM.scene(T4, "up")
def speed(c, t):
    strata(c, A, seed=8, t=t)
    if t < SAME + 0.1:
        a = T4 + 0.5; tt = [a + 0.15 + i * 0.46 for i in range(13)]; tq = [a + 0.15 + (i // 4) * 0.46 + (i % 4) * 0.05 for i in range(13)]; col = [CREAM if i % 4 == 3 else mix(A, "#FFFFFF", 0.55) for i in range(13)]; g = 1 - prog(t, SAME - 0.1, SAME + 0.1)
        with layer(c, g) if g < 1 else plain():
            draw_text(c, "one at a time", 170, 210, 42, 640, SOIL); tokens(c, WORDS, 170, 300, 44, None, t, tt, 1600); draw_text(c, "with guesses", 170, 560, 42, 640, SOIL); tokens(c, WORDS, 170, 650, 44, col, t, tq, 1600)
        label(c, "the same words", 1080, 880, t, w("speed", "own") - 0.3, 56, A, CREAM, weight=720, out=SAME - 0.05, rot=-1); return
    n = w("speed", "44") - 0.1; im = picture(SCAN, 1400)
    for i in range(40):
        d = t - SAME - i * 0.028; k = spring(d, 1.3, 6.5)
        if d <= 0: continue
        x, y = 170 + (i % 10) * 92, 150 + (i // 10) * 195; done = prog(t, n + i * 0.02, n + 0.12 + i * 0.02); c.save(); c.translate(x + 40, y + 80); c.rotate((1 - k) * 25 + (i % 3 - 1) * 1.2); c.scale(k, k); strip(c, -40, -74, 130 * 0.92, 164, mix("#FFFFFF", A, 0.28 * done), seed=i % 7, shadow=0.8, texture=0.2)
        p = skia.Paint(AntiAlias=True); p.setAlphaf(0.9); p.setBlendMode(skia.BlendMode.kMultiply); c.drawImageRect(im, skia.Rect.MakeXYWH(-36, -70, 112, 156), SAMPLE, p); c.restore()
    d = t - n
    if d > 0: k = spring(d, 1.3, 6.5); letters(c, f"{round(44 * clamp(d / 0.45))} s", 1810, 470, 290, INK, 820, 1, "right", 0.35, scale=0.8 + 0.2 * k); draw_text(c, "40 pages, M3 Ultra", 1800, 560, 46, 600, SOIL, smooth(prog(d, 0.2, 0.5)), "right"); draw_text(c, "first page after 12 s", 1800, 624, 40, 520, MUTED, smooth(prog(d, 0.4, 0.7)), "right")

T5 = C.cut("search")
FIND = Stage("scanfind", "shots/05-cover.jpg", T5, tmap=[(T5, 0.45), (w("search", "needs") + 0.5, 3.0), (w("search", "every"), 3.6), (w("search", "indexed") - 0.3, 4.6), (T5 + 9, 8.5)], look=[(T5, (640, 400, 1.0)), (T5 + 0.5, (935, 60, 2.0)), (w("search", "needs") + 0.3, (935, 60, 2.0)), (w("search", "every") + 0.2, (560, 110, 1.5)), (w("search", "folders"), (560, 110, 1.5)), (w("search", "indexed") + 0.3, (640, 430, 1.12))])
@FILM.scene(T5, "left")
def search(c, t):
    FIND.draw(c, t); label(c, "the picture of the page", 70, 850, t, w("search", "picture") - 0.1, 50, CREAM, INK, weight=690, rot=-1.2); label(c, "and the words on it", 70, 952, t, w("search", "words") - 0.1, 50, A, CREAM, weight=690, rot=0.8)

# ---- a misread digit: only the page beside it gives it away
T6 = C.cut("check")
@FILM.scene(T6, "up")
def check(c, t):
    strata(c, A, seed=8, t=t); k = spring(t - T6 - 0.15, 1.2, 6); im = picture(SCAN, 2600); iw, ih = im.width(), im.height(); see = w("check", "why") - 0.15; dgt = w("check", "digit") - 0.1
    c.save(); c.translate((1 - k) * -700, 0); c.rotate(-1.2, 500, 450); strip(c, 130, 230, 760, 470, "#FFFFFF", seed=4, shadow=1.2); draw_text(c, "the scan", 170, 215, 46, 660, SOIL); c.drawImageRect(im, skia.Rect.MakeLTRB(iw * 0.10, ih * 0.505, iw * 0.90, ih * 0.695), skia.Rect.MakeXYWH(152, 300, 716, 716 * (0.19 * ih) / (0.80 * iw)), SAMPLE, skia.Paint(AntiAlias=True)); c.restore()
    c.save(); c.translate((1 - k) * 700, 0); c.rotate(1.0, 1400, 450); strip(c, 1030, 230, 760, 470, "#FFFFFF", seed=5, shadow=1.2); rows = [("Encoding", "Dimensions", "Bytes"), ("float32", "768", "3,072"), ("float16", "768", "1,536"), ("int8", "768", "768"), ("binary", "768", "98")]
    draw_text(c, "the text (an example)", 1070, 215, 46, 660, SOIL)
    for r, row in enumerate(rows):
        y = 312 + r * 84
        for x, s, al in zip((1075, 1500, 1745), row, ("left", "right", "right")): draw_text(c, s, x, y, 40, 700 if r == 0 else 480, INK, 1, al)
        if r: c.drawRect(skia.Rect.MakeXYWH(1070, y - 56, 680, 2), paint(KRAFT, 0.5))
    c.restore()
    for (x, y, rx, ry), t0, col in (((1718, 648, 66, 46), dgt, "#D8432F"), ((556, 499, 46, 32), see, "#4E8A3C")):
        u = prog(t, t0, t0 + 0.45)
        if u > 0: p = skia.Path(); p.addArc(skia.Rect.MakeXYWH(x - rx, y - ry, 2 * rx, 2 * ry), -120, 359.5 * ease_io(u)); c.drawPath(p, paint(col, 1, Style=skia.Paint.kStroke_Style, StrokeWidth=9, StrokeCap=skia.Paint.kRound_Cap))
    label(c, "read as 98", 1530, 762, t, dgt + 0.2, 50, "#D8432F", CREAM, weight=700, rot=1); label(c, "the page says 96", 330, 762, t, see + 0.2, 50, "#4E8A3C", CREAM, weight=700, rot=-1); set_type(c, ["Keep them side by side."], W / 2, 150, 84, t, w("check", "side") - 0.3, INK, A, ("side",), align="center", shadow=0.3)

T7 = C.cut("end")
@FILM.scene(T7, "left")
def end(c, t): end_card(c, t, T7, "05", ["Scans into text,", "on your Mac,", "offline."], "05-cover")
