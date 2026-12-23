# /// script
# dependencies = ["pillow"]
# ///
"""The README's moving picture: the site's first clip as an animated WebP with the window's own corners.
   uv run Tools/readme/demo.py        docs/assets/readme/demo-<light|dark>.webp from site/omni/assets/clips/boats-*.mp4"""
import os, subprocess
from PIL import Image, ImageDraw
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
W, H, FPS = 1400, 875, 12
mask = Image.new("L", (W * 4, H * 4), 0)
ImageDraw.Draw(mask).rounded_rectangle((4, 4, W * 4 - 5, H * 4 - 5), 25 * 4, fill=255)
mask = mask.resize((W, H), Image.LANCZOS)
for look in ("light", "dark"):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-ss", "0.3", "-i", f"{root}/site/omni/assets/clips/boats-{look}.mp4", "-vf",
                          f"fps={FPS},scale={W}:{H}:flags=lanczos", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], capture_output=True, check=True).stdout
    frames, times, last = [], [], None
    for i in range(0, len(raw), W * H * 3):
        px = raw[i:i + W * H * 3]
        if px == last: times[-1] += 1000 // FPS; continue
        last = px; f = Image.frombytes("RGB", (W, H), px); f.putalpha(mask); frames.append(f); times.append(1000 // FPS)
    times[-1] += 2600   # the results stay to be read
    out = f"{root}/docs/assets/readme/demo-{look}.webp"
    frames[0].save(out, save_all=True, append_images=frames[1:], duration=times, loop=0, quality=72, method=6, minimize_size=True)
    print(os.path.basename(out), len(frames), "frames", os.path.getsize(out))
