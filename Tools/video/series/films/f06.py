# 06 A folder as a map: from the model's space to two dimensions, land, one-word names, and 66,281 files at once.
import json
from movie import Film
from kit import *
FILM = Film("06-map"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); LEAF = "#55713C"; SEA = "#8CC9C4"; P = "pics/photos/"
SETS = {"Trains": [f"trains-{i}" for i in (0, 1, 2, 3, 4, 7, 8)], "Waterfront": [f"water-{i}" for i in (1, 2, 3, 4, 5, 6, 8)], "Sunset": [f"sunset-{i}" for i in (0, 1, 2, 3, 4, 5)], "Pizza": [f"pizza-{i}" for i in (0, 1, 2, 4, 7)] + ["food-2", "food-5"], "Dogs": [f"dogs-{i}" for i in (0, 1, 3, 4, 6, 8)], "Bedroom": [f"bedroom-{i}" for i in (0, 2, 3, 6, 7, 8)], "Grazing": [f"grazing-{i}" for i in (0, 2, 3, 4, 5, 6)], "Airplane": [f"planes-{i}" for i in (0, 1, 2, 4, 7, 8)], "Clock": [f"clock-{i}" for i in (0, 1, 2, 4, 5)]}
SPOT = {"Trains": (300, 300), "Airplane": (250, 640), "Waterfront": (640, 780), "Sunset": (840, 560), "Clock": (620, 220), "Grazing": (1130, 830), "Dogs": (1350, 610), "Bedroom": (1170, 280), "Pizza": (1640, 420)}
_r = np.random.default_rng(4); ITEMS = []
for n, (k, v) in enumerate(SETS.items()):
    a, z = n * 2.399963, 1 - 2 * (n + 0.5) / len(SETS); r = math.sqrt(1 - z * z); ctr = np.array([r * math.cos(a), z * 0.8, r * math.sin(a)]) * 1.0
    for i, f in enumerate(v): q = i * 2.399963; rr = 62 * math.sqrt(i + 0.3); ITEMS.append((k, f, ctr + _r.normal(0, 0.13, 3), (SPOT[k][0] + rr * math.cos(q) * 1.15, SPOT[k][1] + rr * math.sin(q) * 0.85), float(_r.uniform(-5, 5))))
def photo(f, side=360): return small(P + f + ".jpg", side)
def cloud(t): return t * 0.35
def project(p, th, R=430):
    x, y, z = p; cs, sn = math.cos(th), math.sin(th); x, z = x * cs - z * sn, x * sn + z * cs; f = 2.6 / (2.6 + z); return W / 2 + x * R * 1.55 * f, H / 2 + y * R * 1.1 * f, f, z
def items(c, t, u, only=None, dim=0.0, appear=None):
    """Every photo between its place in the model's space (u 0) and on the map (u 1)."""
    th = cloud(t); out = []
    for i, (k, f, p, q, rot) in enumerate(ITEMS):
        x, y, s, z = project(p, th); v = u if isinstance(u, float) else u(i); out.append((lerp(z, 0, v), i, k, f, lerp(x, q[0], v), lerp(y, q[1], v) - 90 * math.sin(math.pi * v), lerp(104 * s, 100, v), rot, lerp(clamp(1.35 - z * 0.45, 0.35, 1), 1, v)))
    for z, i, k, f, x, y, ww, rot, a in sorted(out, key=lambda e: -e[0]):
        g = spring(t - appear - i * 0.045, 1.4, 6.5) if appear else 1
        if g <= 0: continue
        bubble_thumb(c, photo(f), x, y, ww * g, rot, shadow=0.7, alpha=(1 - dim if only and k not in only else 1) * a)
    return {(k, f): (x, y) for _, _, k, f, x, y, *_ in out}

@FILM.scene(0)
def hook(c, t):
    shot(c, "06-cover", t, still=0.3, z=(1.0, 1.14), dur=4)
    set_type(c, ["A folder,", "as a map."], 80, 210, 176, t, 0, INK, LEAF, ("map",), lead=0.98, still=True, shadow=0.3)
T0 = C.cut("hook") - 0.05 if C.start["hook"] > 1.2 else 1.3
FOLD = Stage("mapopen", "shots/06-cover.jpg", T0, enter="zoom", tmap=[(T0, 1.0), (w("hook", "same") - 0.35, 2.7), (T0 + 8, 8.0)], look=[(T0, (640, 400, 1.0)), (w("hook", "same"), (640, 400, 1.02)), (C.cut("space"), (680, 400, 1.12))])
@FILM.scene(T0, "left")
def folder(c, t): FOLD.draw(c, t)

