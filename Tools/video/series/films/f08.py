# 08 A search engine for the agent: a real Claude Code session over the demo home, the page it read, the sheet of pictures it was given.
from movie import Film
from kit import *
FILM = Film("08-agents"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); PLUM = "#6B4F9A"; TERM = "#211A2C"; P = "pics/photos/"
def term(c, x, y, w_, h, seed=4, title="claude"):
    strip(c, x, y, w_, h, TERM, seed=seed, shadow=1.5, rough=1.2, texture=0.25); [c.drawCircle(x + 34 + i * 30, y + 32, 9, paint(["#E4674E", "#E9B44C", "#8DB36B"][i])) for i in range(3)]; draw_text(c, title, x + w_ / 2, y + 41, 26, 560, "#A79BBB", 1, "center")
def typed(c, s, x, y, size, t, t0, cps=34, color=CREAM, weight=480, caret=True):
    n = int(clamp((t - t0) * cps, 0, len(s)))
    if t < t0: return False
    draw_text(c, s[:n], x, y, size, weight, color, 1, "left", "mono")
    if caret and n < len(s): c.drawRect(skia.Rect.MakeXYWH(x + text_width(s[:n], size, weight, "mono") + 3, y - size * 0.78, size * 0.5, size), paint(A))
    return n == len(s)

@FILM.scene(0)
def hook(c, t):
    shot(c, "08-cover", t, still=0.3, z=(1.0, 1.10), dur=4)
    set_type(c, ["Your agent", "can't grep", "a photo."], 212, 212, 122, t, 0, CREAM, A, ("photo",), lead=1.0, still=True)

T0 = C.cut("hook") if False else w("hook", "it") - 0.25
@FILM.scene(T0, "left", PLUM)
def grep(c, t):
    strata(c, A, seed=17, t=t); term(c, 180, 90, 1560, 220, title="zsh"); typed(c, '$ grep -ri "boat at sunset" ~', 230, 226, 58, t, T0 + 0.15, 40)
    for i, (x, t0) in enumerate([(480, w("hook", "photo")), (960, w("hook", "scan")), (1440, w("hook", "voice"))]):
        k = spring(t - t0 + 0.15, 1.3, 6)
        if k <= 0: continue
        c.save(); c.translate(x, 590); c.scale(k, k); c.rotate([-4, 2, -2][i])
        if i == 0: bubble_thumb(c, small(P + "sunset-3.jpg", 800), 0, 0, 400, 0)
        elif i == 1: strip(c, -140, -190, 280, 380, "#FFFFFF", seed=5, shadow=1.2); im = picture("pics/scan.png", 1400); c.drawImageRect(im, skia.Rect.MakeXYWH(-134, -184, 268, 268 * im.height() / im.width()), SAMPLE, skia.Paint(AntiAlias=True))
        else: strip(c, -200, -90, 400, 180, CREAM, seed=6, shadow=1.2); wave(c, -170, 0, 340, 120, PLUM, 4, 30, 1, t, 0.4)
        c.restore(); label(c, "no match", x, 835, t, t0 + 0.12, 46, "#D8432F", CREAM, align="center", weight=720, rot=[-2, 1.5, -1][i])

T1 = C.cut("give")
@FILM.scene(T1, "up", PLUM)
def give(c, t): shot(c, "08-hand", t, start=T1, z=(1.0, 1.08), dur=4.5); label(c, "one search over everything", 80, 80, t, w("give", "one") - 0.1, 62, A, INK, weight=720, rot=-1.2)

