# 02 Search inside videos: the title is a scene of the film that is then searched.
from movie import Film
from kit import *
FILM = Film("02-video"); C = FILM.C; A = FILM.color
DEMO = os.path.join(WORK, "pics")
SCREEN = [(236, 290), (642, 312), (652, 742), (238, 774)]        # the cinema's screen in 02-cover
REEL = ["03-cover", "07-cover", "09-cover", "05-cover", "06-rise", "08-cover", "04-yield", "10-switch"]

def on_screen(c, im, quad):
    m = skia.Matrix(); w, h = im.width(), im.height(); m.setPolyToPoly([skia.Point(0, 0), skia.Point(w, 0), skia.Point(w, h), skia.Point(0, h)], [skia.Point(*q) for q in quad])
    c.save(); c.concat(m); c.drawImageRect(im, skia.Rect.MakeWH(w, h), SAMPLE, skia.Paint(AntiAlias=True)); c.restore()

@FILM.scene(0)
def hook(c, t):
    back, inn = C.word("hook", "five") - 0.15, C.word("hook", "climbs") - 0.5
    u = expo_io(prog(t, back, back + 1.25)) * (1 - expo_io(prog(t, inn, inn + 1.2)))
    z0 = W / 440; x, y = lerp(445, W / 2, u), lerp(530, H / 2, u); z = math.exp(lerp(math.log(z0), math.log(1.02), u))
    if t < 1.2: im = picture("shots/02-moon2.png") if t < 0.35 else clip("02-moon2").at(t - 0.35)
    elif t < inn - 0.05: i = int((t - 1.2) * 5.5); im = clip(REEL[i % len(REEL)]).at(1.0 + (t * 4) % 4)
    else: im = clip("02-moon2").at((t - inn) * 1.5)
    with cam(c, x, y, z):
        if u > 0.002: cover(c, clip("02-cover").at(t % 6))
        r = [(445 - W / z0 / 2, 530 - H / z0 / 2), (445 + W / z0 / 2, 530 - H / z0 / 2), (445 + W / z0 / 2, 530 + H / z0 / 2), (445 - W / z0 / 2, 530 + H / z0 / 2)]
        on_screen(c, im, [(lerp(a[0], b[0], smooth(u)), lerp(a[1], b[1], smooth(u))) for a, b in zip(r, SCREEN)])
        if u > 0.5: glow(c, 445, 530, 420, "#FFE9C8", 0.10 * u)
    big_strips(c, ["Search inside", "videos."], 1050, 640, 128, t, 0, accent=A, still=True, out=back - 0.05)
    if t > back + 0.5:      # the length of the film, and where we are in it
        a = 1 - prog(t, inn, inn + 0.3); v = keys(t, [(back + 0.5, 0.0), (inn, 0.72), (inn + 0.2, 0.79)], lambda q: q)
        with layer(c, a * prog(t, back + 0.5, back + 0.7)):
            strip(c, 700, 948, 1120, 26, mix(A, "#1A0F08", 0.55), seed=4); strip(c, 700, 948, max(8, 1120 * v), 26, A, seed=5, shadow=0); disc(c, 700 + 1120 * v, 961, 22, CREAM)
        label(c, "5:04", 1820, 862, t, back + 0.6, 44, CREAM, INK, out=inn, align="right", weight=700)

