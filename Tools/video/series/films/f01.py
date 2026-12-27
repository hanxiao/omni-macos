# 01 The teaser: a fall into the ground, four searches by meaning, one space, and what it all runs on.
from movie import Film
from kit import *
FILM = Film("01-teaser"); C = FILM.C; A = FILM.color; w = lambda l, s, n=0: C.word(l, s, n); DEEP = "#1F6E68"; B = 60 / 112.2

@FILM.scene(0)
def hook(c, t):
    z = 1 + 0.05 * smooth(t / 3.4) + 2.4 * ease_in(prog(t, 3.0, T1 + 0.15)) ** 2; im = clip("01-cover").at(max(0, t - 0.4))
    with cam(c, lerp(W / 2, 1290, ease_in(prog(t, 2.9, T1))), lerp(H / 2, 660, ease_in(prog(t, 2.9, T1))), z):
        cover(c, im); set_type(c, ["Search your", "Mac by", "meaning."], 90, 650, 168, t, 0, CREAM, "#7FE0D6", ("meaning",), lead=0.98, still=True, out=2.75)
T1 = C.beat(3.55) if hasattr(C, "beat") else 3.55
@FILM.scene(T1)
def dive(c, t):
    d = t - T1; u = d / (T2 - T1); shot(c, "01-dive", t, start=T1, z=(1.0, 1.5), dur=2.0, speed=2.1); g = ease_in(prog(t, T2 - 0.5, T2))
    if g > 0: glow(c, W / 2, H / 2, 300 + 2400 * g, TEAL, g); c.drawRect(skia.Rect.MakeWH(W, H), paint(TEAL, g * g))
T2 = w("omni", "omni") - 0.2
@FILM.scene(T2)
def omni(c, t):
    fill(c, TEAL); d = t - T2; p = skia.Path()
    for i in range(6): r = 1500 * ease_out(prog(d, i * 0.10, 1.3 + i * 0.1)) * (1 - i * 0.15); disc(c, W / 2, H / 2, max(1, r), mix(TEAL, CREAM if i % 2 else DEEP, 0.10 + 0.06 * i), seed=i + 3, shadow=0.8, wob=0.05)
    k = spring(d - 0.1, 1.4, 6); im = picture(os.path.abspath("../../../site/omni/assets/icon.png"), 1024); c.save(); c.translate(W / 2, 370); c.scale(k, k); c.rotate((1 - k) * -20); c.drawImageRect(im, skia.Rect.MakeXYWH(-150, -150, 300, 300), SAMPLE, skia.Paint(AntiAlias=True)); c.restore()
    set_type(c, ["Omni searches your", "Mac by meaning."], W / 2, 690, 132, t, T2 + 0.15, INK, "#FFFFFF", ("meaning",), align="center", stagger=0.16, shadow=0.35)

# ---- four finds: the words, the app, the place
T3 = C.cut("photo"); S3 = C.stop["photo"]
FRIS = Stage("frisbee", "shots/01-space.jpg", T3, enter="zoom", tmap=[(T3, 0.45), (S3 + 0.25, 3.1), (S3 + 2.6, 5.6)], look=[(T3, (935, 60, 2.0)), (S3 - 0.2, (935, 60, 2.0)), (S3 + 0.75, (420, 190, 1.75)), (S3 + 0.8, (420, 190, 1.76)), (S3 + 1.4, (352, 170, 3.1)), (S3 + 3, (352, 170, 3.2))])
@FILM.scene(T3, "left", DEEP)
def photo(c, t): FRIS.draw(c, t); label(c, "a photo", 90, 900, t, T3 + 0.4, 70, A, INK, weight=740, rot=-1.5)
T4 = C.cut("page"); S4 = C.stop["page"]
ATT = Stage("attention", "shots/01-space.jpg", T4, enter="rise", tmap=[(T4, 0.45), (S4 - 0.3, 2.7), (S4 + 0.4, 3.9), (S4 + 2.8, 6.0)], look=[(T4, (935, 60, 2.0)), (S4 - 0.3, (935, 60, 2.0)), (S4 + 0.7, (540, 150, 1.55)), (S4 + 3, (540, 170, 1.65))])
@FILM.scene(T4, "up", DEEP)
def page(c, t): ATT.draw(c, t); label(c, "a page", 90, 900, t, T4 + 0.4, 70, "#E9B44C", INK, weight=740, rot=1.5)
T5 = C.cut("said"); S5 = C.stop["said"]
FER = Stage("ferry", "shots/01-space.jpg", T5, enter="left", tmap=[(T5, 0.45), (S5 + 0.1, 3.0), (S5 + 2.4, 5.0)], look=[(T5, (935, 60, 2.0)), (S5 - 0.35, (935, 60, 2.0)), (S5 + 0.5, (420, 160, 1.7)), (S5 + 2.6, (420, 160, 1.78))])
@FILM.scene(T5, "left", DEEP)
def said(c, t):
    FER.draw(c, t); label(c, "a voice", 90, 900, t, T5 + 0.4, 70, "#E4674E", CREAM, weight=740, rot=-1.5); k = spring(t - S5 - 0.25, 1.3, 6)
    if k > 0: c.save(); c.translate(960, 700 + (1 - k) * 400); strip(c, 0, 0, 830, 250, CREAM, seed=5, shadow=1.4); wave(c, 40, 92, 750, 110, "#E4674E", 3, 46, prog(t, S5 + 0.3, S5 + 2.4), t, 0.3); draw_text(c, "“The ferry leaves at six forty”", 415, 206, 44, 640, INK, 1, "center"); c.restore()
