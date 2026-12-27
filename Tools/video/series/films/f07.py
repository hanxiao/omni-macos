# 07 Rewind your screen: a picture every five seconds, kept as video, read square by square, and what stays private.
from movie import Film
from kit import *
FILM = Film("07-screen"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); DAY = [f"pics/shots/{i:02d}.jpg" for i in range(1, 27)]; NIGHT = "#1E1A33"

@FILM.scene(0)
def hook(c, t):
    shot(c, "07-cover", t, still=0.3, z=(1.0, 1.12), dur=5)
    set_type(c, ["Rewind", "your screen."], 90, 250, 148, t, 0, CREAM, mix(A, "#FFFFFF", 0.45), ("screen",), lead=0.98, still=True)

# ---- a day's strip: a picture at every tick, nothing at the ticks where nothing changed
T1 = C.cut("keep"); GO = w("keep", "keeps") - 0.15; SAME = w("keep", "nothing") - 0.1; STEP = 0.62; PITCH = 560
def filmstrip(c, x0, x1, y, h): strip(c, x0, y - h / 2 - 46, x1 - x0, h + 92, "#2A2344", seed=4, rough=0.8); [c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x, y + s * (h / 2 + 24) - 11, 24, 22), 5, 5), paint("#0F0C1E")) for x in range(int(x0) + 14, int(x1), 52) for s in (-1, 1)]
@FILM.scene(T1, "left", A)
def keep(c, t):
    strata(c, A, seed=14, t=t); n = (t - GO) / STEP; order = [0, 1, 6, 8, 9, 11, 12, 14, 14, 14, 14, 14, 14, 14]; still_ = int((SAME - GO) / STEP) + 1; pan = max(0.0, min(n, still_ + 0.0) - 1.6) * PITCH; y = 430
    k = spring(t - T1 - 0.1, 1.2, 6); c.save(); c.translate(-pan + (1 - k) * -1800, 0); filmstrip(c, -200, 9000, y, 304)
    for i in range(int(max(0, n + 1)) if t > GO else 0):
        if i >= still_ + 0: break
        g = spring(t - GO - i * STEP, 1.5, 7); c.save(); c.translate(180 + i * PITCH + 250, y); c.scale(g, g); im = small(DAY[order[min(i, 13)]], 800); c.drawImageRect(im, skia.Rect.MakeXYWH(-262, -147, 524, 295), SAMPLE, skia.Paint(AntiAlias=True)); f = clamp(1 - (t - GO - i * STEP) / 0.18)
        if f > 0: c.drawRect(skia.Rect.MakeXYWH(-262, -147, 524, 295), paint("#FFFFFF", f))
        c.restore()
    c.restore()
    u = (n % 1) if t > GO else 0; cx, cy, r = 960, 790, 78; idle = t > SAME; disc(c, cx, cy, r + 20, CREAM, seed=6)      # the clock: once round is five seconds
    p = skia.Path(); p.addArc(skia.Rect.MakeXYWH(cx - r, cy - r, 2 * r, 2 * r), -90, 359.5 * u); c.drawPath(p, paint(mix(A, KRAFT, 0.6 * idle), 1, Style=skia.Paint.kStroke_Style, StrokeWidth=17, StrokeCap=skia.Paint.kRound_Cap)); draw_text(c, "5 s", cx, cy + 20, 56, 760, INK, 1, "center")
    label(c, "a picture every five seconds", 1090, 762, t, w("keep", "every") - 0.1, 52, CREAM, INK, weight=690, out=w("keep", "when") - 0.05); label(c, "nothing changed, nothing kept", 1090, 762, t, w("keep", "changed"), 52, A, CREAM, weight=690)

T2 = C.cut("scrub")
SCRUB = Stage("scrub", "shots/07-cover.jpg", T2, tmap=[(T2, 0.5), (T2 + 3.7, 7.4)], look=[(T2, (640, 400, 1.0)), (T2 + 3.7, (640, 430, 1.12))])
@FILM.scene(T2, "up", A)
def scrub(c, t): SCRUB.draw(c, t)
T3 = C.cut("search")
FIND = Stage("shotfind", "shots/07-cover.jpg", T3, tmap=[(T3, 0.55), (T3 + 1.7, 2.5), (T3 + 5.2, 7.2)], look=[(T3, (640, 400, 1.0)), (T3 + 0.4, (985, 40, 3.0)), (T3 + 1.8, (985, 40, 3.0)), (T3 + 3.0, (640, 400, 1.0)), (T3 + 5.4, (640, 380, 1.15))])
@FILM.scene(T3, "left", A)
def search(c, t): FIND.draw(c, t)

