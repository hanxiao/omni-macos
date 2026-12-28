# 10 On the Neural Engine: one switch, the energy of it, fixed shapes, sixteen bits, search on the CPU.
from movie import Film
from kit import *
FILM = Film("10-ane"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); GLOW = "#2E8F87"; EMBER = "#C85A17"

@FILM.scene(0)
def hook(c, t):
    shot(c, "10-cover", t, still=0.3, z=(1.0, 1.10), dur=6)
    letters(c, "180 W", 385, 236, 176, "#2A130A", 820, 1, "center", 1.3); n = w("hook", "180"); g = 1 + 0.10 * math.exp(-((t - n - 0.1) * 5) ** 2); letters(c, "39 W", 1668, 430, 150, "#9BE4DC", 820, 1, "center", 1.3)
    strip(c, 1030, 66, 800, 92, CREAM, seed=5, shadow=1.2); draw_text(c, "Omni on the Neural Engine", 1430, 130, 56, 720, INK, 1, "center")

T1 = C.cut("switch"); FLIP = w("switch", "switch") - 0.05
def TK(t): return keys(t, [(T1, 1.15), (FLIP, 1.86), (T1 + 6, 6.0)], lambda u: u)
@FILM.scene(T1, "left", EMBER)
def switch(c, t):
    living(c, "10-cover", t - T1, 14, 0.45, 1.05); im = take("ane").at(TK(t)); k = spring(t - T1 - 0.1, 1.2, 6); z = keys(t, [(T1, 1.0), (FLIP - 0.2, 1.0), (FLIP + 0.5, 1.12)], ease_io)
    c.save(); c.translate(90, 120 + (1 - k) * 900); c.scale(z, z); W2, H2 = 880, 880 * 780 / 1080; sp = skia.Paint(AntiAlias=True, Color=skia.Color(10, 5, 2, 150)); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 26)); c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(4, 20, W2 - 8, H2), 34, 34), sp); c.clipRRect(skia.RRect.MakeRectXY(skia.Rect.MakeWH(W2, H2), 34, 34), True); c.drawRect(skia.Rect.MakeWH(W2, H2), paint("#FFFFFF")); q = 1.0 if TK(t) < 1.86 else 1029 / 1080; c.drawImageRect(im, skia.Rect.MakeXYWH(0, 0, 1080 * q, 780 * q), skia.Rect.MakeWH(W2, H2), SAMPLE, skia.Paint(AntiAlias=True), skia.Canvas.kStrict_SrcRectConstraint); c.restore()
    u = ease_io(prog(t, FLIP + 0.55, FLIP + 0.95)); v = lerp(180, 38.5, u); hh = 620 * v / 180; strip(c, 1130, 150, 120, 640, mix(SOIL, "#000000", 0.35), seed=4, shadow=1.0); strip(c, 1138, 780 - hh, 104, hh, mix(A, TEAL, u), seed=5, shadow=0.4); letters(c, f"{int(v + 0.5)} W", 1840, 550, 176, mix(CREAM, "#9BE4DC", u), 820, 1, "right", 1.0); draw_text(c, "indexing text, M3 Ultra", 1840, 640, 48, 620, CREAM, 1, "right"); draw_text(c, "the whole Mac, above idle", 1840, 706, 48, 620, CREAM, 1, "right")

