"""Gathers the film's own material out of the demo home: the day's screenshots, and photos by subject (asked of the isolated Omni itself).
usage: pics.py <stage scratch> <frames dir> <pictures dir>"""
import json, os, shutil, subprocess, sys
from PIL import Image, ImageOps
R, F, P = sys.argv[1:4]; OUT = "../work/series/pics"; os.makedirs(OUT + "/shots", exist_ok=True); os.makedirs(OUT + "/photos", exist_ok=True)
n = 0
for line in open(F + "/times.txt"):
    d = f"{F}/{line.split()[0]}"
    for f in sorted(os.listdir(d)) if os.path.isdir(d) else [line.split()[0]]:
        if f.lower().endswith((".png", ".jpg")): n += 1; Image.open(f"{d}/{f}" if os.path.isdir(d) else d).convert("RGB").resize((1920, 1080), Image.LANCZOS).save(f"{OUT}/shots/{n:02d}.jpg", quality=93)
THEMES = {"trains": "a train at a station", "water": "a boat on calm water", "sunset": "sunset over the sea", "food": "a plate of food on a table", "pizza": "a pizza", "dogs": "a dog", "cats": "a cat sleeping", "bedroom": "a bedroom with a bed", "grazing": "cows and sheep grazing", "bathroom": "a bathroom sink", "planes": "an airplane", "snow": "skiing in the snow", "tennis": "a tennis player", "laptop": "a laptop on a desk", "kites": "flying a kite", "flowers": "flowers in a vase", "clock": "a clock on a building", "surf": "a surfer on a wave"}
groups, used = {}, set()
for k, q in THEMES.items():
    r = json.loads(subprocess.run([R + "/Omni.app/Contents/Helpers/omni", "--socket", R + "/omni.sock", "--no-launch", "--json", "search", q, "--kinds", "image", "--folder", P, "--top-k", "14"], capture_output=True, text=True).stdout); g = []
    for h in r.get("results", []):
        p = h.get("path") or h.get("file")
        if not p or p in used or "Paintings" in p or len(g) == 9: continue
        used.add(p); im = ImageOps.exif_transpose(Image.open(p)).convert("RGB"); im.thumbnail((720, 720), Image.LANCZOS); name = f"{k}-{len(g)}.jpg"; im.save(f"{OUT}/photos/{name}", quality=90); g.append([name, os.path.basename(p)])
    groups[k] = g
json.dump(groups, open(OUT + "/photos/groups.json", "w"), indent=1); print(n, {k: len(v) for k, v in groups.items()})