# ---- a real session: the question, the search, the place, one page read, the answer
T2 = C.cut("ask"); Q1 = "How long did they train the base Transformer, and on what hardware?"
def session(c, t, u=0.0):
    x, y = 130, 70; term(c, x, y, 1660, 900); q, s, r = T2 + 0.35, w("ask", "searches") - 0.2, w("ask", "back") - 0.1; o = 44
    typed(c, "> How long did they train the base Transformer,", x + 50, y + 130, o, t, q, 34, CREAM, 560); typed(c, "  and on what hardware?", x + 50, y + 186, o, t, q + 1.4, 34, CREAM, 560)
    if typed(c, "● omni search", x + 50, y + 296, o, t, s, 40, A, 620) or t > s: pass
    d = t - r
    if d > 0:
        k = spring(d, 1.2, 6); c.save(); c.translate(0, (1 - k) * 160); strip(c, x + 90, y + 340, 1480, 330, CREAM, seed=8, shadow=1.0)
        with layer(c, clamp(d * 5)):
            draw_text(c, "Attention Is All You Need.pdf", x + 130, y + 416, 52, 720, INK); f, p, m = w("ask", "file") - 0.1, w("ask", "page") - 0.1, w("ask", "passage") - 0.1
            for t0, bx, bw, by in ((f, x + 120, 760, y + 366), (p, x + 912, 176, y + 366)):
                g = smooth(prog(t, t0, t0 + 0.2)); c.save(); c.clipRect(skia.Rect.MakeXYWH(bx, by, bw * g, 70)); c.drawRect(skia.Rect.MakeXYWH(bx, by, bw, 70), paint(A, 0.45)); c.restore()
            draw_text(c, "Attention Is All You Need.pdf", x + 130, y + 416, 52, 720, INK); draw_text(c, "Page 8", x + 922, y + 416, 48, 640, PLUM); draw_text(c, "61%", x + 1520, y + 416, 44, 560, SOIL, 1, "right"); g = smooth(prog(t, m, m + 0.35)); c.drawRect(skia.Rect.MakeXYWH(x + 120, y + 456, 1420 * g, 172), paint(A, 0.30))
            for i, l in enumerate(["We used beam search with a beam size of 4 and length penalty", "α = 0.6. These hyperparameters were chosen after experimentation", "on the development set."]): draw_text(c, l, x + 130, y + 506 + i * 54, 40, 470, SOIL)
        c.restore()
    rd = C.stop["ask"] + 0.3; an = rd + 0.75
    typed(c, "● omni read_file, the page before: 7", x + 50, y + 746, o, t, rd, 44, A, 620); typed(c, "12 hours, on one machine with 8 NVIDIA P100 GPUs (page 7).", x + 50, y + 836, o, t, an, 60, "#FFFFFF", 640)
@FILM.scene(T2, "left", PLUM)
def ask(c, t):
    strata(c, A, seed=17, t=t)
    with cam(c, W / 2, 520, keys(t, [(T2, 1.0), (T2 + 10, 1.05)])): session(c, t)