# ---- the chip
T2 = C.cut("what"); MV = w("what", "moves") - 0.1; NE = w("what", "neural") - 0.15; _r = np.random.default_rng(3)
@FILM.scene(T2, "up", EMBER)
def what(c, t):
    strata(c, A, seed=23, t=t); k = spring(t - T2 - 0.1, 1.2, 6); ar = w("what", "arithmetic") - 1.4; zz = ease_io(prog(t, ar - 0.3, ar + 0.5))
    with cam(c, lerp(960, 1265, zz), lerp(540, 486, zz), lerp(1, 1.5, zz)):
        c.save(); c.translate(0, (1 - k) * 800); [strip(c, 420 + i * 98, y, 40, 60, KRAFT, seed=i, shadow=0.5) for i in range(11) for y in (76, 834)]; strip(c, 360, 116, 1200, 740, "#4A3B31", seed=3, shadow=1.5)
        gp, ne = prog(t, MV, MV + 0.7), smooth(prog(t, NE, NE + 0.3)); strip(c, 410, 166, 300, 300, "#6A5647", seed=5, shadow=0.5); draw_text(c, "CPU", 560, 340, 58, 700, CREAM, 1, "center"); strip(c, 410, 506, 560, 300, mix(A, "#6A5647", gp), seed=6, shadow=0.6); draw_text(c, "GPU", 690, 676, 70, 720, CREAM, 1, "center"); strip(c, 1020, 166, 490, 640, mix("#6A5647", GLOW, ne), seed=7, shadow=0.6 + ne); draw_text(c, "Neural Engine", 1265, 250, 58, 720, CREAM, 1, "center"); strip(c, 750, 166, 220, 300, "#5B493D", seed=8, shadow=0.4)
        for j in range(8):       # rows of multiply and add
            for i in range(8):
                a = 0.25 + 0.75 * ne * (0.5 + 0.5 * math.sin(t * 7 - (i + j) * 0.8)); x, y = 1060 + i * 52, 300 + j * 58; c.drawRect(skia.Rect.MakeXYWH(x, y, 42, 46), paint(mix("#4A3B31", "#BDF0EA", a * ne))); draw_text(c, "×+"[(i + j) % 2], x + 21, y + 35, 34, 700, "#1D3B38" if ne > 0.5 else "#6A5647", max(0.3, ne), "center")
        for i in range(14):      # the work, slips of paper crossing over
            u = ease_io(prog(t, MV + i * 0.05, MV + 0.9 + i * 0.05)); x0, y0, x1, y1 = 460 + (i % 7) * 70, 545 + (i // 7) * 190, 1090 + (i % 7) * 55, 330 + (i // 7) * 380
            if u < 1: c.save(); c.translate(lerp(x0, x1, u), lerp(y0, y1, u) - 120 * math.sin(math.pi * u)); c.rotate(20 * math.sin(i + u * 5)); strip(c, -26, -32, 52, 64, CREAM, seed=i, shadow=0.8, alpha=1 - prog(u, 0.9, 1)); text_block(c, -18, -20, 36, 4, SOIL, i, 11, 5); c.restore()
        c.restore()

T3 = C.cut("half")
@FILM.scene(T3, "left", GLOW)
def half(c, t):
    strata(c, A, seed=23, t=t); fr = w("half", "gpu") - 0.15; out = prog(t, fr - 0.15, fr + 0.1); m4 = w("half", "m4") - 0.35
    if out < 1:
        with layer(c, 1 - out) if out > 0 else plain():
            a0 = smooth(prog(t, T3 + 0.1, T3 + 0.4)); draw_text(c, "tokens a second", 480, 160, 54, 720, INK, a0); draw_text(c, "energy per million tokens", 1160, 160, 54, 720, INK, a0)
            # bench-v12, Nano: speed, then energy, GPU against Neural Engine, each bar when it is said
            for j, (mac, at, speed, energy, said) in enumerate([("M3 Ultra", T3 + 0.15, (80646, 41936), (2.26, 0.93), (w("half", "half") - 0.4, w("half", "energy") - 0.6)),
                                                               ("M4", m4, (12830, 23406), (2.32, 0.46), (w("half", "twice") - 0.3, w("half", "fifth") - 0.3))]):
                y = 190 + j * 390; draw_text(c, mac, 130, y + 50, 68, 780, EMBER, smooth(prog(t, at, at + 0.3)))
                for i, nm in enumerate(["GPU", "Neural Engine"]):
                    yy = y + 84 + i * 112; draw_text(c, nm, 130, yy + 60, 46, 620, SOIL, smooth(prog(t, at + 0.1, at + 0.4)))
                    for k, (x, room, vs, form) in enumerate([(480, 430, speed, "{:,}"), (1160, 410, energy, "{:.2f} kJ")]):
                        t0 = at + 0.15 + k * 0.15 if i == 0 else said[k]; g = ease_out(prog(t, t0, t0 + 0.55)); L = room * vs[i] / max(vs) * g
                        if g > 0: strip(c, x, yy, max(6, L), 90, [A, TEAL][i], seed=i + j * 2 + k * 4 + 3); draw_text(c, form.format(vs[i]), x + 22 + L, yy + 63, 50, 740, INK, clamp(g * 2 - 1))
    if out > 0:
        with layer(c, out) if out < 1 else plain():
            k = spring(t - fr, 1.25, 6); strip(c, 360, 190, 700 * k, 620 * k, mix("#6A5647", A, 0.25), seed=6, shadow=1.3); draw_text(c, "GPU", 710, 330, 90, 760, CREAM, clamp(k), "center"); set_type(c, ["Your GPU", "is free."], 1160, 460, 124, t, fr + 0.05, INK, EMBER, ("free",), shadow=0.35)
            for i, s in enumerate(["games", "video", "3D", "anything"]): label(c, s, 710, 400 + i * 96, t, w("half", "everything") - 0.3 + i * 0.13, 54, [CREAM, A][i % 2], INK, align="center", weight=690, rot=[-2, 1.5, -1, 2][i])

# ---- one program a length, one roll of weights
T4 = C.cut("shape"); T4B = w("shape", "builds") - 0.55; LEN = [32, 64, 128, 256, 512, 1024, 1344]
@FILM.scene(T4, "up", GLOW)
def shape(c, t): shot(c, "10-slots", t, start=T4, z=(1.0, 1.08), dur=6, speed=0.85); label(c, "every program has one fixed shape", 640, 940, t, w("shape", "fixed") - 0.1, 54, CREAM, INK, weight=700, rot=-1)
@FILM.scene(T4B, "left", GLOW)
def lengths(c, t):
    strata(c, A, seed=23, t=t); wt = w("shape", "one", 1) - 0.25; ft = w("shape", "every") + 0.3; xs = 170; txt = 90
    for i, n in enumerate(LEN):
        k = spring(t - T4B - 0.15 - i * 0.09, 1.3, 6); y = 120 + i * 88; L = 150 + 1000 * (n / 1344) ** 0.62; c.save(); c.translate((1 - k) * -1500, 0); hot = smooth(prog(t, ft + 0.5, ft + 0.7)) * (n == 128); strip(c, xs + 130, y, L, 66, mix("#6A5647", TEAL, 0.25 + 0.75 * hot), seed=i + 2); strip(c, xs + 140, y + 11, L - 20, 44, mix("#3A2E28", "#CFF3EF", hot * 0.9), seed=i + 9, shadow=0.0); draw_text(c, f"{n:,}", xs + 100, y + 49, 46, 700, INK, 1, "right"); c.restore()
    u = ease_io(prog(t, ft, ft + 0.6))
    if t > ft - 0.3: L = (150 + 1000 * (txt / 1344) ** 0.62) - 36; k = spring(t - ft + 0.3, 1.3, 6); x, y = lerp(980, xs + 146, u), lerp(311, 120 + 2 * 88 + 15, u); strip(c, x, y, L * k, 36, CREAM, seed=3, shadow=1 - 0.7 * u); draw_text(c, "a text of 90 tokens", 980 + 326, 344, 50, 620, SOIL, (1 - u) * clamp(k))
    if t > wt:
        k = spring(t - wt, 1.2, 6); c.save(); c.translate((1 - k) * 700, 0); strip(c, 1480, 210, 300, 420, A, seed=4, shadow=1.4); draw_text(c, "one set", 1630, 410, 54, 740, INK, 1, "center"); draw_text(c, "of weights", 1630, 474, 54, 740, INK, 1, "center"); c.restore()
        for i, n in enumerate(LEN): L = 150 + 1000 * (n / 1344) ** 0.62; string(c, [(1480, 420), (lerp(1480, xs + 130 + L, 0.5), 153 + i * 88 + 10), (xs + 135 + L, 153 + i * 88)], EMBER, 5, ease_out(prog(t, wt + 0.25 + i * 0.05, wt + 0.7 + i * 0.05)), 0.4)
    draw_text(c, "tokens", xs + 100, 760, 38, 560, SOIL, smooth(prog(t, T4B + 0.8, T4B + 1.1)), "right")

# ---- 16 bits: a square that does not fit, and the row scaled first
T5 = C.cut("sixteen"); _h = np.abs(_r.normal(0, 1, 15)) * 14 + 10; BIG = 6
@FILM.scene(T5, "up", GLOW)
def sixteen(c, t):
    strata(c, A, seed=23, t=t); of = w("sixteen", "overflows") - 0.15; so = w("sixteen", "so") - 0.1; sc = w("sixteen", "scaled") - 0.15; sq = w("sixteen", "squared") - 0.2; y0 = 800; top = 250; z = ease_io(prog(t, sc, sc + 0.8)); burst = ease_in(prog(t, of, of + 0.25)) * (1 - prog(t, so, so + 0.3))
    a = prog(t, T5 + 0.3, T5 + 0.6); c.drawRect(skia.Rect.MakeXYWH(170, top, 1580, 6), paint("#D8432F", a)); draw_text(c, "the most 16 bits can hold: 65,504", 1750, top - 24, 52, 700, "#B5311F", a, "right")
    for i in range(15):
        k = spring(t - T5 - 0.15 - i * 0.03, 1.3, 6); x = 180 + i * 105; h = _h[i] * 3.2 if i != BIG else 420; h *= lerp(1, 0.42, z); h2 = h * k + (900 * burst if i == BIG else 0); strip(c, x, y0 - h2, 78, h2, mix(mix(KRAFT, A, 1.0 if i == BIG else 0.25), "#D8432F", burst if i == BIG else 0), seed=i + 2, shadow=0.7)
    xb = 180 + BIG * 105 + 39; big = w("sixteen", "large") - 0.1; label(c, "23,900", xb, y0 - 530, t, big, 54, CREAM, INK, align="center", weight=720, out=of - 0.05)
    label(c, "23,900 squared is 571 million", xb + 440, 420, t, of + 0.15, 54, "#D8432F", CREAM, align="center", weight=720, out=so - 0.05, rot=-1); label(c, "divide the row by its largest", xb + 440, 420, t, sc, 54, TEAL, INK, align="center", weight=720, out=sq - 0.05); label(c, "1.0", xb, y0 - 295, t, sc + 0.7, 54, CREAM, INK, align="center", weight=720); label(c, "now it fits, and nothing is lost", xb + 440, 420, t, sq, 54, TEAL, INK, align="center", weight=720, rot=1)

T6 = C.cut("search")
@FILM.scene(T6, "left", GLOW)
def search(c, t):
    strata(c, A, seed=23, t=t); cp = w("search", "cpu") - 0.15; n = w("search", "16") - 0.15; b0 = T6 + 1.2; g0 = w("search", "question") - 0.1
    set_type(c, ["Search moves to the CPU."], W / 2, 200, 104, t, T6 + 0.2, INK, EMBER, ("cpu",), align="center", shadow=0.35)
    draw_text(c, "on an M4, a search while Omni is indexing", W / 2, 350, 54, 620, SOIL, smooth(prog(t, b0, b0 + 0.3)), "center")
    for i, (nm, v, col, t0) in enumerate([("GPU", 44.6, A, g0), ("Neural Engine", 15.8, TEAL, n - 0.1)]): g = ease_out(prog(t, t0, t0 + 0.6)); L = 920 * v / 44.6 * g; y = 440 + i * 180; a1 = smooth(prog(t, T6 + 0.8 + i * 0.2, T6 + 1.1 + i * 0.2)); draw_text(c, "indexing on the", 170, y + 48, 40, 600, SOIL, a1); draw_text(c, nm, 170, y + 104, 50, 700, INK, a1); strip(c, 530, y, max(6, L), 126, col, seed=i + 3) if g > 0 else None; letters(c, f"{round(v)} ms", 560 + L, y + 92, 88 if i == 0 else 110, INK, 780, clamp(g * 2 - 1), "left", 0.3)

T7 = C.cut("same")
@FILM.scene(T7, "up", GLOW)
def same(c, t):
    strata(c, A, seed=23, t=t); s = w("same", "scores") - 0.15; set_type(c, ["The results", "are as good."], 170, 220, 116, t, T7 + 0.2, INK, EMBER, ("good",), shadow=0.35)
    for i, (nm, v, col) in enumerate([("GPU", 0.914, A), ("Neural Engine", 0.917, TEAL)]): g = ease_out(prog(t, s + i * 0.15, s + 0.65 + i * 0.15)); y = 480 + i * 130; draw_text(c, nm, 170, y + 62, 44, 640, INK, smooth(g * 2)); strip(c, 490, y, max(6, 520 * v * g), 90, col, seed=i + 3) if g > 0 else None; draw_text(c, f"{v:.3f}", 510 + 520 * v * g, y + 63, 50, 720, INK, clamp(g * 2 - 1))
    a1 = smooth(prog(t, s + 0.5, s + 0.9)); draw_text(c, "mean reciprocal rank, 155 questions", 170, 800, 42, 620, SOIL, a1); draw_text(c, "NeurIPS workshop paper, arXiv 2608.05543", 170, 856, 42, 620, SOIL, a1); paper_page(c, 1250, 150, 560, t, w("same", "paper") - 0.5, rot=5)
T8 = C.cut("end")
@FILM.scene(T8, "left", GLOW)
def end(c, t): end_card(c, t, T8, "10", ["Search by meaning,", "for under half", "the energy."], "10-cover")
FILM.sound(FLIP, "switch", 1.0); FILM.sound(w("sixteen", "overflows") - 0.1, "thunk", 0.9)
