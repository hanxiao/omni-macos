# The series' drawing kit, on top of the launch film's core: one canvas of 1920x1080 units drawn at any scale, paper
# type, clips and app takes, a camera, wipes, and the few diagrams the films share. A film is a list of scenes.
import functools, glob, json, math, os, random, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "launch"))
import numpy as np
import skia
from PIL import Image
import core
from core import (clamp, lerp, prog, smooth, ease_out, ease_in, ease_io, expo_out, expo_io, back_out, spring, keys, rgb, SAMPLE,
                  img, sprite, draw_image, paper_rect, line, circle, glow, text_width, draw_text, CREAM, KRAFT, SOIL, DEEP, INK, TEAL, TEAL_INK, MUTED)
WORK = os.path.join(HERE, "..", "work", "series")
W, H, FPS = 1920, 1080, 60
HAND = 12                                              # paper moves this many times a second (stop motion, on fives)

ACCENT = {"01": "#4FBFB4", "02": "#E4674E", "03": "#E9B44C", "04": "#8DB36B", "05": "#3F6C9E", "06": "#7C9A5E",
          "07": "#5B5FA6", "08": "#A58BD0", "09": "#6FA8DC", "10": "#EE7B30"}

def mix(a, b, u):
    a, b = a.lstrip("#"), b.lstrip("#")
    return "#" + "".join(f"{round(lerp(int(a[i:i+2], 16), int(b[i:i+2], 16), u)):02x}" for i in (0, 2, 4))
def on_twos(t, n=HAND): return math.floor(t * n) / n
def paint(color, alpha=1.0, **k): return skia.Paint(AntiAlias=True, Color4f=rgb(color, alpha), **k)
def fill(c, color, alpha=1.0): c.drawRect(skia.Rect.MakeXYWH(-W, -H, 3 * W, 3 * H), paint(color, alpha))

class cam:
    """`with cam(c, x, y, zoom, rot):` the point (x, y) stands at the middle of the picture, `zoom` times as large."""
    def __init__(self, c, x=W / 2, y=H / 2, z=1.0, rot=0.0): self.c, self.a = c, (x, y, z, rot)
    def __enter__(self):
        x, y, z, r = self.a; c = self.c; c.save(); c.translate(W / 2, H / 2); c.rotate(r); c.scale(z, z); c.translate(-x, -y)
    def __exit__(self, *_): self.c.restore()
class layer:
    """Everything drawn inside, at one opacity."""
    def __init__(self, c, alpha, bounds=None): self.c, self.a, self.b = c, clamp(alpha), bounds
    def __enter__(self): self.c.saveLayerAlpha(self.b, int(self.a * 255)); return self
    def __exit__(self, *_): self.c.restore()

# ---------------------------------------------------------------- pictures
def _sk(a): return skia.Image.fromarray(a, colorType=skia.kRGBA_8888_ColorType, alphaType=skia.kUnpremul_AlphaType)
@functools.lru_cache(maxsize=24)
def picture(path, side=3840):
    im = Image.open(path if os.path.isabs(path) else os.path.join(WORK, path)).convert("RGBA")
    if max(im.size) > side: k = side / max(im.size); im = im.resize((round(im.width * k), round(im.height * k)), Image.LANCZOS)
    return _sk(np.asarray(im)).withDefaultMipmaps()
@functools.lru_cache(maxsize=12)
def blurred(path, radius=26, dim=0.0, tint="#1D1410"):
    """A plate out of focus, for the ground behind a window."""
    from PIL import ImageFilter
    im = Image.open(os.path.join(WORK, path)).convert("RGB").resize((960, 540), Image.LANCZOS).filter(ImageFilter.GaussianBlur(radius / 2))
    if dim: im = Image.blend(im, Image.new("RGB", im.size, tint), dim)
    return _sk(np.asarray(im.convert("RGBA"))).withDefaultMipmaps()
@functools.lru_cache(maxsize=6)
def _soft(path, radius, dim):
    from PIL import ImageFilter
    im = Image.open(path).convert("RGB").resize((960, 540), Image.BILINEAR).filter(ImageFilter.GaussianBlur(radius / 2)); im = Image.blend(im, Image.new("RGB", im.size, "#1D1410"), dim)
    return _sk(np.asarray(im.convert("RGBA"))).withDefaultMipmaps()
def living(c, name, u, radius=9, dim=0.4, z=1.05):
    """A clip out of focus and still moving, forth and back."""
    k = clip(name); d = k.length - 0.1; v = u % (2 * d); v = 2 * d - v if v > d else v
    cover(c, _soft(f"{k.dir}/{k.index[int(clamp(v * k.fps, 0, k.n - 1))]:05d}.jpg", radius, dim), z)
