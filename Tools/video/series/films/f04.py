# 04 Indexed as you save: cut by the text itself, named by content, stored once, stepping aside for a search.
from movie import Film
from kit import *
FILM = Film("04-current"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); LEAF = "#5E8A3C"
PAPERS = [CREAM, "#EADFC8", "#F6F1E7", "#DCCDB0", "#E9E2D2", "#D9C7A6", "#EFE6D4", "#E2D5BB"]

@FILM.scene(0)
def hook(c, t):
    shot(c, "04-cover", t, still=0.35, z=(1.0, 1.10), dur=6)
    set_type(c, ["Indexed as", "you save."], 90, 270, 172, t, 0, INK, LEAF, ("save",), lead=0.99, still=True, shadow=0.35, out=w("hook", "how") - 0.3)
    set_type(c, ["Read it all", "again?"], 90, 270, 150, t, w("hook", "how"), INK, LEAF, ("again",), shadow=0.35)

# ---- a page of eight passages, one of them changed
T1 = C.cut("one")
@FILM.scene(T1, "left")
def one(c, t):
    strata(c, A, seed=6, t=t); d = t - T1; pop = w("one", "one"); k = spring(d - 0.1, 1.2, 6); z = keys(t, [(T1, 1.0), (T1 + 3.8, 1.07)])
    with cam(c, W / 2, H / 2 - 10, z):
        c.save(); c.translate(0, (1 - k) * 700); strip(c, 250, 70, 700, 880, "#FFFFFF", seed=3, shadow=1.2)
        for i in range(8):
            y = 112 + i * 103; hot = i == 4; g = spring(t - pop, 1.3, 6) if hot else 0; dim = 1 - 0.55 * smooth(prog(t, pop, pop + 0.4)) * (not hot)
            c.save(); c.translate(g * 560, -g * 30); c.rotate(g * 2); z2 = 1 + 0.18 * g; c.translate(600, y + 40); c.scale(z2, z2); c.translate(-600, -y - 40)
            if hot: strip(c, 280, y - 12, 640, 92, A, seed=8, shadow=0.2 + 1.2 * g)
            text_block(c, 306, y + 4, 588, 4, INK if hot else mix(SOIL, "#FFFFFF", 1 - dim), i + 3, 21, 9); c.restore()
        c.restore()
    set_type(c, ["One passage."], 1060, 760, 118, t, pop + 0.1, INK, LEAF, ("one",), shadow=0.3)
    draw_text(c, "The other seven are not read again.", 1064, 836, 40, 540, SOIL, smooth(prog(t, pop + 0.9, pop + 1.3)))

# ---- a hash rolls over the text; the text decides the cuts
T2 = C.cut("cut"); TEXT = "Tomatoes under glass until the middle of May. Sow beans in two rounds, three weeks apart. The rain barrel leaks at the tap. Feed the roses in June, and again after the first bloom. Cut the hedge before the birds return. Turn the compost once a month. "
CUTS = [9, 26, 47, 61, 83, 101]; WIDE = 27.0; INS = " now"; EDIT = 55
def tape(c, t, shift, cut_u, ins, y=470, close=None):
    s = TEXT[:EDIT] + INS[: round(ins * len(INS))] + TEXT[EDIT:]; grow = round(ins * len(INS)) * WIDE; edges = [-40] + CUTS + [128]
    for k in range(len(edges) - 1):
        a, b = edges[k], edges[k + 1]; xa = 90 + a * WIDE - shift + (grow if a > EDIT else 0); xb = 90 + b * WIDE - shift + (grow if b > EDIT else 0); gapl = 9 * (cut_u(k - 1) if k else 0); gapr = 9 * (cut_u(k) if k < len(CUTS) else 0); hot = a < EDIT <= b and ins > 0
        if xb < -80 or xa > W + 80: continue
        drop = 16 * max(cut_u(k) if k < len(CUTS) else 0, 0) * (1 if k % 2 else -1); c.save(); c.translate(0, drop); strip(c, xa + gapl, y - 66, xb - xa - gapl - gapr, 132, mix(CREAM, A, 0.75) if hot else "#FFFFFF" if k % 2 else "#F1E9D9", seed=k + 3)
        for i in range(max(0, a), b):
            n = i if i < EDIT else i + round(ins * len(INS))
            x = 90 + i * WIDE - shift + (grow if i >= EDIT else 0)
            if -40 < x < W + 40: draw_text(c, TEXT[i % len(TEXT)], x + WIDE / 2, y + 15, 42, 560, INK, 1, "center", "mono")
        if hot:
            for q in range(round(ins * len(INS))): draw_text(c, INS[q], 90 + (EDIT + q) * WIDE - shift + WIDE / 2, y + 15, 42, 800, "#2F6B1E", 1, "center", "mono")
        c.restore()
