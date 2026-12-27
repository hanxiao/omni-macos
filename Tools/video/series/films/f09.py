# 09 One search, every Mac: the six digits, what travels, the three ways there, and a Mac that is asleep.
from movie import Film
from kit import *
FILM = Film("09-linked"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); DEEP = "#2C5C8F"; P = "pics/photos/"; CODE = "234991"

@FILM.scene(0)
def hook(c, t):
    shot(c, "09-cover", t, still=0.3, z=(1.0, 1.10), dur=4)
    set_type(c, ["One search.", "Every Mac."], W / 2, 250, 156, t, 0, CREAM, "#FFE3A8", ("every",), lead=1.0, align="center", still=True)

# ---- the two sheets, as the app draws them: one shows six digits, the other takes them
T1 = C.cut("link"); BOTH = w("link", "one") - 0.35
def dialog(c, name, x, y, k):
    im = picture(f"pics/link/{name}.png", 2560); s = 0.98; ww, hh = 842 * s, 356 * s; c.save(); c.translate(x, y + (1 - k) * 700); strip(c, -14, -14, ww + 28, hh + 28, "#FFFFFF", seed=len(name), shadow=1.4, texture=0.1); c.save(); c.clipRRect(skia.RRect.MakeRectXY(skia.Rect.MakeWH(ww, hh), 44, 44), True); c.drawImageRect(im, skia.Rect.MakeXYWH(860, 621, 842, 356), skia.Rect.MakeWH(ww, hh), SAMPLE, skia.Paint(AntiAlias=True), skia.Canvas.kStrict_SrcRectConstraint); c.restore(); return s
@FILM.scene(T1, "up", DEEP)
def link(c, t):
    strata(c, A, seed=20, t=t); d = t - T1; s = dialog(c, "code", 90, 330, spring(d - 0.1, 1.2, 6)); c.restore(); dialog(c, "ask", 1000, 330, spring(d - 0.25, 1.2, 6)); t0 = w("link", "six") - 0.3
    for i, x in enumerate((1020, 1120, 1220, 1337, 1437, 1536)):
        if t > t0 + i * 0.16: q = spring(t - t0 - i * 0.16, 1.5, 8); c.save(); c.translate((x - 860) * s, (789 - 621) * s); c.scale(q, q); strip(c, -40, -54, 80, 108, mix("#FFFFFF", A, 0.35), seed=i, shadow=0.3, texture=0.1); draw_text(c, CODE[i], 0, 20, 60, 700, INK, 1, "center"); c.restore()
    c.restore(); draw_text(c, "Mac Studio", 500, 260, 54, 700, INK, smooth(prog(d, 0.3, 0.6)), "center"); draw_text(c, "MacBook Pro", 1410, 260, 54, 700, INK, smooth(prog(d, 0.45, 0.75)), "center")
FIND = Stage("L1", "shots/09-cover.jpg", BOTH, enter="zoom", tmap=[(BOTH, 1.6), (BOTH + 1.6, 4.9), (BOTH + 4, 8.0)], look=[(BOTH, (820, 140, 1.3)), (BOTH + 0.9, (820, 140, 1.3)), (BOTH + 1.9, (640, 330, 1.2))])
@FILM.scene(BOTH)
def both(c, t): FIND.draw(c, t); label(c, "both Macs, one list", W / 2, 930, t, w("link", "both") - 0.1, 58, A, INK, align="center", weight=720, rot=-1)

# ---- Macs cut from paper
def mac(c, x, y, s=1.0, name="", im=None, k=1.0, dark=False):
    c.save(); c.translate(x, y + (1 - k) * 600); c.scale(s, s); strip(c, -190, -270, 380, 250, "#4A3B31", seed=3, shadow=1.1, rough=1.0); c.drawRect(skia.Rect.MakeXYWH(-172, -253, 344, 215), paint("#1D1713" if dark else "#DCEBF7"))
    if im: h = 344 * im.height() / im.width(); c.save(); c.clipRect(skia.Rect.MakeXYWH(-172, -253, 344, 215)); c.drawImageRect(im, skia.Rect.MakeXYWH(-172, -253, 344, h), SAMPLE, skia.Paint(AntiAlias=True)); c.restore()
    strip(c, -236, -22, 472, 30, KRAFT, seed=5, shadow=0.9, rough=1.0); c.restore()
    if name: draw_text(c, name, x, y + 66 * s, round(44 * s), 640, INK, clamp(k), "center")