T6 = C.cut("scene"); S6 = C.stop["scene"]
MOONCUT = [(T6, 0.45), (S6 + 0.3, 3.3), (S6 + 0.31, 5.95), (S6 + 3.2, 8.6)]      # Quick Look shows the film's first frame before it goes to 4:00: that moment is cut out
MOON = Stage("moon", "shots/01-space.jpg", T6, enter="rise", tmap=MOONCUT, look=[(T6, (935, 60, 2.0)), (S6 - 0.2, (935, 60, 2.0)), (S6 + 0.7, (640, 400, 1.06)), (S6 + 3.2, (640, 400, 1.2))])
@FILM.scene(T6, "up", DEEP)
def scene(c, t): MOON.draw(c, t); label(c, "a scene", 90, 900, t, T6 + 0.4, 70, "#A58BD0", INK, weight=740, rot=1.5)

T7 = C.cut("model"); T7B = w("model", "so") - 0.2
@FILM.scene(T7, "left", DEEP)
def space(c, t):
    shot(c, "01-space", t, start=T7, z=(1.0, 1.16), dur=6.5, speed=0.8)
    for i, (s, x, y, col) in enumerate([("words", 180, 190, CREAM), ("pictures", 1420, 170, "#E9B44C"), ("sound", 200, 560, "#E4674E"), ("video", 1500, 560, "#A58BD0")]): label(c, s, x, y, t, w("model", s) - 0.12, 78, col, INK if i != 2 else CREAM, weight=750, rot=[-3, 2, 2, -2][i], out=w("model", "one", 1) + 0.2)
    set_type(c, ["One space."], W / 2, 560, 190, t, w("model", "one", 1) - 0.05, CREAM, "#7FE0D6", ("space",), align="center")
MIX = Stage("mixed", "shots/01-space.jpg", T7B, enter="zoom", tmap=[(T7B, 0.6), (w("model", "ranks"), 2.8), (T7B + 4.5, 6.0)], look=[(T7B, (935, 60, 2.0)), (w("model", "question") + 0.2, (935, 60, 2.0)), (w("model", "everything") + 0.2, (600, 290, 1.38)), (T7B + 5, (600, 330, 1.45))])
@FILM.scene(T7B, "up", DEEP)
def ranks(c, t): MIX.draw(c, t); label(c, "one question, one list", W / 2, 930, t, w("model", "one", 3) - 0.1, 64, A, INK, align="center", weight=740, rot=-1)

# ---- a run of the other films, two beats each
T8 = C.cut("local"); CUTS = [("03-cover", 0.6), ("10-cover", 0.8), ("10-switch", 4.2), ("07-curtain", 0.9), ("07-curtain", 0.9)]; EDGE = [T8, w("local", "gpu") - 0.35, w("local", "neural") - 0.3, w("local", "your", 1) - 0.25, w("local", "stay") - 0.1]
@FILM.scene(T8, "left", DEEP)
def local(c, t):
    i = min(3, max(k for k in range(5) if t >= EDGE[k])) if t >= EDGE[0] else 0; n, s = CUTS[i]; d = t - EDGE[i]; cover(c, clip(n).at(s + d), 1.10 - 0.06 * ease_out(d / 1.4) + 0.012 * d)
    label(c, "on your Mac", 110, 900, t, w("local", "mac") - 0.3, 84, CREAM, INK, weight=750, rot=-1.5, out=EDGE[1] - 0.18); label(c, "GPU", 110, 900, t, EDGE[1] + 0.1, 84, "#EE7B30", INK, weight=760, rot=1, out=EDGE[2] - 0.18); label(c, "Neural Engine", 110, 900, t, EDGE[2] + 0.1, 84, A, INK, weight=760, rot=-1, out=EDGE[3] - 0.02); label(c, "your files stay where they are", 110, 900, t, EDGE[3] + 0.15, 84, CREAM, INK, weight=750, rot=1)
T9 = C.cut("agents")
@FILM.scene(T9, "up", DEEP)
def agents(c, t):
    shot(c, "08-hand", t, start=T9, z=(1.04, 1.12), dur=5, speed=1.1); label(c, "Claude Code", 90, 70, t, w("agents", "agents") - 0.05, 66, CREAM, INK, weight=740, rot=-1.5); label(c, "Codex", 90, 180, t, w("agents", "agents") + 0.2, 66, "#A58BD0", INK, weight=740, rot=1); label(c, "Cursor", 90, 290, t, w("agents", "agents") + 0.45, 66, CREAM, INK, weight=740, rot=-1)
T10 = C.cut("end")
@FILM.scene(T10, "left", DEEP)
def end(c, t): end_card(c, t, T10, "01", ["Omni for macOS.", "Free and", "open source."], "01-cover", sub="Search by meaning, on your Mac")
FILM.sound(S5 + 0.12, "memo-short", 1.0); FILM.sound(T1 - 0.35, "fall", 0.9); FILM.sound(T2 - 0.05, "thunk", 0.9)