T1 = C.cut("space")
@FILM.scene(T1, "up", "#2B1E15")
def space(c, t):
    fill(c, "#241812"); glow(c, W / 2, H / 2, 900, SEA, 0.22); d = t - T1; dims = w("space", "768") - 0.1; two = w("space", "two") - 0.15; fl = 0.0
    with cam(c, W / 2, H / 2, 1.0 + 0.012 * d):
        for i in range(26):       # directions, more than anyone can draw
            v = np.random.default_rng(i).normal(0, 1, 3); v /= np.linalg.norm(v); a = prog(t, dims + i * 0.035, dims + 0.3 + i * 0.035) * (1 - prog(t, two - 0.2, two + 0.1))
            if a > 0: x, y, f, z = project(v * 1.55, cloud(t) + i); x2, y2, *_ = project(-v * 1.55, cloud(t) + i); c.drawLine(lerp(W / 2, x, ease_out(a)), lerp(H / 2, y, ease_out(a)), lerp(W / 2, x2, ease_out(a)), lerp(H / 2, y2, ease_out(a)), paint(SEA, 0.34 * a, StrokeWidth=2.5))
        items(c, t, 0.0, appear=T1 + 0.25)
    label(c, "768 dimensions", W / 2, 950, t, dims, 66, CREAM, INK, align="center", weight=720, rot=-1, out=two - 0.05); label(c, "a map has two", W / 2, 950, t, two, 66, LEAF, CREAM, align="center", weight=720, rot=1)

def ground(c, t, land=0.0, names=0.0):
    fill(c, SEA); c.drawImageRect(_fib(), skia.Rect.MakeWH(1024, 576), skia.Rect.MakeWH(W, H), SAMPLE, skia.Paint(AntiAlias=True, Alphaf=0.35, BlendMode=skia.BlendMode.kMultiply))
def _fib(): from kit import _fibre_image as g; return g() if callable(g) else g
T2 = C.cut("flat")
@FILM.scene(T2)
def flat(c, t):
    u0 = w("flat", "map") - 0.35; fill(c, "#241812"); g = ease_io(prog(t, u0 - 0.1, u0 + 0.7)); d = t - T2; close, stay = w("flat", "close") - 0.2, w("flat", "stay") - 0.1
    if g > 0: c.save(); c.translate(W / 2, H / 2 + 700 * (1 - g)); strip(c, -W * 0.52, -H * 0.52, W * 1.04, H * 1.04, SEA, seed=3, texture=0.8); c.restore()
    glow(c, W / 2, H / 2, 900, SEA, 0.22 * (1 - g)); at = items(c, t, lambda i: ease_io(prog(t, u0 + 0.1 + (i % 9) * 0.05, u0 + 1.0 + (i % 9) * 0.05)), only=("Dogs",) if close < t else None, dim=0.72 * smooth(prog(t, close, close + 0.35)))
    k = smooth(prog(t, close, close + 0.4))
    if k > 0:
        pts = [at[("Dogs", f)] for f in SETS["Dogs"]]; cx, cy = np.mean(pts, 0)
        for x, y in pts: c.drawLine(cx, cy, lerp(cx, x, k), lerp(cy, y, k), paint(CREAM, 0.9, StrokeWidth=5, StrokeCap=skia.Paint.kRound_Cap))
        p = skia.Path(); p.addArc(skia.Rect.MakeXYWH(cx - 225, cy - 185, 450, 370), -100, 359.5 * ease_io(prog(t, close, close + 0.6))); c.drawPath(p, paint(CREAM, 1, Style=skia.Paint.kStroke_Style, StrokeWidth=10, StrokeCap=skia.Paint.kRound_Cap))
    label(c, "close there, close here", W / 2, 930, t, stay, 62, CREAM, INK, align="center", weight=720, rot=-1)

T3 = C.cut("land"); T3B = w("land", "model") - 0.35
@FILM.scene(T3, "left", SEA)
def land(c, t): shot(c, "06-rise", t, start=T3, z=(1.0, 1.08), dur=5, speed=0.9)
NAMES = Stage("map", "shots/06-cover.jpg", T3B, tmap=[(T3B, 0.2), (T3B + 5, 2.4)], look=[(T3B, (700, 440, 1.35)), (T3B + 5, (560, 430, 1.7))], enter="zoom")
@FILM.scene(T3B)
def names(c, t): NAMES.draw(c, t); label(c, "one word each", W / 2, 940, t, w("land", "one") - 0.1, 62, LEAF, CREAM, align="center", weight=720, rot=-1)

