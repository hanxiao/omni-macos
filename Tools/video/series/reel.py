# The reel film 02 searches: the series' own diorama clips at half speed, the moon sequence at `MOON` seconds. usage: reel.py <out.mp4>
import glob, os, subprocess, sys
import gem
D = os.path.join(gem.WORK, "shots"); MOON = 240.0
def secs(n): return float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f"{D}/{n}.mp4"], capture_output=True, text=True).stdout)
names = sorted(os.path.basename(f)[:-4] for f in glob.glob(D + "/*.mp4")); moon = [n for n in names if n.startswith("02-moon")]
rest = [n for n in names if n not in moon and n != "01-dive"]; first, t = [], 0.0
while t < MOON: n = rest.pop(0); first.append(n); t += secs(n) / 0.55
k = MOON / t * 0.55 ** -1; last = rest
slow = {**{n: k for n in first}, **{n: 1.7 for n in moon}, **{n: 1 / 0.55 for n in last}}; moon = ["02-moon2", "02-moon3", "02-moon4", "02-moon5", "02-moon1"]; order = first + moon + last
graph = "".join(f"[{i}:v]{'trim=start=1.1,reverse,' if n == '02-moon1' else ''}setpts={slow[n]:.5f}*(PTS-STARTPTS),fps=24,scale=1280:720,setsar=1[v{i}];" for i, n in enumerate(order)) + "".join(f"[v{i}]" for i in range(len(order))) + f"concat=n={len(order)}:v=1:a=0[v]"
subprocess.run(["ffmpeg", "-v", "error", "-y", *sum([["-i", f"{D}/{n}.mp4"] for n in order], []), "-filter_complex", graph, "-map", "[v]", "-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p", sys.argv[1]], check=True)
print("moon at", sum(secs(n) * slow[n] for n in first), "total", sum(secs(n) * slow[n] for n in order))