# ---- one page out of fifteen
T3 = C.cut("read"); TT = w("read", "tests") - 0.35
@FILM.scene(T3, "up", PLUM)
def read(c, t):
    strata(c, A, seed=17, t=t); one = w("read", "one") - 0.1; hl = w("read", "instead") + 0.1; k1 = ease_io(prog(t, one, one + 0.7)); g = 1 - prog(t, TT - 0.1, TT + 0.15)
    if g > 0:
        with layer(c, g) if g < 1 else plain():
            for i in range(15):
                if i == 6 and k1 > 0: continue
                k = spring(t - T3 - 0.05 - i * 0.03, 1.3, 6); x, y = 210 + (i % 5) * 190, 215 + (i // 5) * 260; im = small(f"pics/attn/p-{i+1:02d}.jpg", 340); c.save(); c.translate(x, y + (1 - k) * 700); strip(c, -78, -104, 156, 208, "#FFFFFF", seed=i + 1); c.drawImageRect(im, skia.Rect.MakeXYWH(-74, -98, 148, 192), SAMPLE, skia.Paint(AntiAlias=True)); c.drawRect(skia.Rect.MakeXYWH(-78, -104, 156, 208), paint(CREAM, 0.66 * k1)); c.restore()
            if k1 > 0:
                im = picture("pics/attn/page7.png", 2860); ww = lerp(156, 1080, k1); hh = ww * im.height() / im.width(); x, y = lerp(210 + 190, 1360, k1), lerp(215 + 260, 170, k1); c.save(); c.translate(x, y); strip(c, -ww / 2 - 6, -hh / 2 - 6, ww + 12, hh + 12, "#FFFFFF", seed=7, shadow=1.6); c.drawImageRect(im, skia.Rect.MakeXYWH(-ww / 2, -hh / 2, ww, hh), SAMPLE, skia.Paint(AntiAlias=True)); e = ease_io(prog(t, hl, hl + 0.7)); q = paint(A, 0.55, BlendMode=skia.BlendMode.kMultiply); X = lambda v: -ww / 2 + v / 612 * ww; Y = lambda v: -hh / 2 + v / 792 * hh; [c.drawRect(skia.Rect.MakeLTRB(X(107), Y(a), X(lerp(107, r, clamp(e * 3 - i))), Y(a + 11)), q) for i, (a, r) in enumerate([(486, 505), (497, 505), (508.5, 359)])]; c.restore()
        label(c, "page 7 of 15", 1130, 930, t, one + 0.6, 56, A, INK, weight=720, out=TT - 0.1, rot=-1); return
    a, b = w("read", "23") - 0.15, w("read", "16") - 0.15      # Claude's own answers, one tile a question
    set_type(c, ["24 questions about files"], W / 2, 170, 80, t, TT + 0.1, INK, PLUM, ("24",), align="center", shadow=0.3)
    for row, (n, t0, s, y) in enumerate([(23, a, "Omni gives the passage and the page", 330), (16, b, "without them", 640)]):
        draw_text(c, s, 180, y + 8, 50, 660, INK, smooth(prog(t, TT + 0.2 + row * 0.1, TT + 0.5 + row * 0.1)))
        for i in range(24): k = spring(t - TT - 0.2 - i * 0.012, 1.3, 7); on = spring(t - t0 - i * 0.022, 1.4, 7) if i < n else 0; x, yy = 180 + (i % 12) * 96, y + 46 + (i // 12) * 96; strip(c, x, yy, 80 * k, 80 * k, mix("#DDD2BE", A if row == 0 else KRAFT, clamp(on)), seed=i + 2, shadow=0.6)
        if t > t0: q = spring(t - t0, 1.3, 6.5); letters(c, str(n), 1720, y + 200, 230, PLUM if row == 0 else SOIL, 820, clamp((t - t0) * 6), "right", 0.35, scale=0.8 + 0.2 * q)
    draw_text(c, "right answers by Claude, searching with Omni both times", W / 2, 940, 48, 640, INK, smooth(prog(t, a + 0.3, a + 0.7)), "center")

# ---- the sheet of pictures as the agent got it
T4 = C.cut("sheet"); PICK = w("sheet", "once") + 0.5
@FILM.scene(T4, "left", PLUM)
def sheet_(c, t):
    fill(c, "#2A2038"); im = picture("pics/sheet-1.jpg", 1568); iw, ih = im.width(), im.height(); z = keys(t, [(T4, 1.9), (w("sheet", "numbered") - 0.2, 1.75), (w("sheet", "look") + 0.2, 1.0), (PICK - 0.1, 1.0), (PICK + 0.7, 1.75)], expo_io); fx = keys(t, [(T4, 700), (w("sheet", "numbered"), 900), (w("sheet", "look") + 0.2, 960), (PICK - 0.1, 960), (PICK + 0.7, 700)], expo_io); fy = keys(t, [(T4, 200), (w("sheet", "numbered"), 250), (w("sheet", "look") + 0.2, 540), (PICK - 0.1, 540), (PICK + 0.7, 470)], expo_io); hh = 980; ww = hh * iw / ih; x0, y0 = 620, 50; k = spring(t - T4 - 0.1, 1.2, 6)
    with cam(c, clamp(fx, 960 / z, W - 960 / z), clamp(fy, 540 / z, H - 540 / z), z):
        c.save(); c.translate(0, (1 - k) * 900); strip(c, x0 - 14, y0 - 14, ww + 28, hh + 28, "#FFFFFF", seed=4, shadow=1.6, texture=0.2); c.drawImageRect(im, skia.Rect.MakeXYWH(x0, y0, ww, hh), SAMPLE, skia.Paint(AntiAlias=True)); q = prog(t, PICK, PICK + 0.45); s = ww / iw
        if q > 0: p = skia.Path(); p.addRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x0 + 2 * s, y0 + 272 * s, 316 * s, 494 * s), 8, 8)); c.drawPath(p, paint(A, q, Style=skia.Paint.kStroke_Style, StrokeWidth=9))
        c.restore(); draw_text(c, "“I need a cover photo", 80, 180, 48, 620, CREAM, prog(t, w("sheet", "look") - 0.1, w("sheet", "look") + 0.3) * (1 - prog(t, PICK - 0.15, PICK + 0.1))); draw_text(c, "about travelling by rail.”", 80, 242, 48, 620, CREAM, prog(t, w("sheet", "look") - 0.1, w("sheet", "look") + 0.3) * (1 - prog(t, PICK - 0.15, PICK + 0.1))); label(c, "20 photos, one picture", 80, 330, t, w("sheet", "look") + 0.2, 42, CREAM, INK, weight=680, out=PICK - 0.15)
        label(c, "Claude picks number 6", 230, 560, t, PICK + 0.2, 32, A, INK, weight=720)