def cover(c, im, z=1.0, dx=0.0, dy=0.0, alpha=1.0):
    """A picture filling the frame, zoomed about its middle."""
    k = max(W / im.width(), H / im.height()) * z; w, h = im.width() * k, im.height() * k
    p = skia.Paint(AntiAlias=True); p.setAlphaf(clamp(alpha))
    c.drawImageRect(im, skia.Rect.MakeXYWH(W / 2 - w / 2 + dx, H / 2 - h / 2 + dy, w, h), SAMPLE, p)

class Frames:
    """A clip or a take as JPEG frames on disk, each different frame once; a frame is decoded when it is drawn."""
    def __init__(self, src, fps):
        self.dir = os.path.join(WORK, "frames", os.path.splitext(os.path.basename(src))[0]); self.fps = fps
        self.index = json.load(open(self.dir + "/index.json")); self.n = len(self.index); self.length = self.n / fps     # frames.py writes them
    def at(self, t): return _jpeg(f"{self.dir}/{self.index[int(clamp(t * self.fps + 1e-4, 0, self.n - 1))]:05d}.jpg")
@functools.lru_cache(maxsize=10)
def _jpeg(path): return skia.Image.MakeFromEncoded(skia.Data.MakeFromFileName(path)).makeRasterImage()

CUT = {"10-cover": (27, 57)}     # frames left out of a clip: the mole's face turns another colour there, and he stands the same on both sides
@functools.lru_cache(maxsize=None)
def clip(name):
    k = Frames(os.path.join(WORK, "shots", name + ".mp4"), 24)
    if name in CUT: a, b = CUT[name]; k.index = k.index[:a] + k.index[b:]; k.n = len(k.index); k.length = k.n / k.fps
    return k
@functools.lru_cache(maxsize=None)
def take(name):
    try: return Frames(os.path.join(WORK, "takes", name + ".mov"), 60)
    except FileNotFoundError: print("no take", name); return Blank()
class Blank:
    """Stands in for a take that has not been recorded."""
    def at(self, t): return _sk(np.full((1600, 2560, 4), 200, np.uint8))

SCENE = {"end": None}      # when the scene being drawn ends; the film says so
def shot(c, name, t, speed=1.0, start=0.0, z=(1.0, 1.0), dur=8.0, still=0.0, dx=0.0, dy=0.0):
    """An animated diorama from film time `start` on. Its first `still` seconds are the 4K still, which it then comes alive from."""
    u = t - start; k = clip(name); zoom = lerp(z[0], z[1], smooth(u / dur)) * 1.004
    if SCENE["end"]: speed = min(speed, (k.length - 0.06) / max(0.5, SCENE["end"] + 0.35 - start - still))     # never runs out: a slower take instead of a frozen last frame
    q = max(0.0, u - still) * speed
    if still and u < still + 0.25: cover(c, picture(f"shots/{name}.png"), zoom, dx, dy)
    if u >= still: cover(c, k.at(q), zoom, dx, dy, clamp((u - still) / 0.25) if still else 1.0)

# ---------------------------------------------------------------- paper type
@functools.lru_cache(maxsize=256)
def _letters(s, size, weight, color, kind="sans", tracking=None, grain=True):
    """A line of type cut from paper: the colour with paper fibre in it and a lit upper edge."""
    im, pad, base, wid = core.text_image(s, size, weight, "#FFFFFF", kind, tracking)
    m = im.toarray(colorType=skia.kRGBA_8888_ColorType)[..., 3].astype(np.float32) / 255; h, w = m.shape
    tex = _fibre(h, w) if grain else np.zeros((h, w), np.float32)
    col = np.array([int(color.lstrip("#")[i:i + 2], 16) for i in (0, 2, 4)], np.float32)
    e = max(1, round(size / 40)); lit = np.clip(m - np.roll(m, e, 0), 0, 1); low = np.clip(m - np.roll(m, -e, 0), 0, 1)
    rgbv = col[None, None] * (1 + 0.055 * tex[..., None]) + lit[..., None] * 34 - low[..., None] * 30
    a = np.dstack([np.clip(rgbv, 0, 255), m * 255]).astype(np.uint8)
    return _sk(a.copy()).withDefaultMipmaps(), pad, base, wid
@functools.lru_cache(maxsize=1)
def _fibre_src():
    g = np.asarray(Image.open(os.path.join(core.ASSETS, "tex-cream.png")).convert("L"), np.float32); g = g - g.mean(); return g / (g.std() + 1e-6)
