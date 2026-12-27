# Cuts every clip and take that is new into JPEG frames, each different frame once. usage: frames.py [name...]
import glob, json, os, shutil, subprocess, sys
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
import numpy as np
from PIL import Image
WORK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "work", "series"); OUT = os.path.join(WORK, "frames")
def cut(src):
    name = os.path.splitext(os.path.basename(src))[0]; d = os.path.join(OUT, name); fps = 24 if src.endswith(".mp4") else 60; tmp = d + ".new"
    if os.path.exists(d + "/index.json") and os.path.getmtime(d + "/index.json") > os.path.getmtime(src): return None
    shutil.rmtree(tmp, ignore_errors=True); os.makedirs(tmp)
    w, h = map(int, subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", src], capture_output=True, text=True).stdout.strip().strip(",").split(","))
    p = subprocess.Popen(["ffmpeg", "-v", "error", "-i", src, "-vf", f"fps={fps}", "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], stdout=subprocess.PIPE); order, prev, k, todo = [], None, -1, []
    with ThreadPoolExecutor(4) as ex:
        while len(b := p.stdout.read(w * h * 3)) == w * h * 3:
            a = np.frombuffer(b, np.uint8).reshape(h, w, 3); q = a[::3, ::3].astype(np.int16)
            if prev is None or np.abs(q - prev).max() > 6:
                k += 1; todo.append(ex.submit(Image.fromarray(a).save, f"{tmp}/{k:05d}.jpg", quality=94, subsampling=0)); prev = q
                if len(todo) > 24: todo.pop(0).result()
            order.append(k)
        [t.result() for t in todo]
    json.dump(order, open(tmp + "/index.json", "w")); shutil.rmtree(d, ignore_errors=True); os.rename(tmp, d); return f"{name} {k + 1} of {len(order)}"
if __name__ == "__main__":
    src = [f for f in glob.glob(WORK + "/shots/*.mp4") + glob.glob(WORK + "/takes/*.mov") if not sys.argv[1:] or os.path.splitext(os.path.basename(f))[0] in sys.argv[1:]]
    with ProcessPoolExecutor(8) as ex:
        for r in ex.map(cut, src):
            if r: print(r, flush=True)