def stack(c, x, y, seed, k=1.0, hot=0.0): [strip(c, x - 90 + (i % 2) * 6, y - i * 26 * k, 180, 22, mix(mix(CREAM, KRAFT, 0.3 + 0.1 * (i % 3)), A, hot * (1 if i in (1, 4) else 0.15)), seed=seed + i, shadow=0.5) for i in range(6)]
def card(c, x, y, rot, s, color=CREAM, size=54): c.save(); c.translate(x, y); c.rotate(rot); q = text_width(s, size, 640) + 48; strip(c, -q / 2, -46, q, 92, color, seed=len(s), shadow=1.1); draw_text(c, s, 0, 19, size, 640, INK, 1, "center"); c.restore()
T2 = C.cut("each")
@FILM.scene(T2, "left", DEEP)
def each(c, t):
    strata(c, A, seed=20, t=t); k, k2 = spring(t - T2 - 0.1, 1.2, 6), spring(t - T2 - 0.22, 1.2, 6); own = w("each", "each") + 0.15; chip = w("each", "own", 1); q, a, f, o = w("each", "question") - 0.35, w("each", "answers") - 0.45, w("each", "file") - 0.1, w("each", "open") - 0.1; hot = smooth(prog(t, own, own + 0.4))
    mac(c, 440, 620, 1.25, "Mac Studio", None, k); mac(c, 1480, 620, 1.25, "MacBook Pro", None, k2); stack(c, 440, 520, 3, 1, hot); stack(c, 1480, 520, 9, 1, hot)
    for x in (440, 1480): label(c, "its own index", x, 180, t, own + 0.1, 44, CREAM, INK, align="center", weight=680, out=q - 0.1)
    if q < t < f: u = ease_io(prog(t, q, q + 0.75)); card(c, lerp(560, 1340, u), 400 - 150 * math.sin(math.pi * u), -4 + 8 * u, "snowy mountains by a lake", mix(CREAM, A, 0.35)) if u < 1 else None
    if a < t < f + 0.3:
        for i in range(3): u = ease_io(prog(t, a + i * 0.1, a + 0.75 + i * 0.1)); card(c, lerp(1340, 640 + i * 20, u), 350 + i * 84 - 140 * math.sin(math.pi * u) * (1 - i * 0.2), 5 - 8 * u, ["IMG_2097, 76%", "IMG_2094, 63%", "IMG_2092, 61%"][i], CREAM, 46) if u > 0 else None
    if t > f:
        g = spring(t - f, 1.3, 6); u = ease_io(prog(t, o, o + 0.8)); bubble_thumb(c, small(P + "../link/peak.jpg", 700), lerp(1480, 440, u), 370 - 190 * math.sin(math.pi * u), lerp(250, 330, u) * g, lerp(3, -2, u), shadow=1.4)
    label(c, "the file stays there", 1480, 760, t, f + 0.1, 46, CREAM, INK, align="center", weight=690, out=o - 0.05); label(c, "until you open it", 440, 760, t, o + 0.3, 46, A, INK, align="center", weight=690)