def _fibre(h, w):
    f = _fibre_src(); ry, rx = -(-h // f.shape[0]), -(-w // f.shape[1]); return np.tile(f, (ry, rx))[:h, :w]

def letters(c, s, x, y, size, color=CREAM, weight=760, alpha=1.0, align="left", shadow=1.0, kind="sans", tracking=-0.028, scale=1.0, rot=0.0):
    """A line of paper type on its baseline. Returns its width."""
    if not s or alpha <= 0.002: return 0
    im, pad, base, wid = _letters(s, size, weight, color, kind, tracking)
    ox = {"left": 0, "center": wid / 2, "right": wid}[align]; w, h = im.width() / 2, im.height() / 2
    c.save(); c.translate(x, y); c.rotate(rot); c.scale(scale, scale)
    p = skia.Paint(AntiAlias=True); p.setAlphaf(clamp(alpha))
    if shadow > 0: k = size / 100; p.setImageFilter(skia.ImageFilters.DropShadow(3 * k, 6 * k, 6 * k, 6 * k, skia.Color(20, 12, 6, int(150 * shadow))))
    c.drawImageRect(im, skia.Rect.MakeXYWH(-ox - pad, -base, w, h), SAMPLE, p); c.restore(); return wid

def set_type(c, lines, x, y, size, t, t0, color=CREAM, accent=None, hot=(), lead=1.04, stagger=0.055, weight=760, align="left", out=None, shadow=1.0, still=False):
    """Lines of paper type put down word by word: each drops the last few pixels onto the page and settles. `hot` words take the accent."""
    i = 0; gone = ease_in(prog(t, out, out + 0.28)) if out is not None else 0.0
    if gone >= 1: return
    for n, s in enumerate(lines):
        words = s.split(" "); sp = text_width(" ", size, weight, "sans", -0.028) or size * 0.24
        ws = [_letters(w, size, weight, color, "sans", -0.028)[3] for w in words]; full = sum(ws) + sp * (len(words) - 1)
        cx = x - {"left": 0, "center": full / 2, "right": full}[align]
        for w, ww in zip(words, ws):
            d = 9.0 if still else t - (t0 + i * stagger); i += 1
            if d > 0:
                k = spring(d * 1.25, 1.5, 7.5); bare = w.strip(".,?!:").lower()
                letters(c, w, cx + ww / 2, y + n * size * lead + (1 - k) * -size * 0.34 - gone * size * 0.4, size, accent if accent and bare in hot else color, weight,
                        clamp(d / 0.09) * (1 - gone), "center", shadow * (1 + 0.8 * (1 - clamp(k))), scale=1 + 0.10 * (1 - clamp(k)), rot=(1 - clamp(k)) * (3 if i % 2 else -3))
            cx += ww + sp

def label(c, s, x, y, t, t0, size=34, paper=CREAM, ink=INK, out=None, align="left", kind="sans", weight=620, rot=0.0, icon=None, pad=None):
    """A strip of paper with a few words on it, slapped down. Returns its box (x, y, w, h)."""
    w0 = text_width(s, size, weight, kind); pad = size * 0.62 if pad is None else pad; w, h = w0 + 2 * pad + (size * 1.1 if icon else 0), size * 1.72
    x = x - {"left": 0, "center": w / 2, "right": w}[align]
    d = t - t0; gone = ease_in(prog(t, out, out + 0.22)) if out is not None else 0.0
    if d <= 0 or gone >= 1: return x, y, w, h
    k = spring(d * 1.3, 1.6, 8.0); c.save(); c.translate(x + w / 2, y + h / 2); c.rotate(rot + (1 - clamp(k)) * -5); z = 1 + 0.22 * (1 - k); c.scale(z, z)
    with layer(c, clamp(d / 0.08) * (1 - gone), skia.Rect.MakeXYWH(-w / 2 - 40, -h / 2 - 40, w + 80, h + 90)):
        strip(c, -w / 2, -h / 2, w, h, paper, seed=len(s) * 7 + ord(s[0]))
        if icon: icon(c, -w / 2 + pad + size * 0.35, 0, size)
        draw_text(c, s, -w / 2 + pad + (size * 1.1 if icon else 0), size * 0.355, size, weight, ink, 1, "left", kind)
    c.restore(); return x, y, w, h

# ---------------------------------------------------------------- cut paper
@functools.lru_cache(maxsize=512)
def cut_path(w, h, seed=0, rough=2.2, radius=5.0):
    """A rectangle as scissors cut it: its edges a little off true."""
    r = random.Random(seed); p = skia.Path(); pts = []
    def side(x0, y0, x1, y1):
        n = max(2, int(math.hypot(x1 - x0, y1 - y0) / 130))
        for i in range(n):
            u = i / n; pts.append((lerp(x0, x1, u) + r.uniform(-rough, rough), lerp(y0, y1, u) + r.uniform(-rough, rough)))
    side(0, 0, w, 0); side(w, 0, w, h); side(w, h, 0, h); side(0, h, 0, 0)
    p.moveTo(*pts[0]); [p.lineTo(*q) for q in pts[1:]]; p.close(); return p
def sheet(c, path, color, shadow=1.0, alpha=1.0, texture=0.5, depth=1.0):
    """A path filled with coloured paper, its shadow under it."""
    if shadow > 0:
        sp = skia.Paint(AntiAlias=True, Color=skia.Color(24, 14, 8, int(105 * shadow * alpha))); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 7 * depth))
        c.save(); c.translate(3 * depth, 8 * depth); c.drawPath(path, sp); c.restore()
    c.drawPath(path, paint(color, alpha))
    if texture:
        b = path.getBounds(); tx = _fibre_image(); c.save(); c.clipPath(path, True); p = skia.Paint(AntiAlias=True); p.setAlphaf(texture * alpha); p.setBlendMode(skia.BlendMode.kOverlay)
        k = 0.62; x0 = math.floor(b.left() / (tx.width() * k)) * tx.width() * k; y0 = math.floor(b.top() / (tx.height() * k)) * tx.height() * k
        y = y0
        while y < b.bottom():
            x = x0
            while x < b.right(): c.drawImageRect(tx, skia.Rect.MakeXYWH(x, y, tx.width() * k, tx.height() * k), SAMPLE, p); x += tx.width() * k
            y += tx.height() * k
        c.restore()
    e = paint("#FFFFFF", 0.20 * alpha, Style=skia.Paint.kStroke_Style, StrokeWidth=1.4); c.save(); c.clipPath(path, True); c.translate(0.6, 1.1); c.drawPath(path, e); c.restore()