@FILM.scene(T2, "up")
def cutting(c, t):
    strata(c, A, seed=6, t=t)
    with cam(c, W / 2, 505, 1.17): rolling(c, t)
def rolling(c, t):
    go, stop = w("cut", "rolling") - 0.2, w("cut", "pattern") + 0.4; edit = w("cut", "edit") - 0.2
    pos = keys(t, [(go, 0.0), (stop, 104.0)], lambda u: u); shift = clamp(pos - 32, 0, 70) * WIDE; shift = lerp(shift, 34 * WIDE, ease_io(prog(t, stop + 0.05, edit)))
    cu = lambda k: spring((pos - CUTS[k]) / 14, 1.4, 6) if pos > CUTS[k] else 0
    d = spring(t - T2 - 0.15, 1.2, 6); c.save(); c.translate(0, (1 - d) * 420); tape(c, t, shift, cu, ease_io(prog(t, edit, edit + 0.6))); c.restore()
    if go < t < stop + 0.2:
        x = 90 + pos * WIDE - clamp(pos - 32, 0, 70) * WIDE; near = min(abs(pos - k) for k in CUTS); hit = max(0, 1 - near / 2.2); a = 1 - prog(t, stop, stop + 0.2)
        with layer(c, a):
            p = skia.Path(); p.addRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x - 120, 376, 240, 190), 20, 20)); c.drawPath(p, paint(mix(TEAL_INK, LEAF, hit), 1, Style=skia.Paint.kStroke_Style, StrokeWidth=12)); r = random.Random(int(pos * 2)); bits = "".join(r.choice("0123456789abcdef") for _ in range(5)) + ("000" if hit > 0.2 else "".join(r.choice("123456789abcdef") for _ in range(3)))
            strip(c, x - 130, 610, 260, 74, A if hit > 0.2 else CREAM, seed=5); draw_text(c, bits, x, 662, 42, 680, INK, 1, "center", "mono")
    set_type(c, ["The text decides."], W / 2, 190, 92, t, w("cut", "text") + 0.1, INK, LEAF, ("decides",), align="center", shadow=0.3, out=w("cut", "rolling") - 0.25)
    label(c, "a rolling hash", 960, 800, t, w("cut", "rolling"), 54, CREAM, INK, align="center", weight=680, out=w("cut", "wherever") - 0.05); label(c, "…000: cut here", 960, 800, t, w("cut", "wherever"), 54, A, INK, align="center", weight=700, out=edit - 0.05)
    set_type(c, ["Only the cuts beside", "the edit can move."], W / 2, 780, 78, t, w("cut", "moves"), INK, LEAF, ("only",), align="center", shadow=0.3)

# ---- every passage has its content's name; a known name is no work
T3 = C.cut("name"); NAMES = ["a41f", "07c2", "e9b8", "5d10", "c377", "8f2e", "1b96"]
@FILM.scene(T3)
def name(c, t):
    strata(c, A, seed=6, t=t); tag = w("name", "named") - 0.15; seen = w("name", "seen") - 0.1; new = 3
    for i in range(7):
        x = 150 + i * 238; k = spring(t - T3 - 0.05 - i * 0.05, 1.3, 6); hot = i == new; c.save(); c.translate(0, (1 - k) * -500); strip(c, x, 210, 206, 270, mix(CREAM, A, 0.75) if hot else "#FFFFFF" if i % 2 else "#F1E9D9", seed=i + 3); text_block(c, x + 26, 246, 154, 8, SOIL, i + 2, 27, 9); c.restore()
        d = t - tag - i * 0.09
        if d > 0: q = spring(d, 1.5, 7); string(c, [(x + 103, 470), (x + 108, 520), (x + 103, 560)], SOIL, 4, clamp(d * 5)); c.save(); c.translate(x + 103, 592); c.rotate((1 - q) * 40 + (i % 3 - 1) * 2); strip(c, -76, -34, 152, 70, A if hot else CREAM, seed=i + 11); draw_text(c, NAMES[i], 0, 15, 42, 680, INK, 1, "center", "mono"); c.restore()
        d = t - seen - i * 0.08 - (0.4 if hot else 0)
        if d > 0:
            q = spring(d, 1.5, 7); c.save(); c.translate(x + 103, 742); c.scale(q, q)
            if hot: disc(c, 0, 0, 44, LEAF, seed=4); draw_text(c, "new", 0, 11, 32, 760, CREAM, 1, "center")
            else: disc(c, 0, 0, 40, "#E3D8C2", seed=i, shadow=0.6); p = skia.Path(); p.moveTo(-16, 1); p.lineTo(-4, 14); p.lineTo(18, -13); c.drawPath(p, paint(SOIL, 1, Style=skia.Paint.kStroke_Style, StrokeWidth=9, StrokeCap=skia.Paint.kRound_Cap, StrokeJoin=skia.Paint.kRound_Join))
            c.restore()
    set_type(c, ["Named by its content."], W / 2, 140, 82, t, tag, INK, LEAF, ("content",), align="center", shadow=0.3); label(c, "seen before: nothing to do", 960, 848, t, w("name", "nothing") - 0.15, 58, A, INK, align="center", weight=720, rot=-1)

