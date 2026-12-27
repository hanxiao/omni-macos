# 03 No vector database: a second copy of the index, one bit a number, read whole for every question.
from movie import Film
from kit import *
FILM = Film("03-onebit"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n)
DARK = "#4A3626"

@FILM.scene(0)
def hook(c, t):
    none = w("hook", "omni"); shot(c, "03-cover", t, still=0.35, z=(1.0, 1.12), dur=6, speed=0.9)
    set_type(c, ["No", "vector", "database."], 96, 330, 196, t, 0, CREAM, A, ("database",), lead=0.98, still=True)

T1 = C.cut("why")
@FILM.scene(T1, "left", SOIL)
def why(c, t):
    shot(c, "03-web", t, start=T1, z=(1.04, 1.16), dur=9, speed=0.85)
    label(c, "a graph over every file", 90, 90, t, w("why", "graph") - 0.1, 56, CREAM, INK, weight=700, rot=-1.5)
    label(c, "save a file, mend the graph", 90, 205, t, w("why", "repaired") - 0.1, 56, A, INK, weight=700, rot=1)

# ---- a passage, its numbers, turned until they are even, and only their signs kept
T2 = C.cut("copy"); N = 28; _r = np.random.default_rng(12)
BEFORE = _r.normal(0, 1, N) * np.exp(-np.arange(N) / 6.5) * 2.4 + _r.normal(0, 0.10, N); BEFORE = BEFORE[_r.permutation(N)]
AFTER = np.where(_r.random(N) < 0.5, -1, 1) * _r.uniform(0.85, 1.15, N); AFTER *= np.linalg.norm(BEFORE) / np.linalg.norm(AFTER)
_an = math.acos(float(BEFORE @ AFTER / (BEFORE @ BEFORE)))
def TURNED(u): return (math.sin((1 - u) * _an) * BEFORE + math.sin(u * _an) * AFTER) / math.sin(_an)      # a real rotation: the length stays, the weight spreads
def tiles_at(i, x0=250, pitch=51): return x0 + i * pitch
@FILM.scene(T2, "up")
def copy(c, t):
    strata(c, A, seed=3, t=t); cy = 560
    tiny = w("copy", "tiny"); num = w("copy", "list") - 0.1; rot = w("copy", "rotate"); keep = w("copy", "keep"); sg = w("copy", "signs")
    # the index and its small copy
    out = ease_in(prog(t, w("copy", "each") - 0.35, w("copy", "each")))
    if out < 1:
        with layer(c, 1 - out):
            k = spring(t - T2 - 0.2, 1.2, 6); q = spring(t - tiny + 0.1, 1.3, 6)
            for j in range(7): strip(c, 500 + j * 3, 330 + 440 - j * 60 * k - 40, 560, 66, mix(CREAM, KRAFT, 0.25 + 0.06 * (j % 3)), seed=j + 1)
            letters(c, "the index", 780, 880, 54, INK, 700, clamp(k), "center", 0)
            if q > 0: strip(c, 1290, 746 - 8 * q, 180 * q, 30, A, seed=9); letters(c, "its copy", 1380, 880, 54, INK, 700, clamp(q), "center", 0)
        return
    d = t - w("copy", "each") + 0.05; k = spring(d, 1.2, 6)      # one passage
    lift = ease_io(prog(t, num - 0.1, num + 0.5)); py = lerp(cy - 110, 150, lift)
    c.save(); c.translate(960, py + 110); c.rotate((1 - k) * 8 - 1); strip(c, -330, -96, 660, 192, "#FFFFFF", seed=4); text_block(c, -290, -56, 580, 5, SOIL, 3, 29, 10); c.restore()
    u = smooth(prog(t, rot + 0.1, keep - 0.25)); s = ease_io(prog(t, keep + 0.1, sg + 0.35)); a = prog(t, num, num + 0.2)
    if a > 0:
        c.drawRect(skia.Rect.MakeXYWH(tiles_at(0) - 34, cy + 148, N * 51 + 20, 3), paint(DARK, 0.35 * a * (1 - s)))
        now = TURNED(u)
        for i in range(N):
            dd = t - num - i * 0.022
            if dd <= 0: continue
            g = spring(dd, 1.4, 6); v = now[i]; v = lerp(v, 0.30 * np.sign(AFTER[i]), s); x = tiles_at(i); col = A if v > 0 else DARK
            hgt = max(5, abs(v) * 170 * g); top = cy + 150 - hgt if v > 0 else cy + 150
            top = lerp(top, cy + 150 - 22, s); hgt = lerp(hgt, 44, s); strip(c, x - 20, top, 40, hgt, col, seed=i, shadow=0.6, rough=1.0)
        if 0 < u < 1 or (rot < t < keep):   # the turn itself
            ang = u * 200; c.save(); c.translate(1720, cy + 150); c.rotate(ang); p = skia.Path(); p.addArc(skia.Rect.MakeXYWH(-52, -52, 104, 104), 20, 290); c.drawPath(p, paint(TEAL_INK, 1, Style=skia.Paint.kStroke_Style, StrokeWidth=12, StrokeCap=skia.Paint.kRound_Cap)); q = skia.Path(); e = math.radians(310); ex, ey = 52 * math.cos(e), 52 * math.sin(e); q.moveTo(ex + 26, ey - 4); q.lineTo(ex - 20, ey - 16); q.lineTo(ex - 2, ey + 28); q.close(); c.drawPath(q, paint(TEAL_INK)); c.restore()
    label(c, "768 numbers", 250, 890, t, num + 0.5, 50, CREAM, INK, out=rot - 0.05, weight=680)
    label(c, "turned, so each one counts the same", 250, 890, t, rot + 0.3, 50, CREAM, INK, out=keep - 0.05, weight=680)
    label(c, "only plus or minus is kept", 250, 890, t, keep + 0.2, 50, A, INK, weight=700)