@functools.lru_cache(maxsize=1)
def _fibre_image():
    f = _fibre_src()[:1200, :1200]; f = np.concatenate([np.concatenate([f, f[:, ::-1]], 1), np.concatenate([f[::-1], f[::-1, ::-1]], 1)], 0)
    g = np.clip(128 + 26 * f, 0, 255).astype(np.uint8); return _sk(np.dstack([g, g, g, np.full_like(g, 255)]).copy()).withDefaultMipmaps()
def strip(c, x, y, w, h, color=CREAM, seed=1, shadow=1.0, alpha=1.0, rough=1.6, texture=0.5):
    c.save(); c.translate(x, y); sheet(c, cut_path(round(w), round(h), seed, rough), color, shadow, alpha, texture); c.restore()
def disc(c, x, y, r, color, shadow=1.0, alpha=1.0, seed=3, wob=0.02):
    rnd = random.Random(seed); p = skia.Path(); n = 40; pts = [(x + math.cos(i / n * 2 * math.pi) * r * (1 + rnd.uniform(-wob, wob)), y + math.sin(i / n * 2 * math.pi) * r * (1 + rnd.uniform(-wob, wob))) for i in range(n)]
    p.moveTo(*pts[0])
    for i in range(n):
        a, b = pts[i], pts[(i + 1) % n]; p.quadTo(a[0], a[1], (a[0] + b[0]) / 2, (a[1] + b[1]) / 2)
    p.close(); sheet(c, p, color, shadow, alpha)
def string(c, pts, color, width=6.0, u=1.0, shadow=0.7):
    """A thread laid through points, drawn on up to `u`."""
    p = skia.Path(); p.moveTo(*pts[0])
    if len(pts) == 2: p.lineTo(*pts[1])
    else:
        for i in range(1, len(pts) - 1):
            a, b = pts[i], pts[i + 1]; q = b if i == len(pts) - 2 else ((a[0] + b[0]) / 2, (a[1] + b[1]) / 2); p.quadTo(a[0], a[1], *q)
    if u < 0.999:
        m = skia.PathMeasure(p, False); s = skia.Path(); m.getSegment(0, m.getLength() * max(0.0005, u), s, True); p = s
    k = dict(Style=skia.Paint.kStroke_Style, StrokeWidth=width, StrokeCap=skia.Paint.kRound_Cap)
    if shadow: sp = skia.Paint(AntiAlias=True, Color=skia.Color(24, 14, 8, int(100 * shadow)), **k); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 4)); c.save(); c.translate(2, 6); c.drawPath(p, sp); c.restore()
    c.drawPath(p, paint(color, **k)); c.drawPath(p, paint("#FFFFFF", 0.22, **{**k, "StrokeWidth": max(1, width * 0.28)}))
    m = skia.PathMeasure(p, False); e, _ = m.getPosTan(m.getLength()); return e.x(), e.y()

def strata(c, color, base=CREAM, seed=5, t=0.0, top=True):
    """The ground of a diagram: a sheet of paper with the film's colour showing under its cut edges."""
    fill(c, base); sheet(c, _hill(seed, 0, 0), base, 0, texture=0.35)
    for i, (col, y) in enumerate([(mix(color, "#000000", 0.18), 1000), (color, 1026), (mix(color, "#FFFFFF", 0.35), 1052)]):
        sheet(c, _hill(seed + i, y + 3 * math.sin(t * 0.7 + i), 13), col, 0.55)
@functools.lru_cache(maxsize=64)
def _hill_unit(seed, amp):
    r = random.Random(seed); return [r.uniform(-amp, amp) for _ in range(12)]