T0 = C.cut("find"); K = [(T0, 0.45), (C.word("find", "takes") - 0.2, 4.55), (C.word("find", "that") + 0.05, 5.85), (T0 + 8.2, 10.6)]
FIND = Stage("moon", "shots/02-moon5.jpg", T0, tmap=K, look=[(T0, (640, 400, 1.0)), (T0 + 0.35, (935, 60, 2.0)), (C.word("find", "omni"), (935, 60, 2.0)), (C.word("find", "you"), (560, 130, 1.5)), (C.word("find", "that") + 0.3, (560, 130, 1.5)), (C.word("find", "film") + 0.1, (640, 400, 1.0))])
@FILM.scene(T0, "left")
def find(c, t):
    full = C.word("find", "film") + 0.75; u = expo_io(prog(t, full, full + 1.0))
    def over(c, t, s):
        b = s.pt(368, 85)
        if C.word("find", "you") - 0.2 < t < full: label(c, "4:00", *s.pt(500, 100), t, C.word("find", "you") - 0.1, 30, A, CREAM, out=C.word("find", "that") + 0.1, weight=720, rot=-2)
    FIND.draw(c, t, over)
    if u > 0:       # out of the window, into the scene it opened at
        x0, y0, w0 = 251, 172, 1418; k = clip("02-moon2").at(1.2 + (t - full) * 0.9); w = lerp(w0, W, u); h = w * 9 / 16
        c.save(); c.clipRect(skia.Rect.MakeXYWH(lerp(x0, 0, u), lerp(y0, 0, u), w, lerp(810, H, u)), True); cover(c, k, lerp(0.75, 1, u) * 1.004, 0, lerp(40, 0, u)); c.restore()
        label(c, "4 minutes in. No tags, no captions.", 96, 904, t, full + 1.0, 46, CREAM, INK, weight=660, rot=-1)

T1 = C.cut("said"); SAID_MEMO = C.stop["said"] + 0.12
FERRY = Stage("ferry", "shots/02-ear.jpg", T1, dim=0.1, tmap=[(T1, 0.45), (C.word("said", "time") + 0.4, 2.9), (C.word("said", "down"), 3.6), (C.word("said", "voice") - 0.1, 4.1), (SAID_MEMO, 4.75), (SAID_MEMO + 4, 8.7)],
    look=[(T1, (640, 400, 1.0)), (T1 + 0.5, (935, 60, 2.0)), (C.word("said", "ferry"), (935, 60, 2.0)), (C.word("said", "nowhere"), (560, 110, 1.55)), (C.word("said", "only"), (560, 110, 1.55)), (C.word("said", "memo") + 0.2, (640, 500, 1.35))])
@FILM.scene(T1, "up")
def said(c, t):
    FERRY.draw(c, t, spot=((185, 82, 1075, 24), C.word("said", "written"), C.word("said", "only") + 0.4))
    q = SAID_MEMO
    if t > q - 0.1:
        for i, w in enumerate(["The ferry leaves", "at six forty in the morning."]): label(c, w, 960, 760 + i * 104, t, q + [0.05, 0.95][i], 64, [CREAM, A][i], [INK, CREAM][i], align="center", weight=720, rot=[-1.2, 0.8][i])

T2 = C.cut("cut")
@FILM.scene(T2, "left", TEAL)
def cut(c, t):
    shot(c, "02-cut", t, start=T2, z=(1.05, 1.11), dur=8, dy=-14)
    label(c, "up to 4 minutes a part", 90, 800, t, C.word("cut", "four") - 0.1, 56, A, CREAM, weight=700, rot=-2)
    label(c, "32 frames from each", 90, 910, t, C.word("cut", "frames") - 0.1, 56, CREAM, INK, weight=700, rot=1)

T3 = C.cut("sound")
@FILM.scene(T3, "right")
def sound(c, t):
    shot(c, "02-ear", t, start=T3, z=(1.05, 1.0), dur=6)
    label(c, "1 minute at a time", 90, 700, t, C.word("sound", "minute") - 0.15, 56, CREAM, INK, weight=700, rot=-1.5)
    label(c, "heard, not transcribed", 90, 810, t, C.word("sound", "no") - 0.05, 56, A, CREAM, weight=700, rot=1)

# ---- one space: prints, strips of text and strips of sound find their place; the question lands among them
T4 = C.cut("space"); rnd = random.Random(21)
PIECES = []
for k, (cx, cy, kinds) in enumerate([(1390, 330, "ffwt"), (420, 330, "wtws"), (520, 800, "stfw"), (1460, 800, "wsft")]):
    for j, kd in enumerate(kinds): a = j * math.pi / 2 + k; PIECES.append((kd, cx + 205 * math.cos(a) * 1.15, cy + 135 * math.sin(a), rnd.uniform(-9, 9), k * 4 + j))