# ---- why six digits
T3 = C.cut("proof")
def scr(i): return take("L1").at([9.0, 0.5][i])
def digits(c, x, y, s, k, col): [strip(c, x - 186 + i * 62 + (12 if i > 2 else 0), y - 42 * k, 54, 84 * k, col, seed=i + 2, shadow=0.7) or draw_text(c, s[i], x - 159 + i * 62 + (12 if i > 2 else 0), y + 20, 54, 720, INK, clamp(k), "center") for i in range(6)]
@FILM.scene(T3, "up", DEEP)
def proof(c, t):
    strata(c, A, seed=20, t=t); mid = w("proof", "nobody") - 0.15; key = w("proof", "after") - 0.15; k = spring(t - T3 - 0.1, 1.2, 6); m = spring(t - mid, 1.2, 6) * (1 - ease_in(prog(t, key - 0.35, key))); mac(c, 400, 640, 1.1, "Mac Studio", scr(1), k); mac(c, 1520, 640, 1.1, "MacBook Pro", scr(1), k); bad = t > mid + 0.35 and t < key - 0.1
    if t < key + 0.1:
        digits(c, 400, 260, CODE, spring(t - T3 - 0.4, 1.3, 6), CREAM); digits(c, 1520, 260, "807342" if bad else CODE, spring(t - (mid + 0.35 if bad else T3 + 0.55), 1.3, 6), "#F0A999" if bad else CREAM)
    if m > 0.02:
        string(c, [(640, 500), (800, 480), (960, 500)], "#8A6A4E", 7, clamp(m)); string(c, [(1280, 500), (1120, 480), (960, 500)], "#8A6A4E", 7, clamp(m)); c.save(); c.translate(960, 520 + (1 - m) * 500); disc(c, 0, -80, 78, "#3A2E28", seed=5); strip(c, -120, -16, 240, 190, "#3A2E28", seed=6, rough=4); [c.drawCircle(x, -86, 10, paint(CREAM)) for x in (-24, 24)]; c.restore()
        label(c, "somebody in between: the digits differ", W / 2, 850, t, mid + 0.6, 50, "#D8432F", CREAM, align="center", weight=700, out=key - 0.3, rot=-0.8)
    if t > key:
        u = ease_io(prog(t, key + 0.25, key + 1.05)); string(c, [(640, 520), (960, 480), (1280, 520)], DEEP, 9, ease_out(prog(t, key, key + 0.5)))
        for x0, x1, col in ((400, 1520, A), (1520, 400, "#E9B44C")): x = lerp(x0, x1, u); y = 250 - 120 * math.sin(math.pi * u) * (1 if x0 < x1 else -0.8); c.save(); c.translate(x, y); g = spring(t - key, 1.4, 6); c.scale(g, g); keyshape(c, col); c.restore()
        label(c, "each keeps the other's key", W / 2, 850, t, w("proof", "knows") - 0.1, 56, A, INK, align="center", weight=720); label(c, "TLS 1.3", W / 2, 560, t, key + 0.6, 44, CREAM, INK, align="center", weight=680)
def keyshape(c, col):
    p = skia.Path(); p.addCircle(-52, 0, 44); p.addRect(skia.Rect.MakeXYWH(-14, -11, 122, 22)); p.addRect(skia.Rect.MakeXYWH(62, 8, 18, 30)); p.addRect(skia.Rect.MakeXYWH(90, 8, 18, 24)); h = skia.Path(); h.addCircle(-58, 0, 17); sheet(c, skia.Op(skia.Simplify(p), h, skia.kDifference_PathOp), col)

# ---- the three ways
T4 = C.cut("wifi")
def waves(c, x, y, t, side):
    for i in range(3): a = 0.5 + 0.5 * math.sin(t * 5 - i * 1.1); p = skia.Path(); r = 60 + i * 46; p.addArc(skia.Rect.MakeXYWH(x - r, y - r, 2 * r, 2 * r), -38 if side > 0 else 142, 76); c.drawPath(p, paint(DEEP, 0.25 + 0.7 * a, Style=skia.Paint.kStroke_Style, StrokeWidth=15, StrokeCap=skia.Paint.kRound_Cap))
