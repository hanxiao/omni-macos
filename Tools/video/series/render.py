# Render a film. usage:
#   render.py sheet <film> <out.jpg> <t1,t2,... | every:<s>[:<from>:<to>]> [cols] [width]     frames for review
#   render.py still <film> <out.png> <t>                                                       one frame at 3840x2160
#   render.py video <film> <out.mp4> [--draft] [--jobs N]                                      2160p60, or 1080p30 for a draft
import importlib, multiprocessing, os, subprocess, sys, time
from concurrent.futures import ProcessPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import numpy as np, skia
from PIL import Image, ImageDraw
import kit
from kit import W, H, FPS
def film(name): return importlib.import_module("films." + name).FILM
_s = {}
def frame(f, t, scale, blur=1):
    s = _s.get(scale) or _s.setdefault(scale, skia.Surface(W * scale, H * scale)); c = s.getCanvas(); acc = None
    for k in range(blur):
        c.resetMatrix(); c.scale(scale, scale); c.clear(skia.Color(20, 14, 10)); f.draw(c, t + ((k + 0.5) / blur - 0.5) * 0.5 / FPS if blur > 1 else t)
        a = s.makeImageSnapshot().toarray(colorType=skia.kRGBA_8888_ColorType)[..., :3].astype(np.float32); acc = a if acc is None else acc + a
    return kit.grade(acc / blur, t, scale).astype(np.uint8)
def _thumb(a): name, t, w = a; return Image.fromarray(frame(film(name), t, 1)).resize((w, w * 9 // 16), Image.LANCZOS)
def _chunk(a):
    name, i, f0, f1, path, draft = a; f = film(name); scale = 1 if draft else 2; step = 2 if draft else 1; fps = FPS // step
    enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W * scale}x{H * scale}", "-r", str(fps), "-i", "-", "-c:v", "libx264", "-preset", "veryfast" if draft else "fast",
        "-crf", "21" if draft else "17", "-pix_fmt", "yuv420p", "-vf", "scale=out_color_matrix=bt709:out_range=tv", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-threads", "4", path], stdin=subprocess.PIPE)
    for k in range(f0, f1, step): t = k / FPS; enc.stdin.write(frame(f, t, scale, 1 if draft else f.blur(t)).tobytes())
    enc.stdin.close(); return i if enc.wait() == 0 else -1
def video(name, out, draft, jobs):
    f = film(name); n = int(round(f.length * FPS)); size = 60 if draft else 40; tmp = out + ".parts"; os.makedirs(tmp, exist_ok=True); t0 = time.time()
    jobs_ = [(name, i, a, min(n, a + size), f"{tmp}/{i:04d}.mp4", draft) for i, a in enumerate(range(0, n, size))]
    with multiprocessing.get_context("spawn").Pool(jobs, maxtasksperchild=8) as ex: assert all(r >= 0 for r in ex.imap_unordered(_chunk, jobs_)), "a chunk failed"      # ProcessPoolExecutor hangs when it recycles its workers
    open(tmp + "/list.txt", "w").write("".join(f"file '{os.path.abspath(j[4])}'\n" for j in jobs_)); subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", tmp + "/list.txt", "-c", "copy", tmp + "/silent.mp4"], check=True)
    wav = os.path.join(kit.WORK, "mix", name + ".wav"); sound = ["-i", wav, "-map", "0:v", "-map", "1:a", "-c:a", "aac", "-b:a", "320k", "-ar", "48000"] if os.path.exists(wav) else []
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", tmp + "/silent.mp4", *sound, "-c:v", "copy", "-movflags", "+faststart", "-t", f"{f.length:.3f}", out], check=True)
    for j in jobs_: os.remove(j[4])
    os.remove(tmp + "/silent.mp4"); os.remove(tmp + "/list.txt"); os.rmdir(tmp); print(out, f"{f.length:.1f}s in {time.time() - t0:.0f}s")
if __name__ == "__main__":
    cmd, name, out = sys.argv[1:4]; opt = sys.argv[4:]
    if cmd == "sheet":
        f = film(name); a = opt[0]
        if a.startswith("every:"): p = [float(x) for x in a[6:].split(":")]; ts = list(np.arange(p[1] if len(p) > 1 else 0, p[2] if len(p) > 2 else f.length, p[0]))
        else: ts = [float(x) for x in a.split(",")]
        cols = int(opt[1]) if len(opt) > 1 else 4; w = int(opt[2]) if len(opt) > 2 else 640; h = w * 9 // 16; S = Image.new("RGB", (cols * w, -(-len(ts) // cols) * h))
        with ProcessPoolExecutor(min(16, len(ts))) as ex:
            for i, im in enumerate(ex.map(_thumb, [(name, t, w) for t in ts])): ImageDraw.Draw(im).text((8, 6), f"{ts[i]:.2f}", fill=(255, 255, 0), stroke_width=2, stroke_fill=(0, 0, 0)); S.paste(im, ((i % cols) * w, (i // cols) * h))
        S.save(out, quality=88); print(out, len(ts))
    elif cmd == "still": Image.fromarray(frame(film(name), float(opt[0]), 2)).save(out); print(out)
    else: video(name, out, "--draft" in opt, int(opt[opt.index("--jobs") + 1]) if "--jobs" in opt else 16)