CLIPS = ["02-moon2", "02-moon5", "03-cover", "10-cover", "09-cover", "06-cover"]
def piece(c, kind, x, y, rot, i, z=1.0, hot=0.0):
    if kind == "f": bubble_thumb(c, small(f"shots/{CLIPS[i % 6] if i > 1 else CLIPS[i]}.jpg", 480), x, y, 210, rot, scale=z, color=mix("#FFFFFF", A, hot)); return
    c.save(); c.translate(x, y); c.rotate(rot); c.scale(z, z); strip(c, -100, -56, 200, 112, CREAM if kind != "s" else mix(TEAL, "#FFFFFF", 0.25), seed=i + 2)
    if kind == "s": wave(c, -84, 0, 168, 76, DEEP, seed=i, n=22)
    else: text_block(c, -82, -36, 164, 5, SOIL, seed=i, lead=17, thick=7)
    c.restore()
@FILM.scene(T4, "down", DEEP)
def space(c, t):
    fill(c, mix(DEEP, "#000000", 0.25)); g = math.sin(t * 0.5) * 6
    for i, col in enumerate([mix(SOIL, DEEP, 0.4), SOIL, mix(A, DEEP, 0.35)]):
        p = skia.Path(); p.addRect(skia.Rect.MakeXYWH(-200, -200, W + 400, H + 400)); q = 34 - i * 14; e = cut_path(W - 2 * q, H - 2 * q, 31 + i, 16); e = skia.Path(e); e.offset(q, q); p.addPath(e); p.setFillType(skia.PathFillType.kEvenOdd); sheet(c, p, col, 1.0)
    z = keys(t, [(T4, 1.0), (C.word("space", "closest") - 0.2, 1.04), (C.word("space", "wins") + 0.1, 1.42)], smooth); fx = keys(t, [(C.word("space", "closest") - 0.2, (W / 2, H / 2)), (C.word("space", "wins") + 0.1, (1230, 400))], smooth)
    when = {"w": C.word("space", "words"), "t": C.word("space", "words") + 0.1, "f": C.word("space", "frames"), "s": C.word("space", "sound", 0)}; qx, qy = 1130, 520; land = C.word("space", "one", 0) if False else C.word("space", "land") + 0.35
    with cam(c, *fx, z):
        for kd, x, y, r, i in PIECES:
            d = t - when[kd] - (i % 4) * 0.07 + 0.1
            if d <= 0: continue
            k = spring(d, 1.2, 6); ox, oy = (x - W / 2) * 1.6, (y - H / 2) * 1.8; far = 1 - clamp(k); near = i in (0, 1); win = ease_io(prog(t, C.word("space", "closest"), C.word("space", "wins"))) * (i == 0)
            if near and t > C.word("space", "closest") - 0.35: string(c, [(qx, qy), ((qx + x) / 2, (qy + y) / 2 + 40), (x, y)], A if i == 0 else mix(A, DEEP, 0.4), 9 if i == 0 else 5, ease_io(prog(t, C.word("space", "closest") - 0.3, C.word("space", "closest") + 0.25)))
            dim = 1 - 0.55 * smooth(prog(t, C.word("space", "closest"), C.word("space", "wins"))) * (not near)
            with layer(c, dim) if dim < 0.99 else plain(): piece(c, kd, x + ox * far, y + oy * far + math.sin(t * 0.9 + i) * 4, r + far * 50, i, 1 + 0.30 * win, win)
        d = t - C.word("space", "question") + 0.25
        if d > 0:
            k = spring(d, 1.1, 5.5); x, y = keys(t, [(C.word("space", "question") + 0.2, (W / 2, H / 2)), (C.word("space", "words"), (qx, qy))], ease_io); disc(c, x, y, 58 * k, A, seed=5); draw_text(c, "?", x, y + 25, 72, 760, CREAM, clamp(k), "center")
    label(c, "an animal in a space suit climbing out of a rocket", W / 2, 640, t, C.word("space", "reads") - 0.1, 54, CREAM, INK, out=C.word("space", "words") - 0.15, align="center", weight=600)