def _hill(seed, y, amp):
    p = skia.Path(); o = _hill_unit(seed, amp); p.moveTo(-60, y + o[0])
    for i in range(11): x = -60 + 190 * i; p.quadTo(x + 95, y + o[i] * 1.6, x + 190, y + (o[i] + o[i + 1]) / 2)
    p.lineTo(W + 200, H + 60); p.lineTo(-60, H + 60); p.close(); return p

# ---------------------------------------------------------------- the app
@functools.lru_cache(maxsize=8)
def _corner(w, h, r):
    p = skia.Path(); p.addRRect(skia.RRect.MakeRectXY(skia.Rect.MakeWH(w, h), r, r)); return p
def window(c, im, x, y, w, shadow=1.0, alpha=1.0, radius=0.0125, crop=3):
    """A window of the app, its corners cut again (the recording's are black)."""
    h = w * im.height() / im.width(); r = w * radius * 1.3
    if shadow > 0:
        sp = skia.Paint(AntiAlias=True, Color=skia.Color(18, 10, 5, int(130 * shadow * alpha))); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, w * 0.02))
        c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x + w * 0.004, y + w * 0.018, w * 0.992, h), r, r), sp)
    c.save(); c.translate(x, y); c.clipPath(_corner(round(w, 2), round(h, 2), r), True); p = skia.Paint(AntiAlias=True); p.setAlphaf(alpha)
    c.drawImageRect(im, skia.Rect.MakeLTRB(crop, crop, im.width() - crop, im.height() - crop), skia.Rect.MakeWH(w, h), SAMPLE, p); c.restore()

class Stage:
    """A take on its ground, seen by a camera. Places are window points (1280x800), `look` is [(film time, (x, y, zoom)), ...]."""
    WX, WY, WW = 250, 96, 1420                           # the window at rest: 1420 units wide
    def __init__(self, name, plate, t0, offset=0.0, look=((0, (640, 400, 1.0)),), speed=1.0, dim=0.0, blur=26, enter="rise", freeze=None, tmap=None):
        self.tmap = tmap
        self.name, self.plate, self.t0, self.off, self.look, self.speed, self.dim, self.blur, self.enter, self.freeze = name, plate, t0, offset, list(look), speed, dim, blur, enter, freeze
        self.k = self.WW / 1280
    def pt(self, x, y): return self.WX + x * self.k, self.WY + y * self.k
    def view(self, t):
        x, y, z = keys(t, self.look, expo_io if len(self.look) > 1 else smooth); px, py = self.pt(x, y)
        if z <= 1.001: px, py = W / 2, H / 2 + (0 if z > 0.999 else 0)
        else: u = clamp((z - 1) / 0.25); px, py = lerp(W / 2, px, u), lerp(H / 2, py, u)
        hw, hh = W / 2 / z, H / 2 / z
        return clamp(px, hw - 40 * (z - 1), W - hw + 40 * (z - 1)), clamp(py, hh - 40 * (z - 1), H - hh + 40 * (z - 1)), z
    def __enter__(self): return self
    def __exit__(self, *_): pass
    def draw(self, c, t, over=None, spot=None):
        x, y, z = self.view(t); g = 1 + (z - 1) * 0.35; drift = 1.03 + 0.012 * math.sin(t * 0.4)
        cover(c, blurred(self.plate, self.blur, self.dim), g * drift, -(x - W / 2) * 0.3, -(y - H / 2) * 0.3)
        u = expo_out(prog(t, self.t0, self.t0 + 0.9)) if self.enter else 1.0
        with cam(c, x, y, z):
            c.save()
            if self.enter == "rise": c.translate(0, (1 - u) * 620); c.translate(W / 2, H); c.rotate((1 - u) * 3.0); c.translate(-W / 2, -H)
            elif self.enter == "left": c.translate(-(1 - u) * 1500, 0)
            elif self.enter == "zoom": c.translate(W / 2, H / 2); c.scale(0.86 + 0.14 * u, 0.86 + 0.14 * u); c.translate(-W / 2, -H / 2)
            tt = self.off + (t - self.t0) * self.speed if not self.tmap else keys(t, self.tmap, lambda u: u)
            if self.freeze is not None: tt = min(tt, self.freeze)
            window(c, take(self.name).at(tt), self.WX, self.WY, self.WW, 1.0, 1.0 if self.enter != "zoom" else clamp(u * 2))
            if spot: self._spot(c, t, *spot)
            if over: over(c, t, self)
            c.restore()
    def _spot(self, c, t, box, t0, t1, strength=0.5):
        a = smooth(prog(t, t0, t0 + 0.35)) * (1 - smooth(prog(t, t1 - 0.3, t1))) * strength
        if a <= 0: return
        x, y = self.pt(box[0], box[1]); w, h = box[2] * self.k, box[3] * self.k; p = skia.Path(); p.setFillType(skia.PathFillType.kEvenOdd)
        p.addRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(self.WX, self.WY, self.WW, self.WW * 0.625), 22, 22)); p.addRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x, y, w, h), 12, 12))
        q = paint("#1A100A", a); q.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 5)); c.save(); c.clipPath(_shift(_corner(self.WW, self.WW * 0.625, self.WW * 0.0162), self.WX, self.WY), True); c.drawPath(p, q); c.restore()