T3 = C.cut("bit")
@FILM.scene(T3)
def bit(c, t):
    strata(c, A, seed=3, t=t); u = ease_io(prog(t, T3, T3 + 0.7)); cy = 710; six = w("bit", "sixteenth")
    sh = ease_io(prog(t, six - 0.6, six + 0.1))
    for i in range(N):
        x = lerp(tiles_at(i), 800 + (i % 7) * 48 - 0, sh * 0) ; y = lerp(cy, 420, u); pop = 1 + 0.35 * math.exp(-((t - w("bit", "plus") - i * 0.03) * 7) ** 2) * (AFTER[i] > 0) + 0.35 * math.exp(-((t - w("bit", "minus") - i * 0.03) * 7) ** 2) * (AFTER[i] < 0)
        strip(c, x - 20 * pop, y - 22 * pop, 40 * pop, 44 * pop, A if AFTER[i] > 0 else DARK, seed=i, shadow=0.6, rough=1.0); draw_text(c, "+" if AFTER[i] > 0 else "−", x, y + 13, 36, 800, INK if AFTER[i] > 0 else CREAM, u, "center")
    label(c, "one bit each", 960, 520, t, w("bit", "one") - 0.1, 58, A, INK, align="center", weight=720)
    k = spring(t - six + 0.45, 1.2, 6)
    if k > 0:      # drawn to scale: the full numbers above, one bit each below
        strip(c, 250, 700, 1420 * k, 120, mix(CREAM, KRAFT, 0.45), seed=7); draw_text(c, "16 bits a number", 290, 775, 44, 640, INK, clamp(k * 2 - 1)); strip(c, 250, 850, 1420 / 16 * k, 120, A, seed=8); draw_text(c, "1 bit", 365, 925, 44, 640, INK, clamp(k * 2 - 1))
        letters(c, "1/16", 1670, 960, 130, INK, 780, clamp(k), "right", 0.3)

# ---- the whole copy read: every row against the question
T4 = C.cut("scan"); COLS, ROWS = 46, 24; _g = np.random.default_rng(5); GRID = _g.random((ROWS, COLS)) < 0.5; Q = _g.random(COLS) < 0.5
BEST = [4, 11, 17, 20]
for n, b in enumerate(BEST): GRID[b] = np.where(_g.random(COLS) < [0.93, 0.86, 0.9, 0.84][n], Q, GRID[b])
SAME = (GRID == Q).sum(1)
def wall(c, t, y0, u, fade=1.0, skip=()):
    px, py, s = 33, 33, 27; x0 = 150; pa, pb, pc = skia.Path(), skia.Path(), skia.Path(); r = u * (ROWS + 1)
    for j in range(ROWS):
        if j in skip: continue
        for i in range(COLS):
            q = skia.Rect.MakeXYWH(x0 + i * px, y0 + j * py, s, s); (pc if j < r and j > r - 1.6 and GRID[j, i] == Q[i] else pa if GRID[j, i] else pb).addRect(q)
    for p, col, a in ((pa, A, 0.92), (pb, "#5A4331", 1.0), (pc, "#FFF6DF", 1.0)): c.drawPath(p, paint(col, a * fade))
