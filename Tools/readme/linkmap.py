# /// script
# dependencies = ["pillow", "numpy"]
# ///
"""The README's moving picture of Settings > Linked Macs, from the takes of Tools/readme/linkmap.sh.

   uv run Tools/readme/linkmap.py check <take.mov>   the frames that break the motion; exit 1 if there is one
   uv run Tools/readme/linkmap.py <scratch>          docs/assets/readme/linked-macs-<light|dark>.webp

A frame breaks the motion when the drawing stands somewhere else in it: the lights move 46 points a second, so one
frame differs from the next by about the same every time, and such a frame is many times that from the frame before
it and from the one after it, which are like each other. Until 0.25.4 the map drew one in every 0.85 s (link.md,
"The map in Settings"). A frame the recorder held (6 in 100, with the map or with any other moving picture) is counted beside them.

The picture is one turn of the lights, which is 78 / 46 s, as a loop: the window as the window server draws it
(corners, shadow: `shotwin`, as the README's other pictures), with the recorded window inside it frame by frame."""
import os, subprocess, sys
import numpy as np
from PIL import Image

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
FPS, TURN = 60, 78 / 46          # the take's rate; LinkMapView's gap / speed
STEP = 2                         # every second frame: 30 a second


def size(mov):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                          "-of", "csv=p=0", mov], capture_output=True, text=True, check=True).stdout.strip().split(",")
    return int(out[0]), int(out[1])


def frames(mov, scale=1, gray=False, start=0.0, count=None):
    w, h = size(mov)
    w, h = w // scale, h // scale
    cmd = ["ffmpeg", "-v", "error", "-ss", f"{start:.4f}", "-i", mov]
    if count: cmd += ["-frames:v", str(count)]
    cmd += ["-vf", f"scale={w}:{h}:flags=area", "-f", "rawvideo", "-pix_fmt", "gray" if gray else "rgb24", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(raw, np.uint8).reshape((-1, h, w) if gray else (-1, h, w, 3))


def check(mov, quiet=False):
    f = frames(mov, scale=2, gray=True).astype(np.int16)
    one = np.abs(np.diff(f, axis=0)).sum((1, 2)).astype(np.float64)          # a frame against the one before it
    two = np.abs(f[2:] - f[:-2]).sum((1, 2)).astype(np.float64)              # against the one before that
    moving = one[one > 0]
    step = float(np.median(moving)) if len(moving) else 0.0
    # Somewhere else for a frame: unlike the frame before it and the one after it, which are like each other. A
    # frame the recorder held and the longer step after it are not that, nor is a frame the app drew late.
    broken = [j for j in range(1, len(f) - 1)
              if step and one[j - 1] > 3 * step and one[j] > 3 * step and two[j - 1] < 0.5 * min(one[j - 1], one[j])]
    held = int((one < step / 10).sum())
    if not quiet:
        print(f"{os.path.basename(mov)}: {len(f)} frames, a frame's step {step:.0f} (largest {one.max() / max(step, 1):.1f}x), "
              f"{held} held, {len(broken)} broken{': ' + ' '.join(map(str, broken[:40])) if broken else ''}")
    return broken, step, len(f)


def picture(scratch, look):
    mov = f"{scratch}/mov/linked-macs-{look}.mov"
    broken, _, n = check(mov)
    if broken: sys.exit(f"{mov}: a take with broken frames is not the README's picture")
    whole = Image.open(f"{scratch}/png/linked-macs-{look}.png").convert("RGBA")          # with its shadow
    flat = np.asarray(Image.open(f"{scratch}/png/linked-macs-{look}-flat.png").convert("RGBA"))   # the window alone
    w, h = size(mov)
    if flat.shape[:2] != (h, w): sys.exit(f"the window is {flat.shape[1]}x{flat.shape[0]} and the take {w}x{h}")
    # Where the window is in the picture with its shadow: the shadow is wider below than above.
    base = np.asarray(whole)
    dx = (base.shape[1] - w) // 2
    strip = flat[:, w // 2 - 40:w // 2 + 40, :3].astype(np.int32)
    dy = min(range(base.shape[0] - h + 1), key=lambda y: np.abs(base[y:y + h, dx + w // 2 - 40:dx + w // 2 + 40, :3].astype(np.int32) - strip).sum())
    count = round(TURN * FPS / STEP)
    # The turn with the evenest steps in it: the recorder holds a frame now and then, and the next is two steps on.
    g = frames(mov, scale=2, gray=True).astype(np.int16)
    two = np.abs(g[STEP:] - g[:-STEP]).sum((1, 2)).astype(np.float64)
    usual = float(np.median(two))
    def uneven(t):   # the step that is farthest from the usual one, the one that closes the loop among them
        closes = float(np.abs(g[t + count * STEP] - g[t]).sum())
        return max(float(np.abs(two[t:t + (count - 1) * STEP:STEP] - usual).max()), closes)
    first = min(range(2 * FPS, len(g) - (count + 1) * STEP), key=uneven)
    f = frames(mov, start=first / FPS, count=count * STEP + 1)
    # One turn later the picture is the same one, or the loop would jump where it closes.
    turn = np.abs(f[count * STEP].astype(np.int16) - f[0]).sum() / max(1, np.abs(f[STEP].astype(np.int16) - f[0]).sum())
    inside = flat[..., 3] == 255
    off = np.abs(f[0].astype(np.int16) - flat[..., :3])[h * 2 // 3:][inside[h * 2 // 3:]]   # below the map nothing moves
    out, ms = [], []
    for k in range(count):
        px = base.copy()
        px[dy:dy + h, dx:dx + w, :3][inside] = f[k * STEP][inside]
        out.append(Image.fromarray(px, "RGBA"))
        ms.append(round((k + 1) * TURN * 1000 / count) - round(k * TURN * 1000 / count))
    path = f"{root}/docs/assets/readme/linked-macs-{look}.webp"
    out[0].save(path, save_all=True, append_images=out[1:], duration=ms, loop=0, quality=92, method=6, minimize_size=True)
    print(f"{os.path.basename(path)} {base.shape[1]}x{base.shape[0]}, {count} frames in {sum(ms)} ms from frame {first} "
          f"(steps within {uneven(first) / usual:.2f} of the usual one), {os.path.getsize(path)} bytes; the window at {dx},{dy}; "
          f"the take against the still: mean {off.mean():.2f}, largest {off.max()} of 255; a turn later {turn:.2f} of one step")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        sys.exit(1 if check(sys.argv[2])[0] else 0)
    if len(sys.argv) != 2: sys.exit(__doc__)
    for look in ("light", "dark"): picture(sys.argv[1], look)