def _shift(p, x, y): q = skia.Path(p); q.offset(x, y); return q

def pointer(c, x, y, press=0.0, size=34):
    """The macOS arrow, with a ring as it clicks (`press` 0..1)."""
    if 0 < press < 1: circle(c, x, y, 12 + 46 * ease_out(press), "#0A84FF", 0.55 * (1 - press), 5)
    p = skia.Path(); k = size / 24
    for i, (a, b) in enumerate([(0, 0), (0, 17), (3.9, 13.4), (6.6, 19.6), (9.4, 18.4), (6.8, 12.4), (12, 12.2)]): (p.moveTo if i == 0 else p.lineTo)(x + a * k, y + b * k)
    p.close(); sp = skia.Paint(AntiAlias=True, Color=skia.Color(0, 0, 0, 90)); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 4)); c.save(); c.translate(1, 4); c.drawPath(p, sp); c.restore()
    c.drawPath(p, paint("#FFFFFF", 1, Style=skia.Paint.kStroke_Style, StrokeWidth=3.6 * k * 0.7, StrokeJoin=skia.Paint.kRound_Join)); c.drawPath(p, paint("#000000"))
def cursor(c, t, stage, path, clicks=()):
    """An arrow over the window: path [(film time, (window x, y)), ...]; it leaves when the path ends."""
    if t < path[0][0] or t > path[-1][0] + 0.5: return
    x, y = keys(t, path, ease_io); px, py = stage.pt(x, y); press = max([prog(t, k, k + 0.45) if k <= t < k + 0.45 else 0 for k in clicks] or [0])
    with layer(c, clamp((t - path[0][0]) / 0.15) * (1 - prog(t, path[-1][0] + 0.2, path[-1][0] + 0.5))): pointer(c, px, py, press, 30)

# ---------------------------------------------------------------- wipes: sheets of paper pulled across the cut
def wipe(c, t, cut, color, how="left", dur=0.62, seed=0):
    """Three sheets cross the picture; the middle of the wipe, when they cover it, is the cut."""
    u = (t - cut) / dur + 0.5
    if not 0 < u < 1: return
    cols = [mix(color, "#FFFFFF", 0.45), color, mix(color, "#1A0F08", 0.35)]
    order = [(cols[0], 0.0), (cols[1], 0.07), (cols[2], 0.14)]
    for i, (col, lag) in enumerate(order):
        a = ease_io(clamp((u - lag * 0.5) / 0.62)); b = ease_io(clamp((u - 0.38 + lag * 0.5 - 0.07) / 0.62))    # leading and trailing edges
        lo, hi = b, a
        if hi - lo <= 0.001: continue
        span = {"left": W, "right": W, "up": H, "down": H}[how] + 260; p = skia.Path(); o = _hill_unit(seed * 7 + i, 34); L = H if how in ("left", "right") else W; n = 9
        e0 = [lo * span - 130 + o[j % 12] * 1.0 for j in range(n + 1)]; e1 = [hi * span - 130 + o[(j + 3) % 12] for j in range(n + 1)]
        if hi >= 1: e1 = [span + 80] * (n + 1)
        if lo <= 0: e0 = [-200] * (n + 1)
        pts = [(e1[j], j / n * L * 1.02 - 8) for j in range(n + 1)] + [(e0[j], j / n * L * 1.02 - 8) for j in range(n, -1, -1)]
        f = {"right": lambda q: q, "left": lambda q: (W - q[0], q[1]), "down": lambda q: (q[1], q[0]), "up": lambda q: (q[1], H - q[0])}[how]
        q = [f(z) for z in pts]; p.moveTo(*q[0]); [p.lineTo(*z) for z in q[1:]]; p.close(); sheet(c, p, col, 1.2, depth=3, texture=0.22)
def iris(c, t, cut, color, x=W / 2, y=H / 2, dur=0.9, opening=True):
    """A burrow opens (or closes) over the picture: rings of paper with the next scene in the hole. Draw the next scene inside `hole`."""
    u = clamp((t - cut) / dur); return 40 + 1250 * (expo_io(u) if opening else 1 - expo_io(u))