# ---- two shots, and only the difference between them
T4 = C.cut("video")
@FILM.scene(T4, "up", A)
def video(c, t):
    strata(c, A, seed=14, t=t); ch = w("video", "only") - 0.1; few = w("video", "shot") - 0.1; s = ease_io(prog(t, ch, ch + 0.6)); n = 5; ww, hh = 296, 330
    for i in range(n):       # a page being typed: the first shot whole, and of the others only the new line
        x = 170 + i * 322; g = spring(t - T4 - 0.1 - i * 0.08, 1.25, 6); c.save(); c.translate(x, 150 + (1 - g) * 800); strip(c, 0, 0, ww, hh, mix("#FFFFFF", mix(A, CREAM, 0.72), s * (i > 0)), seed=i + 2, shadow=1 - 0.6 * s * (i > 0)); draw_text(c, "Notes", 28, 56, 34, 700, INK, 1 if i == 0 else 1 - s)
        for r in range(3 + i):
            new = i and r == 2 + i; a = 1 if i == 0 or new else 1 - s; q = [230, 205, 240, 190, 225, 215, 170][r]
            if new: strip(c, 18, 78 + r * 36 - 4, q + 24, 28, mix("#FFFFFF", A, 0.25 + 0.75 * s), seed=r + 5, shadow=0.6 * s, texture=0.2)
            if a > 0: c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(28, 78 + r * 36 + 3, q, 14), 7, 7), paint(CREAM if new and s > 0.5 else SOIL, a * 0.85))
        c.restore()
    label(c, "the first one whole", 170, 540, t, ch - 0.5, 44, CREAM, INK, weight=680); label(c, "then only the new line", 640, 540, t, ch + 0.2, 44, A, CREAM, weight=680)
    d = t - few
    if d > 0:       # measured: docs/screenshots.md, a stretch of typing
        big, sm = 103, 5; g = ease_out(prog(t, few, few + 0.5)); g2 = ease_out(prog(t, few + 0.35, few + 0.8)); strip(c, 170, 720, 1250 * g, 74, mix(A, CREAM, 0.45), seed=8); draw_text(c, f"a shot kept as a picture, {big} KB", 200, 770, 42, 640, INK, g); strip(c, 170, 826, max(8, 1250 * sm / big * g2), 74, A, seed=9); draw_text(c, f"the same shot as video while typing, {sm} KB", 190 + 1250 * sm / big, 876, 42, 640, INK, g2)

# ---- read a square at a time, the squares overlapping
T5 = C.cut("read"); SQ = [(i, j) for j in range(2) for i in range(3)]
@FILM.scene(T5, "left", A)
def read(c, t):
    strata(c, A, seed=14, t=t); im = picture(DAY[0], 1920); go = w("read", "one") - 0.15; end = w("read", "small") - 0.1; small_ = w("read", "small") - 0.15; k = spring(t - T5 - 0.1, 1.2, 6); zz = ease_io(prog(t, small_, small_ + 0.8)); WW, HH = 1440, 810; x0, y0 = 240, 60
    with cam(c, lerp(960, x0 + WW * 0.705, zz), lerp(540, y0 + HH * 0.36, zz), lerp(1.0, 2.9, zz)):
        c.save(); c.translate(0, (1 - k) * 900); strip(c, x0 - 8, y0 - 8, WW + 16, HH + 16, "#FFFFFF", seed=3, shadow=1.3); c.drawImageRect(im, skia.Rect.MakeXYWH(x0, y0, WW, HH), SAMPLE, skia.Paint(AntiAlias=True)); u = (t - go) / (end - go) * 6; S = 560
        if u > 0:
            for n, (i, j) in enumerate(SQ):
                a = clamp(u - n) * (1 - 0.0); x, y = x0 + i * (WW - S) / 2, y0 + j * (HH - S)
                if a <= 0: continue
                on = 1 if n <= u < n + 1 else 0; al = (0.9 * on + 0.30 * (1 - on)) * (1 - zz); c.drawRect(skia.Rect.MakeXYWH(x, y, S, S), paint(A, al * 0.30)); c.drawRect(skia.Rect.MakeXYWH(x, y, S, S), paint(A, al, Style=skia.Paint.kStroke_Style, StrokeWidth=9))
        c.restore()
    label(c, "one square at a time, overlapping", W / 2, 925, t, go, 54, A, CREAM, align="center", weight=720, out=small_ - 0.05, rot=-1); label(c, "small print is read too", W / 2, 925, t, small_ + 0.4, 54, CREAM, INK, align="center", weight=720, rot=1)

T6 = C.cut("part")
REG = Stage("region", "shots/07-cover.jpg", T6, tmap=[(T6, 0.7), (w("part", "over"), 1.2), (T6 + 9, 7.0)], look=[(T6, (640, 400, 1.0)), (w("part", "part"), (520, 260, 1.5)), (T6 + 9, (520, 260, 1.6))])
@FILM.scene(T6, "up", A)
def part(c, t):
    REG.draw(c, t); [label(c, s, 1290, 420 + i * 130, t, t0, 62, [CREAM, CREAM, A][i], [INK, INK, CREAM][i], weight=720, rot=[-1.5, 1, -1][i]) for i, (s, t0) in enumerate([("Find Similar", w("part", "search") - 0.1), ("Copy", w("part", "copy") - 0.1), ("Transcribe", w("part", "turn") - 0.05)])]

T7 = C.cut("yours")
@FILM.scene(T7, "left", A)
def yours(c, t):
    shot(c, "07-curtain", t, start=T7, z=(1.0, 1.10), dur=9.5, speed=0.7); [label(c, s, 90, 70 + i * 104, t, t0, 56, [A, CREAM, CREAM, A][i], [CREAM, INK, INK, CREAM][i], weight=710, rot=[-1.2, 0.8, -0.8, 1][i]) for i, (s, t0) in enumerate([("off until you turn it on", w("yours", "off") - 0.1), ("leave any app out", w("yours", "choose") - 0.1), ("never a locked screen", w("yours", "locked") - 0.1), ("gone after 30 days", w("yours", "30") - 0.1)])]
T8 = C.cut("end")
@FILM.scene(T8, "up", A)
def end(c, t): end_card(c, t, T8, "07", ["Go back to", "what you saw,", "only on your Mac."], "07-cover")
for _i in range(int((SAME - GO) / STEP) + 1): FILM.sound(GO + _i * STEP, "shutter", 0.55)