# ---- three ways in
T5 = C.cut("ways")
@FILM.scene(T5, "up", PLUM)
def ways(c, t):
    strata(c, A, seed=17, t=t); ag = w("ways", "cloud") - 0.15
    for i, (n, s, t0) in enumerate([("MCP", "claude mcp add --transport http omni http://127.0.0.1:51234/mcp", T5 + 0.55), ("Command line", "omni search 'boats at sunset' --kinds image", w("ways", "command")), ("HTTP", "curl 127.0.0.1:51234/v1/search -d '{\"query\": \"boats at sunset\"}'", w("ways", "http"))]):
        k = spring(t - t0 + 0.2, 1.25, 6); y = 90 + i * 205
        if k <= 0: continue
        c.save(); c.translate((1 - k) * 1900, 0); strip(c, 130, y, 1660, 160, TERM, seed=i + 5, shadow=1.2, texture=0.25); strip(c, 100, y - 18, text_width(n, 44, 720) + 56, 66, A, seed=i + 9); draw_text(c, n, 128, y + 30, 44, 720, INK); draw_text(c, s, 180, y + 112, 39, 480, CREAM, 1, "left", "mono"); c.restore()
    x = 130
    for i, (s, t0) in enumerate([("Claude Code", w("ways", "cloud")), ("Codex", w("ways", "codex")), ("Cursor", w("ways", "cursor"))]): label(c, s, x, 750, t, t0 - 0.1, 76, [CREAM, A, CREAM][i], INK, weight=740, rot=[-1.5, 1, -1][i]); x += text_width(s, 76, 740) + 130

# ---- what runs here, and what leaves
T6 = C.cut("honest")
@FILM.scene(T6, "left", PLUM)
def honest(c, t):
    strata(c, A, seed=17, t=t); k = spring(t - T6 - 0.1, 1.2, 6); mac = w("honest", "search") - 0.1; go = w("honest", "reads") - 0.15; ch = w("honest", "choose") - 0.1; c.save(); c.translate((1 - k) * -1100, 0); strip(c, 120, 140, 980, 640, "#FFFFFF", seed=3, shadow=1.3); c.restore()
    if k > 0.3:
        draw_text(c, "Your Mac", 170, 220, 54, 720, INK, clamp(k)); label(c, "the search", 170, 262, t, mac, 48, A, INK, weight=690)
        for i, (s, on) in enumerate([("Papers", 1), ("Pictures", 1), ("Recordings", 1), ("Taxes", 0)]):
            y = 400 + i * 90; draw_text(c, s, 190, y + 36, 46, 560, INK if on else SOIL, clamp(k)); u = smooth(prog(t, ch + i * 0.08, ch + 0.25 + i * 0.08)); v = 1 if on else 1 - u; c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(470, y, 88, 50), 25, 25), paint(mix("#CFC4B0", PLUM, v))); c.drawCircle(495 + 38 * v, y + 25, 20, paint("#FFFFFF"))
    q = spring(t - go + 0.5, 1.25, 6)
    if q > 0:
        c.save(); c.translate((1 - q) * 900, 0); strip(c, 1380, 250, 430, 330, TERM, seed=6, shadow=1.3); draw_text(c, "the agent's", 1595, 400, 48, 660, CREAM, 1, "center"); draw_text(c, "model", 1595, 460, 48, 660, CREAM, 1, "center"); c.restore(); u = ease_io(prog(t, go, go + 1.2)); im = small("pics/attn/p-07.jpg", 340)
        x, y = lerp(860, 1290, u), 420 - 130 * math.sin(math.pi * u); c.save(); c.translate(x, y); c.rotate(-6 + 12 * u); strip(c, -84, -110, 168, 220, "#FFFFFF", seed=7, shadow=1.3); c.drawImageRect(im, skia.Rect.MakeXYWH(-78, -102, 156, 202), SAMPLE, skia.Paint(AntiAlias=True)); c.restore(); label(c, "the page it reads", 1130, 640, t, go + 0.7, 46, CREAM, INK, weight=680, rot=-1)
    label(c, "you choose the folders", 170, 850, t, ch, 56, A, INK, weight=720, rot=-1)

T7 = C.cut("end")
@FILM.scene(T7, "up", PLUM)
def end(c, t): end_card(c, t, T7, "08", ["Give your agent", "a search engine", "for your Mac."], "08-cover")
for _a, _n, _c in ((T0 + 0.15, 30, 40), (T2 + 0.35, 47, 34), (T2 + 1.75, 23, 34), (w("ask", "searches") - 0.2, 13, 40), (C.stop["ask"] + 0.3, 24, 44), (C.stop["ask"] + 1.05, 59, 60)): FILM.sound(_a, f"keys:{_n / _c:.2f}", 0.5)