def in_hole(c, t, cut, draw_next, color, x=W / 2, y=H / 2, dur=0.95):
    """The next scene seen through a hole that opens from (x, y); true once it fills the frame."""
    u = clamp((t - cut) / dur)
    if u <= 0: return False
    if u >= 1: draw_next(c); return True
    r = 1300 * expo_io(u)
    for i, col in enumerate([mix(color, "#1A0F08", 0.45), color, mix(color, "#FFFFFF", 0.5)]):
        if r > 2: disc(c, x, y, r + (3 - i) * 26 * min(1, r / 120), col, 1.0, seed=11 + i, wob=0.018)
    c.save(); p = skia.Path(); p.addCircle(x, y, r); c.clipPath(p, True); draw_next(c); c.restore(); return False

def big_strips(c, lines, x, y, size, t, t0, color=CREAM, ink=INK, accent=None, rots=(-2.0, 1.2, -1.0), still=False, out=None, gap=0.16, align="left"):
    """A title on wide strips of paper, one a line: for a picture with no empty place to set type on."""
    yy = y
    for i, s in enumerate(lines):
        w = text_width(s, size, 780, "sans", -0.03) + size * 0.62; h = size * 1.22; d = 9 if still else t - (t0 + i * 0.12); g = ease_in(prog(t, out + i * 0.05, out + 0.25 + i * 0.05)) if out is not None else 0
        xx = x - {"left": 0, "center": w / 2, "right": w}[align]
        if d > 0 and g < 1:
            k = spring(d * 1.2, 1.5, 7.5); c.save(); c.translate(xx + w / 2 - g * 700, yy + h / 2); c.rotate(rots[i % 3] + (1 - clamp(k)) * 6 - g * 12); z = 1 + 0.18 * (1 - k); c.scale(z, z)
            hot = accent and i == len(lines) - 1
            with layer(c, clamp(d / 0.08) * (1 - g), skia.Rect.MakeXYWH(-w / 2 - 60, -h / 2 - 60, w + 120, h + 130)):
                strip(c, -w / 2, -h / 2, w, h, accent if hot else color, seed=i + 3, rough=2.6, shadow=1.3)
                letters(c, s, 0, size * 0.355, size, CREAM if hot else ink, 780, 1, "center", 0.35 if hot else 0.0, tracking=-0.03)
            c.restore()
        yy += h * (1 - gap) + size * 0.06

def bubble_thumb(c, im, x, y, w, rot=0.0, border=0.05, color="#FFFFFF", shadow=1.0, alpha=1.0, scale=1.0, foot=0.0):
    """A picture as a print: a white border, thicker at the foot when `foot`."""
    h = w * im.height() / im.width(); b = w * border; c.save(); c.translate(x, y); c.rotate(rot); c.scale(scale, scale)
    with layer(c, alpha, skia.Rect.MakeXYWH(-w, -h - w * 0.3, 2 * w, 2 * h + w)) if alpha < 0.999 else plain():
        strip(c, -w / 2 - b, -h / 2 - b, w + 2 * b, h + 2 * b + w * foot, color, seed=int(abs(x) + abs(y)) % 97, rough=1.0, shadow=shadow, texture=0.25)
        c.drawImageRect(im, skia.Rect.MakeXYWH(-w / 2, -h / 2, w, h), SAMPLE, skia.Paint(AntiAlias=True))
    c.restore()
class plain:
    def __enter__(self): return self
    def __exit__(self, *_): pass
@functools.lru_cache(maxsize=128)
def small(path, w=480, crop=None):
    """A small picture, cropped to an aspect ratio, for prints and tiles."""
    im = Image.open(path if os.path.isabs(path) else os.path.join(WORK, path)).convert("RGB")
    if crop:
        a = im.width / im.height
        if a > crop: q = im.height * crop; im = im.crop((round((im.width - q) / 2), 0, round((im.width + q) / 2), im.height))
        else: q = im.width / crop; im = im.crop((0, round((im.height - q) / 2), im.width, round((im.height + q) / 2)))
    im = im.resize((w, round(w * im.height / im.width)), Image.LANCZOS); return _sk(np.asarray(im.convert("RGBA"))).withDefaultMipmaps()
def wave(c, x, y, w, h, color, seed=1, n=34, u=1.0, t=0.0, live=0.0):
    """A strip of sound: bars of paper."""
    r = random.Random(seed); s = w / n
    for i in range(int(n * u)):
        a = (0.18 + 0.82 * abs(math.sin(i * 0.55 + seed) * math.sin(i * 0.21 + seed * 2)) * r.uniform(0.6, 1)) * (1 + live * 0.35 * math.sin(t * 13 + i * 1.7))
        c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x + i * s + s * 0.2, y - a * h / 2, s * 0.6, a * h), s * 0.3, s * 0.3), paint(color))
def text_block(c, x, y, w, rows, color=MUTED, seed=1, lead=15, thick=5):
    r = random.Random(seed)
    for i in range(rows): q = w * (r.uniform(0.82, 1.0) if i < rows - 1 else r.uniform(0.35, 0.7)); c.drawRRect(skia.RRect.MakeRectXY(skia.Rect.MakeXYWH(x, y + i * lead, q, thick), thick / 2, thick / 2), paint(color, 0.75))