@FILM.scene(T4, "left", DEEP)
def wifi(c, t):
    strata(c, A, seed=20, t=t); no = w("wifi", "no") - 0.05; go = w("wifi", "talk") - 0.2; k = spring(t - T4 - 0.1, 1.2, 6); u = ease_io(prog(t, w("wifi", "near") - 0.1, w("wifi", "near") + 0.6)); xa, xb = lerp(360, 560, u), lerp(1560, 1360, u); mac(c, xa, 680, 1.2, "", scr(0) if t > go + 0.6 else scr(1), k); mac(c, xb, 680, 1.2, "", scr(1), k); r = 1 - ease_in(prog(t, w("wifi", "two") - 0.2, w("wifi", "two") + 0.3)); q = spring(t - T4 - 0.3, 1.2, 6) * r
    if q > 0.01:
        c.save(); c.translate(960, 250 - (1 - r) * 500); c.scale(q, q); strip(c, -150, 0, 300, 74, SOIL, seed=4); [strip(c, x, -100, 14, 104, SOIL, seed=5, shadow=0.6) for x in (-110, 96)]; [c.drawCircle(-90 + i * 36, 38, 8, paint("#D8432F")) for i in range(4)]; c.restore(); label(c, "no network in common", 960, 380, t, no + 0.5, 48, CREAM, INK, align="center", weight=690, out=w("wifi", "two") - 0.1)
    if t > go: waves(c, xa + 250, 470, t, 1); waves(c, xb - 250, 470, t, -1)
    label(c, "directly, over Wi-Fi", 960, 860, t, w("wifi", "directly") - 0.1, 58, A, INK, align="center", weight=720, rot=-1)
T5 = C.cut("relay")
@FILM.scene(T5, "up", DEEP)
def relay(c, t): shot(c, "09-relay", t, start=T5, z=(1.0, 1.08), dur=8, speed=0.72); label(c, "through a third Mac of yours", 110, 880, t, w("relay", "third") - 0.1, 56, CREAM, INK, weight=700, rot=-1); label(c, "it can read none of it", 1080, 880, t, w("relay", "read") - 0.1, 56, A, INK, weight=720, rot=1)
T6 = C.cut("best")
@FILM.scene(T6, "left", DEEP)
def best(c, t):
    strata(c, A, seed=20, t=t); go = w("best", "every") - 0.3; win = w("best", "fastest") - 0.15; dur = [1.0, 0.62, 1.55]
    for i, s in enumerate(["the same network", "direct Wi-Fi", "through a Mac of yours"]):
        y = 230 + i * 250; k = spring(t - T6 - 0.1 - i * 0.07, 1.25, 6); hot = smooth(prog(t, win, win + 0.3)) * (i == 1); a = 1 - 0.55 * smooth(prog(t, win, win + 0.3)) * (i != 1)
        with layer(c, a) if a < 1 else plain():
            c.save(); c.translate((1 - k) * -1800, 0); draw_text(c, s, 170, y - 62, 46, 660, INK); strip(c, 160, y, 1600, 40 + 10 * hot, mix("#E3D8C2", A, hot), seed=i + 3, shadow=0.8); [disc(c, x, y + 20, 38, SOIL, seed=2) for x in (170, 1750)]
            if i == 2: disc(c, 960, y + 20, 38, KRAFT, seed=3)
            c.restore(); v = (t - go) / dur[i] % 2
            if t > go: x = lerp(170, 1750, ease_io(v if v < 1 else 2 - v)); disc(c, x, y + 20, 28, DEEP if i != 1 else "#E4674E", seed=4)
    label(c, "timed, then the fastest", W / 2, 900, t, win, 56, A, INK, align="center", weight=720, rot=-1)
T7 = C.cut("asleep")
@FILM.scene(T7, "up", DEEP)
def asleep(c, t): shot(c, "09-sleep", t, start=T7, z=(1.0, 1.08), dur=5); label(c, "asleep? The search goes on", 100, 900, t, w("asleep", "search") - 0.1, 58, CREAM, INK, weight=710, rot=-1)
T8 = C.cut("end")
@FILM.scene(T8, "left", DEEP)
def end(c, t): end_card(c, t, T8, "09", ["One search,", "all of your Macs."], "09-cover")
for _i in range(6): FILM.sound(w("link", "six") - 0.3 + _i * 0.16, "key", 0.8)