@FILM.scene(T4, "left", DARK)
def scan(c, t):
    fill(c, "#2B1E15"); d = t - T4; go, end = w("scan", "whole") - 0.2, w("scan", "skipped") + 0.05; u = clamp((t - go) / (end - go)); y0 = 210; z = lerp(1.05, 1.0, smooth(d / 3))
    with cam(c, W / 2, H / 2, z):
        wall(c, t, y0, u); k = spring(t - w("scan", "question") + 0.15, 1.2, 6); r = u * (ROWS + 1)
        qy = 105 if u <= 0 else lerp(105, 105, 1)
        if k > 0:
            c.save(); c.translate(0, (1 - k) * -200); strip(c, 130, 84, COLS * 33 + 34, 70, CREAM, seed=6)
            for i in range(COLS): c.drawRect(skia.Rect.MakeXYWH(150 + i * 33, 105, 27, 27), paint(A if Q[i] else "#5A4331"))
            c.restore()
        if 0 < u < 1: c.drawRect(skia.Rect.MakeXYWH(140, y0 + (r - 0.6) * 33 - 6, COLS * 33 + 14, 40), paint("#FFF1CC", 0.20)); glow(c, 900, y0 + r * 33, 520, A, 0.10)
        for j in range(ROWS):       # how many signs agree
            if j < r - 0.5: b = j in BEST; n = SAME[j] / COLS; strip(c, 1700, y0 + j * 33 + 3, 150 * max(0.05, (n - 0.3) / 0.7), 20, A if b else "#8A6A4E", seed=j, shadow=0.3, rough=0.7)
    draw_text(c, "signs that agree", 1700, 180, 28, 600, CREAM, prog(t, go, go + 0.4) * 0.85)
    label(c, "the question", 150, 16, t, w("scan", "question"), 34, CREAM, INK, weight=680)
    label(c, "billions of signs a second", 960, 560, t, w("scan", "gpu"), 72, A, INK, out=w("scan", "no") - 0.05, align="center", weight=740, rot=-1.5)
    label(c, "every passage read, every time", 960, 560, t, w("scan", "no") + 0.05, 72, CREAM, INK, align="center", weight=740, rot=1)

T5 = C.cut("exact")
@FILM.scene(T5)
def exact(c, t):
    fill(c, "#2B1E15"); u = ease_io(prog(t, w("exact", "best") - 0.2, w("exact", "best") + 0.7)); wall(c, t, 210, 1, 1 - 0.86 * u, skip=BEST); num = w("exact", "again") - 0.1; srt = w("exact", "rough") - 1.7; r = ease_io(prog(t, srt, srt + 1.25))
    rank0 = [0, 2, 1, 3]; exact_v = [0.71, 0.83, 0.62, 0.55]; order = sorted(range(4), key=lambda i: -exact_v[i])
    for n, j in enumerate(BEST):
        y1 = 300 + rank0[n] * 165; y2 = 300 + order.index(n) * 165; y = lerp(lerp(210 + j * 33, y1, u), y2, r); x0 = lerp(150, 330, u); g = lerp(1, 0.82, u); front = n == 1
        c.save(); c.translate(x0, y); c.scale(g, g); strip(c, -24, -22, COLS * 33 + 44, 74, mix(CREAM, A, 0.35 * r * (order[0] == n)), seed=n + 2, shadow=u)
        for i in range(COLS):
            v = ease_io(prog(t, num + i * 0.012, num + i * 0.012 + 0.4)); amp = 0.35 + 0.65 * abs(math.sin(i * 2.3 + n * 1.9) * math.sin(i * 0.7 + n)); h = lerp(27, 50 * amp, v); c.drawRect(skia.Rect.MakeXYWH(i * 33, 14 - h / 2, 27, h), paint(A if GRID[j, i] else "#5A4331"))
        c.restore()
        if t > num + 0.5: letters(c, f"{exact_v[n]:.2f}", 1690, y + 30, 58, CREAM, 720, prog(t, num + 0.5, num + 0.8), "center", 0.5)
    set_type(c, ["Then the exact numbers."], W / 2, 170, 86, t, num - 0.1, CREAM, A, ("exact",), align="center")

T6 = C.cut("speed")
LIVE = Stage("live", "shots/03-cover.jpg", T6, 0.75, look=[(T6, (640, 400, 1.0)), (T6 + 8.5, (640, 330, 1.12))], dim=0.15)
@FILM.scene(T6, "up")
def speed(c, t):
    LIVE.draw(c, t); n = w("speed", "9") if any(q[0].strip(".,") == "9" for q in C.words["speed"]) else w("speed", "takes") + 0.4; d = t - n + 0.1
    if d > 0:
        k = spring(d, 1.3, 6.5); c.save(); c.translate(1500, 800); c.rotate(-3); c.scale(0.7 + 0.3 * k, 0.7 + 0.3 * k)
        with layer(c, clamp(d / 0.1), skia.Rect.MakeXYWH(-500, -300, 1000, 600)): strip(c, -330, -150, 660, 300, A, seed=12, rough=3, shadow=1.5); letters(c, f"{9.2 * min(1, max(0.0, d / 0.35)):.1f} ms", 0, 26, 170, INK, 800, 1, "center", 0); draw_text(c, "measured: M4 Pro, 946,568 passages", 0, 100, 34, 640, INK, 1, "center")
        c.restore()

T7 = C.cut("paper")
@FILM.scene(T7, "left", SOIL)
def paper(c, t): paper_scene(c, t, T7, "03", "03-cover", w("paper", "limits") - 0.1, "right")
T8 = C.cut("end")
@FILM.scene(T8, "up")
def end(c, t): end_card(c, t, T8, "03", ["No vector database.", "Just your Mac,", "counting."], "03-cover")
FILM.sound(w("scan", "whole") - 0.2, f"scan:{w('scan', 'skipped') + 0.25 - w('scan', 'whole'):.2f}", 0.5)
