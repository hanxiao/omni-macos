"""Each film's first frame as the pictures the site, YouTube and the README show, from the 4K stills (render.py still <film> work/series/stills/NN.png 0).
site/omni/assets/films/<slug>.webp and .jpg (1280 x 720, the jpg is YouTube's thumbnail too), docs/assets/readme/films/<slug>.webp with a play mark and the length."""
import json, os
from PIL import Image, ImageDraw, ImageFont
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.join(HERE, "..", "..", ".."); SITE, README = os.path.join(ROOT, "site/omni/assets/films"), os.path.join(ROOT, "docs/assets/readme/films")
os.makedirs(SITE, exist_ok=True); os.makedirs(README, exist_ok=True)
for f in json.load(open(os.path.join(ROOT, "Tools/site/films.json")))["films"]:
    im = Image.open(os.path.join(HERE, "../work/series/stills", f["key"][:2] + ".png")).convert("RGB"); a = im.resize((1280, 720), Image.LANCZOS)
    a.save(f"{SITE}/{f['slug']}.jpg", quality=90, optimize=True); a.save(f"{SITE}/{f['slug']}.webp", quality=82, method=6)
    w = 1200 if f["key"].startswith("01") else 640; h = w * 9 // 16; k = 0.62 if w > 1000 else 1.0; b = im.resize((w, h), Image.LANCZOS).convert("RGBA"); s = 4; H = round(h * 0.115 * k); t = f"{round(f['length']) // 60}:{round(f['length']) % 60:02d}"; font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", int(H * 0.52 * s))
    tw = font.getlength(t) / s; W = round(H * 1.25 + tw + H * 0.1); o = Image.new("RGBA", (W * s, H * s), (0, 0, 0, 0)); d = ImageDraw.Draw(o); d.rounded_rectangle((0, 0, W * s - 1, H * s - 1), H * s // 2, fill=(20, 18, 16, 205)); x, y = H * 0.42 * s, H * 0.5 * s; r = H * 0.2 * s
    d.polygon([(x, y - r), (x, y + r), (x + r * 1.7, y)], fill="white"); d.text((H * 0.92 * s, y), t, fill="white", font=font, anchor="lm"); o = o.resize((W, H), Image.LANCZOS); m = round(h * 0.035); b.alpha_composite(o, (w - W - m, h - H - m)); b.convert("RGB").save(f"{README}/{f['slug']}.webp", quality=84, method=6)