# ---- four versions of a report
T4 = C.cut("copies"); DOCS = [[0, 1, 2, 3, 4, 5], [0, 1, 6, 3, 4, 5], [0, 1, 6, 3, 4, 7], [0, 1, 6, 3, 4, 7]]; HUES = ["#8DB36B", "#E9B44C", "#6FA8DC", "#E4674E", "#A58BD0", "#4FBFB4", "#5B5FA6", "#EE7B30"]
@FILM.scene(T4, "left", LEAF)
def copies(c, t):
    strata(c, A, seed=6, t=t); go = w("copies", "omni") - 0.35; n0 = w("copies", "24") - 0.1; first = {}
    for d_, doc in enumerate(DOCS):
        for r, h in enumerate(doc): first.setdefault(h, (d_, r))
    order = sorted(range(4), key=lambda q: -q)
    fall = ease_io(prog(t, go + 0.45, go + 0.9))
    for d_ in order:
        k = spring(t - T4 - 0.15 - d_ * 0.12, 1.2, 6); x = 210 + d_ * 300
        if fall < 1:
            with layer(c, 1 - fall): c.save(); c.translate(0, (1 - k) * 800); strip(c, x, 170, 250, 690, "#FFFFFF", seed=d_ + 2); c.restore()
        for r, h in enumerate(doc := DOCS[d_]):
            f = first[h]; own = f == (d_, r); u = ease_io(prog(t, go + 0.03 * (d_ * 6 + r) / 2, go + 0.6 + 0.03 * (d_ * 6 + r) / 2)); sx, sy = x + 22, 200 + r * 108; gx, gy = 190 + (h % 4) * 290, 330 + (h // 4) * 230; a = 1 if own else 1 - prog(u, 0.85, 1.0)
            if a <= 0: continue
            c.save(); c.translate(lerp(sx, gx, u), lerp(sy, gy, u) + (1 - k) * 800); z = lerp(1, 1.12, u); c.scale(z, z)
            with layer(c, a) if a < 1 else plain(): strip(c, 0, 0, 206, 88, mix(HUES[h], "#FFFFFF", 0.12), seed=h + 1, shadow=0.5 + 0.5 * u); text_block(c, 20, 22, 160, 3, INK, h, 22, 8)
            c.restore()
    num = 24 if t < go + 0.3 else max(8, round(lerp(24, 8, ease_io(prog(t, w("copies", "eight") - 1.0, w("copies", "eight") - 0.25))))); k = spring(t - n0, 1.4, 6.5)
    if k > 0: letters(c, str(num), 1660, 560, 300, LEAF if num == 8 else INK, 800, clamp(k), "center", 0.4, scale=0.7 + 0.3 * k); draw_text(c, "passages stored" if num < 24 else "passages", 1660, 640, 42, 600, SOIL, clamp(k), "center")

T5 = C.cut("yield")
@FILM.scene(T5, "up", TEAL)
def yielding(c, t):
    shot(c, "04-yield", t, start=T5, speed=0.62, z=(1.03, 1.10), dur=9)
    label(c, "a few layers at a time", 100, 880, t, w("yield", "few") - 0.1, 60, CREAM, INK, weight=700, rot=-1.2); label(c, "your search goes in between", 800, 880, t, w("yield", "your") - 0.05, 60, A, INK, weight=720, rot=1)

# ---- the time a saved edit takes
T6 = C.cut("speed")
def keycap(c, s, x, y, size, down): strip(c, x - size / 2, y - size / 2 + 16, size, size, "#B9A98C", seed=3, shadow=1.0 - 0.6 * down); strip(c, x - size / 2, y - size / 2 + 13 * down - 4, size, size, "#FFFFFF", seed=4, shadow=0.2); draw_text(c, s, x, y + size * 0.18 + 13 * down, round(size * 0.5), 620, INK, 1, "center")
@FILM.scene(T6, "left")
def speed(c, t):
    strata(c, A, seed=6, t=t); n = w("speed", "15") - 0.1; press = w("speed", "saved") - 0.05; dn = smooth(prog(t, press - 0.12, press)) * (1 - smooth(prog(t, press + 0.35, press + 0.55))); k = spring(t - T6 - 0.2, 1.2, 6)
    c.save(); c.translate(0, (1 - k) * 600); keycap(c, "⌘", 360, 500, 210, dn); keycap(c, "S", 610, 500, 210, dn); c.restore(); d = t - n
    label(c, "M4 Pro", 230, 230, t, w("speed", "m4") - 0.1, 64, A, INK, weight=720, rot=-1.5)
    if t > press: string(c, [(750, 510), (860, 470), (960, 510)], LEAF, 14, ease_io(prog(t, press, n)))
    if d > 0:
        q = spring(d, 1.3, 6.5); letters(c, f"{15.3 * clamp(d / 0.3):.1f} ms", 1010, 560, 220, INK, 820, 1, "left", 0.35, scale=0.8 + 0.2 * q); draw_text(c, "from saved to searchable", 1020, 662, 58, 620, SOIL, smooth(prog(d, 0.2, 0.5)))

T7 = C.cut("paper"); MACS = [("M3 Ultra", 9.0), ("M4 Pro", 15.3), ("M3 Pro", 18.7), ("M4", 21.2), ("M2", 31.4)]; T8 = C.stop["paper"] + 0.75
@FILM.scene(T7, "up")
def paper(c, t):
    strata(c, A, seed=6, t=t); set_type(c, ["One saved edit, five Macs"], 170, 190, 78, t, T7 + 0.25, INK, LEAF, ("five",), shadow=0.3)
    for i, (m, v) in enumerate(MACS):
        y = 270 + i * 118; k = ease_out(prog(t, T7 + 0.4 + i * 0.09, T7 + 1.1 + i * 0.09)); draw_text(c, m, 170, y + 56, 46, 620, INK, clamp(k * 2)); strip(c, 400, y, max(6, v * 23 * k), 82, A if m == "M4 Pro" else mix(A, CREAM, 0.45), seed=i + 2); draw_text(c, f"{v:.1f} ms", 420 + v * 23 * k, y + 56, 44, 660, INK, clamp(k * 2 - 1))
    with cam(c, W / 2, H / 2, 1.0): paper_page(c, 1330, 250, 560, t, T7 + 0.7, rot=5)
    label(c, "NeurIPS workshop paper, arXiv 2608.05543", 170, 900, t, T7 + 0.9, 42, CREAM, INK, weight=640)

# ---- a line is written, saved, and searched for
NEW = "Pumpkins go into the greenhouse on the first of June."
@FILM.scene(T8, "left")
def write(c, t):
    strata(c, A, seed=6, t=t); k = spring(t - T8 - 0.1, 1.2, 6); u = clamp((t - T8 - 0.45) / 1.75); s = NEW[: round(u * len(NEW))]; save = w("end", "file") - 0.05; g = smooth(prog(t, save, save + 0.3))
    c.save(); c.translate(0, (1 - k) * 700); strip(c, 330, 130, 1260, 720, "#FFFFFF", seed=5, shadow=1.2); draw_text(c, "Allotment", 420, 260, 66, 720, INK)
    for i, q in enumerate(["Tomatoes under glass until the middle of May.", None, "Sow beans in two rounds, three weeks apart.", "The rain barrel leaks at the tap."]):
        y = 372 + i * 104
        if q: draw_text(c, q, 420, y, 44, 480, SOIL)
        else:
            strip(c, 396, y - 56, max(20, text_width(s, 44, 640) + 48), 82, mix("#FFFFFF", A, 0.35 + 0.5 * g), seed=9, shadow=0.3 + 0.5 * g); draw_text(c, s, 420, y, 44, 640, INK); x = 420 + text_width(s, 44, 640) + 5 if s else 420
            if t < save and int(t * 2.4) % 2 == 0 or u < 1: c.drawRect(skia.Rect.MakeXYWH(x, y - 40, 4, 52), paint(LEAF))
    c.restore()
    d = t - save + 0.12
    if d > 0: dn = smooth(prog(t, save - 0.05, save + 0.08)) * (1 - smooth(prog(t, save + 0.25, save + 0.4))); q = spring(d, 1.4, 7); c.save(); c.translate(0, (1 - q) * 300); keycap(c, "⌘", 1380, 820, 170, dn); keycap(c, "S", 1580, 820, 170, dn); c.restore()
T9 = w("end", "and") + 0.1
FRESH = Stage("fresh", "shots/04-yield.jpg", T9, enter="zoom", tmap=[(T9, 0.9), (T9 + 0.95, 2.7), (T9 + 1.65, 4.2), (T9 + 4.5, 7.0)], look=[(T9, (935, 60, 2.0)), (T9 + 1.15, (935, 60, 2.0)), (T9 + 1.8, (410, 70, 2.5))])
T10 = C.length - 5.0
@FILM.scene(T9, "up")
def find(c, t): FRESH.draw(c, t)
@FILM.scene(T10, "left")
def end(c, t): end_card(c, t, T10, "04", ["Save the file.", "Search what you", "just wrote."], "04-cover")