# ---- one scale: two rulers whose best marks do not agree, until one is stretched
T5 = C.cut("scale")
def ruler(c, x, top, bottom, zero, unit, color, name, mark, t, t0, glyph):
    d = t - t0; k = spring(d, 1.2, 6)
    if d <= 0: return
    c.save(); c.translate(0, (1 - k) * 700); strip(c, x, top, 210, bottom - top, color, seed=int(x) % 31)
    for i in range(0, 60):
        y = zero - i * unit / 10
        if y < top + 26: break
        L = 74 if i % 10 == 0 else 48 if i % 5 == 0 else 28; c.drawRect(skia.Rect.MakeXYWH(x + 210 - L, y - 1.6, L, 3.2), paint(DEEP, 0.7))
    c.restore()
@FILM.scene(T5, "left", TEAL)
def scale(c, t):
    strata(c, A, seed=9, t=t); fixed = ease_io(prog(t, C.word("scale", "puts") + 0.1, C.word("scale", "one", 1) + 0.35)); zero = 940; u = 430; pu = lerp(290, u, fixed)
    a, b = C.word("scale", "paragraph"), C.word("scale", "picture")
    ruler(c, 560, 120, 1010, zero, pu, mix(A, "#FFFFFF", 0.35), "pictures", 1, t, T5 + 0.5, None); ruler(c, 1150, 120, 1010, zero, u, "#E9DCC3", "paragraphs", 1, t, T5 + 0.65, None)
    ya, yb = zero - 1.55 * pu, zero - 1.55 * u
    d = t - b + 0.1
    if d > 0: k = spring(d, 1.3, 6.5); c.drawRect(skia.Rect.MakeXYWH(470, ya - 3, 300 * clamp(k), 6), paint(A)); bubble_thumb(c, small("shots/02-moon2.jpg", 520), 350, ya, 270 * k, -3)
    d = t - a + 0.1
    if d > 0:
        k = spring(d, 1.3, 6.5); c.drawRect(skia.Rect.MakeXYWH(1360 - 210 * clamp(k), yb - 3, 260 * clamp(k), 6), paint(A)); c.save(); c.translate(1570, yb); c.rotate(2); c.scale(k, k); strip(c, -140, -80, 280, 160, "#FFFFFF", seed=8); text_block(c, -116, -52, 232, 6, SOIL, 4, 20, 8); c.restore()
    if fixed > 0.0: string(c, [(780, ya), (1140, lerp(yb, yb, fixed))], A, 6, prog(t, C.word("scale", "one", 1) + 0.1, C.word("scale", "one", 1) + 0.6))
    set_type(c, ["One detail."], W / 2, 90, 76, t, T5 + 0.45, INK, align="center", shadow=0.25, out=b - 0.5)
    label(c, "a good picture", 350, ya + 112, t, b + 0.15, 40, CREAM, INK, align="center", weight=660); label(c, "a good paragraph", 1570, yb + 112, t, a + 0.1, 40, CREAM, INK, align="center", weight=660)
    set_type(c, ["One scale for every kind."], W / 2, 92, 76, t, C.word("scale", "one", 1) - 0.1, INK, A, ("one", "scale"), align="center", shadow=0.25)

T6 = C.cut("paper")
@FILM.scene(T6, "up")
def paper(c, t): paper_scene(c, t, T6, "02", "02-cover", T6 + 0.75)

T7 = C.cut("end")
@FILM.scene(T7, "left")
def end(c, t): end_card(c, t, T7, "02", ["Search inside", "videos and", "recordings."], "02-cover")
FILM.sound(SAID_MEMO, "memo", 1.0)      # the memo itself: "The ferry leaves at six forty in the morning"