# ---- how a place gets its word
T4 = C.cut("name"); VOC = "waterfront marina pier ferry shore lagoon anchor island river beach bicycle ceramic orchard violin glacier market lantern stadium pepper meadow engine curtain notebook saddle chimney blanket cathedral mustard tunnel parade kettle canyon carpet ladder pasture mirror tower bakery forest harbor".split()
_v = np.random.default_rng(9); VP = [(986 + (i % 5) * 192 + _v.uniform(-9, 9), 210 + (i // 5) * 92 + _v.uniform(-14, 14)) for i in range(40)]; TARGET = (1370, 545); VP.sort(key=lambda p: math.hypot(p[0] - TARGET[0], (p[1] - TARGET[1]) * 1.6)); VP[0] = TARGET
@FILM.scene(T4, "up")
def name(c, t):
    strata(c, A, seed=11, t=t); mid, sub, near, words_ = w("name", "middle") - 0.1, w("name", "subtracts") - 0.1, w("name", "looks") - 0.1, w("name", "words"); cx, cy = 420, 330
    pts = [(cx + 205 * math.cos(i * 0.898 + 0.4) * (1.15 if i % 2 else 0.95), cy + 150 * math.sin(i * 0.898 + 0.4)) for i in range(7)]; k = smooth(prog(t, mid, mid + 0.4))
    for i, (x, y) in enumerate(pts): g = spring(t - T4 - 0.1 - i * 0.05, 1.3, 6); c.drawLine(x, y, lerp(x, cx, k), lerp(y, cy, k), paint(LEAF, 0.8 * k, StrokeWidth=5, StrokeCap=skia.Paint.kRound_Cap)); bubble_thumb(c, photo(SETS["Waterfront"][i]), x, y, 170 * g, (i * 37 % 11) - 5)
    if k > 0: q = spring(t - mid - 0.2, 1.4, 6); disc(c, cx, cy, 26 * q, "#E4674E", seed=2)
    B = 22; com = 0.38 + 0.30 * np.abs(np.sin(np.arange(B) * 1.3)); own = np.where(np.isin(np.arange(B), (3, 8, 9, 15, 19)), 0.42, 0.04); s = ease_io(prog(t, sub + 0.35, sub + 1.1)); a = spring(t - mid - 0.55, 1.3, 6)
    if t > mid + 0.5:
        for i in range(B):
            x = 130 + i * 28; hc, ho = 190 * com[i] * a, 190 * own[i] * a; y0 = 800
            if s < 1: strip(c, x, y0 - hc + 260 * s, 22, hc, mix(KRAFT, CREAM, 0.2), seed=i, shadow=0.4, alpha=1 - s, rough=0.8)
            strip(c, x, y0 - ho - hc * (1 - s), 22, ho, A if own[i] > 0.1 else SOIL, seed=i + 40, shadow=0.5, rough=0.8)
    label(c, "the middle of the place", 130, 560 + 0, t, mid + 0.55, 42, CREAM, INK, weight=680, out=sub - 0.05); label(c, "minus what every place has", 130, 560, t, sub, 42, LEAF, CREAM, weight=680)
    sweep = ease_io(prog(t, near + 0.2, words_ + 0.35)); won = words_ + 0.3; hit = smooth(prog(t, won, won + 0.3))
    for i, (x, y) in enumerate(VP):
        g = prog(t, near - 0.1 + i * 0.012, near + 0.25 + i * 0.012)
        if g <= 0: continue
        dd = math.hypot(x - TARGET[0], (y - TARGET[1]) * 1.6); r = lerp(780, 128, sweep); on = 1 if dd < r else 0.22; draw_text(c, VOC[i], x, y + 12, 40, 560, INK if on == 1 else SOIL, smooth(g) * on * (1 - 0.8 * hit), "center")
    if t > near + 0.2 and hit < 1: r = lerp(780, 128, sweep); c.drawOval(skia.Rect.MakeXYWH(TARGET[0] - r, TARGET[1] - r / 1.6, 2 * r, 2 * r / 1.6), paint("#E4674E", 1 - hit, Style=skia.Paint.kStroke_Style, StrokeWidth=13))
    d = t - won
    if d > 0: q = spring(d, 1.3, 6.5); letters(c, "Waterfront", TARGET[0], TARGET[1] + 36, 150, INK, 780, clamp(d * 6), "center", 0.35, scale=0.75 + 0.25 * q); letters(c, "Waterfront", cx, 585 - 0, 1, INK, 780, 0)
    label(c, "25,465 words, as the model reads them", TARGET[0], 880, t, w("name", "25") - 0.1, 48, CREAM, INK, align="center", weight=640)

T5 = C.cut("zoom")
ZOOM = Stage("map", "shots/06-cover.jpg", T5, tmap=[(T5, 1.9), (T5 + 4.6, 7.3)], look=[(T5, (640, 400, 1.0)), (T5 + 0.4, (640, 400, 1.0)), (T5 + 3.4, (700, 430, 1.22))])
@FILM.scene(T5, "left")
def zoom(c, t): ZOOM.draw(c, t)
T6 = C.cut("near")
NEAR = Stage("near", "shots/06-cover.jpg", T6, tmap=[(T6, 2.6), (w("near", "click"), 4.0), (w("near", "file") + 0.15, 4.75), (T6 + 7, 10.4)], look=[(T6, (640, 400, 1.0)), (w("near", "click") - 0.2, (640, 400, 1.0)), (w("near", "gather"), (480, 500, 1.9)), (T6 + 7, (500, 480, 2.35))])
@FILM.scene(T6, "up")
def near(c, t):
    NEAR.draw(c, t); label(c, "the ten nearest", 1180, 860, t, w("near", "gather") - 0.1, 62, LEAF, CREAM, weight=720, rot=-1.2)

# ---- every file a dot; they land in the time it really takes
T7 = C.cut("speed"); NF = 66281; _d = np.random.default_rng(21); K = 46
_c = np.stack([_d.uniform(0.06, 0.94, K), _d.uniform(0.10, 0.72, K)], 1); _s = _d.uniform(0.010, 0.040, K); _w = _d.dirichlet(np.ones(K) * 1.6); _k = _d.choice(K, NF, p=_w)
END = _c[_k] + _d.normal(0, 1, (NF, 2)) * _s[_k][:, None] * np.array([0.8, 1.2]); _q = np.arange(NF); BEG = np.stack([(_q // 193 + 0.5) / 344, (_q % 193 + 0.5) / 193], 1); TONE = np.array([[int(h[i:i + 2], 16) for i in (1, 3, 5)] for h in ("#55713C", "#7C9A5E", "#B07A45", "#4A3626", "#2E8F87", "#D9A441")], np.float32)[_k % 6]
def dots(c, u, seen=1.0):
    m = c.getTotalMatrix(); s = max(1.0, m.getScaleX()); ww, hh = int(W * s), int(H * s); p = (BEG + (END - BEG) * u)[: max(1, int(NF * seen))]; tone = TONE[: len(p)]; x = (p[:, 0] * ww).astype(np.int32); y = (p[:, 1] * hh).astype(np.int32); r = max(1, round(1.5 * s)); im = np.zeros((hh, ww, 4), np.uint8)
    for dy in range(r + 1):
        for dx in range(r + 1): X, Y = x + dx, y + dy; ok = (X >= 0) & (X < ww) & (Y >= 0) & (Y < hh); im[Y[ok], X[ok], :3] = tone[ok]; im[Y[ok], X[ok], 3] = 235
    c.drawImageRect(skia.Image.fromarray(im, colorType=skia.kRGBA_8888_ColorType, alphaType=skia.kUnpremul_AlphaType), skia.Rect.MakeWH(W, H), skia.SamplingOptions(skia.FilterMode.kLinear))
@FILM.scene(T7, "left")
def speed(c, t):
    fill(c, CREAM); go = w("speed", "laid") - 0.05; u = clamp((t - go) / 0.55); dots(c, ease_io(u), ease_io(prog(t, T7 + 0.25, w("speed", "files") + 0.1))); k = prog(t, w("speed", "66") - 0.1, w("speed", "66") + 0.2)
    set_type(c, ["Nothing is read again."], 100, 1000, 96, t, T7 + 0.2, INK, LEAF, ("nothing",), shadow=0.3, out=w("speed", "66") - 0.2); label(c, "66,281 files", 100, 900, t, w("speed", "66") - 0.1, 70, CREAM, INK, weight=740)
    if t > go: d = t - go; q = spring(d, 1.3, 6); letters(c, f"{0.55 * u:.2f} s", 1820, 1000, 210, INK, 820, clamp(d * 6), "right", 0.4); label(c, "M3 Ultra", 640, 900, t, w("speed", "m3") - 0.1, 70, "#3F5A2C", CREAM, weight=720)
T8 = C.cut("end")
@FILM.scene(T8, "up")
def end(c, t): end_card(c, t, T8, "06", ["See what is in", "a folder before", "you open it."], "06-cover")
