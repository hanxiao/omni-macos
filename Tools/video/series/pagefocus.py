# The paper's first page with its title block in focus and the rest out of it. usage: pagefocus.py <page.png> <out.png>
import sys; from PIL import Image, ImageFilter; import numpy as np
im = Image.open(sys.argv[1]).convert("RGB"); w, h = im.size; a = np.asarray(im, np.float32); y = np.linspace(0, 1, h)
def u(a0, b0): return np.clip((y - a0) / (b0 - a0), 0, 1)[:, None, None]
b1 = np.asarray(im.filter(ImageFilter.GaussianBlur(w / 260)), np.float32); b2 = np.asarray(im.filter(ImageFilter.GaussianBlur(w / 110)), np.float32)
o = a * (1 - u(0.250, 0.262)) + b1 * u(0.250, 0.262); k = u(0.27, 0.45); Image.fromarray((o * (1 - k) + b2 * k).astype(np.uint8)).save(sys.argv[2])