# ---------------------------------------------------------------- credibility: the paper itself
def paper_page(c, x, y, w, t, t0, rot=-4.0, page="paper-1.png", accent=None):
    """The first page of the paper, laid down."""
    im = picture(page, 2600); h = w * im.height() / im.width(); d = t - t0
    if d <= 0: return
    k = spring(d, 1.3, 6.5); c.save(); c.translate(x + w / 2, y + h / 2 + (1 - k) * 520); c.rotate(rot + (1 - clamp(k)) * 9)
    for i in (2, 1):
        c.save(); c.rotate(i * 1.7); c.translate(i * 5, i * 5); strip(c, -w / 2, -h / 2, w, h, mix(CREAM, KRAFT, 0.12 * i), seed=i, texture=0.3); c.restore()
    sp = skia.Paint(AntiAlias=True, Color=skia.Color(24, 14, 8, 110)); sp.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, 14)); c.drawRect(skia.Rect.MakeXYWH(-w / 2 + 4, -h / 2 + 10, w, h), sp)
    c.drawImageRect(im, skia.Rect.MakeXYWH(-w / 2, -h / 2, w, h), SAMPLE, skia.Paint(AntiAlias=True)); c.restore()

def paper_scene(c, t, t0, film, plate, at, side="left", rot=-5.0, note="arXiv 2608.05543", ink=None):
    """The paper laid over the film's own scene, out of focus behind it."""
    col = ACCENT[film]; living(c, plate, t - t0, 16, 0.38, 1.06); d = t - t0; ink = ink or (CREAM if film in ("02", "05", "07", "10") else INK)
    x, lx = (240, 1000) if side == "left" else (880, 130)
    with cam(c, W / 2, H / 2, 1 + 0.018 * d): paper_page(c, x, 110, 800, t, t0 + 0.12, rot=rot if side == "left" else -rot)
    label(c, "NeurIPS workshop paper", lx, 540, t, at, 58, col, ink, weight=720, rot=1.5 if side == "left" else -1.5)
    label(c, note, lx + 50, 662, t, at + 0.28, 48, CREAM, INK, weight=660, rot=-1)

def end_card(c, t, t0, film, lines, plate, sub="Free and open source for macOS"):
    """The last card: the feature in a line, where to get it, where to read about it. Its right half stays clear for YouTube's end screen."""
    color = ACCENT[film]; living(c, plate, t - t0, 9, 0.46, 1.05 + 0.012 * (t - t0))
    c.drawRect(skia.Rect.MakeWH(W, H), skia.Paint(Shader=skia.GradientShader.MakeLinear([skia.Point(0, 0), skia.Point(W * 0.72, 0)], [skia.Color(20, 14, 10, 150), skia.Color(20, 14, 10, 0)])))      # the words on dark, whatever the plate
    icon = picture(os.path.join(HERE, "..", "..", "..", "site", "omni", "assets", "icon.png"), 512); k = spring((t - t0 - 0.1) * 1.1, 1.4, 6.5)
    if k > 0: draw_image(c, icon, 200, 250, w=170 * k, shadow=0.9)
    set_type(c, lines, 118, 470, 92, t, t0 + 0.2, CREAM, color, stagger=0.05)
    y = 470 + 92 * 1.04 * (len(lines) - 1)
    label(c, "hanxiao.io/omni", 118, y + 74, t, t0 + 0.9, 44, mix(color, "#FFFFFF", 0.25 if film not in ("05", "07") else 0.62), INK, weight=700)
    a = smooth(prog(t, t0 + 1.2, t0 + 1.7)); draw_text(c, sub, 120, y + 232, 42, 620, CREAM, a); draw_text(c, "Paper: arXiv 2608.05543", 120, y + 292, 42, 620, CREAM, a)

# ---------------------------------------------------------------- frames to video
_post = {}
def grade(a, t, s):
    """Grain and a soft vignette, on an HxWx3 float frame."""
    h, w = a.shape[:2]
    if (h, w) not in _post:
        rng = np.random.default_rng(7); g = rng.normal(0, 1, (4, h, w)).astype(np.float32)
        if s > 1: g = np.stack([(q + np.roll(q, 1, 0) + np.roll(q, 1, 1) + np.roll(q, (1, 1), (0, 1))) * 0.62 for q in g])
        yy, xx = np.mgrid[0:h, 0:w].astype(np.float32); d = ((xx - w / 2) / (w / 2)) ** 2 + ((yy - h / 2) / (h / 2)) ** 2
        _post[(h, w)] = g, (1 - 0.09 * np.clip(d - 0.25, 0, None))[..., None]
    g, v = _post[(h, w)]; a *= v; a += g[int(t * 24) % 4][..., None] * 2.1; return np.clip(a, 0, 255, out=a)
