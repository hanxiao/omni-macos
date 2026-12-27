"""Sound for a film: the score fitted to the picture by whole bars, the voice on its marks, paper sounds where paper moves, -14 LUFS (what YouTube plays at).
usage: mix.py <f01> [...]     -> work/series/mix/<film>.wav"""
import importlib, json, math, os, subprocess, sys
import numpy as np, pyloudnorm
import gem
W, SR = gem.WORK, 48000; MEMO = os.environ.get("MEMO", W + "/pics/memo.m4a")
def load(path, ch, a=None, b=None):
    raw = subprocess.run(["ffmpeg", "-v", "error", *(["-ss", str(a), "-to", str(b)] if b else []), "-i", path, "-f", "f32le", "-ac", str(ch), "-ar", str(SR), "-"], capture_output=True, check=True).stdout; return np.frombuffer(raw, np.float32).reshape(-1, ch).copy()
R = np.random.default_rng(7)
def band(x, lo, hi):
    f = np.fft.rfft(x); q = np.fft.rfftfreq(len(x), 1 / SR); g = 1 / (1 + (lo / np.maximum(q, 1)) ** 4) / (1 + (q / hi) ** 4); return np.fft.irfft(f * g, len(x))
def env(n, a, d): t = np.arange(n) / SR; return np.minimum(1, t / a) * np.exp(-np.maximum(0, t - a) / d)
def paper(sec, lo, hi, peak):          # a sheet drawn over another: noise that opens and closes, grainy
    n = int(sec * SR); t = np.linspace(0, 1, n); g = np.interp(t, [0, peak, 1], [0, 1, 0]) ** 1.6; grain = 0.6 + 0.4 * np.interp(np.arange(n), np.arange(0, n, 380), R.random(len(range(0, n, 380)))); return band(R.normal(0, 1, n), lo, hi) * g * grain
def tone(f0, f1, sec, d): n = int(sec * SR); t = np.arange(n) / SR; f = f0 + (f1 - f0) * np.minimum(1, t / (sec * 0.5)); return np.sin(2 * np.pi * np.cumsum(f) / SR) * env(n, 0.002, d)
def norm(x, p): return x / np.abs(x).max() * p
def make(name):
    if name == "swish": return norm(paper(0.62, 700, 6500, 0.52), 0.30)
    if name == "pop": return norm(paper(0.10, 900, 7000, 0.12) * 0.7 / 3 + 0 * tone(1, 1, 0.10, 0.1)[:int(0.10 * SR)], 0.10) + norm(tone(300, 170, 0.10, 0.03), 0.10)[:int(0.10 * SR)]
    if name == "thunk": return norm(tone(120, 52, 0.45, 0.13), 0.42) + np.pad(norm(paper(0.09, 400, 4000, 0.1), 0.10), (0, int(0.45 * SR) - int(0.09 * SR)))
    if name == "key": return norm(band(R.normal(0, 1, int(0.035 * SR)), 1500, 7000) * env(int(0.035 * SR), 0.0008, 0.006), 0.10) + norm(tone(R.uniform(190, 240), 150, 0.035, 0.010), 0.05)
    if name == "shutter": a = np.zeros(int(0.16 * SR)); k = band(R.normal(0, 1, int(0.05 * SR)), 1200, 8000) * env(int(0.05 * SR), 0.001, 0.010); k = norm(k, 0.16); a[:len(k)] += k; a[int(0.06 * SR):int(0.06 * SR) + len(k)] += k * 0.7; return a
    if name == "switch": a = np.zeros(int(0.12 * SR)); k = norm(band(R.normal(0, 1, int(0.04 * SR)), 900, 5000) * env(int(0.04 * SR), 0.001, 0.008), 0.24); a[:len(k)] += k; a[:int(0.1 * SR)] += norm(tone(170, 120, 0.1, 0.03), 0.16)[:int(0.1 * SR)]; return a
    if name == "fall": n = int(2.1 * SR); return norm(paper(2.1, 160, 2600, 0.86), 0.34)
    if name.startswith("keys:"):
        sec = float(name[5:]); a = np.zeros(int((sec + 0.1) * SR)); t = 0.0
        while t < sec: k = make("key") * R.uniform(0.5, 1.0); i = int(t * SR); a[i:i + len(k)] += k[:len(a) - i]; t += R.uniform(0.075, 0.125)
        return a
    if name.startswith("scan:"):        # a card reader running down the rows
        sec = float(name[5:]); a = np.zeros(int((sec + 0.1) * SR)); t = 0.0
        while t < sec: k = make("key") * 0.5; i = int(t * SR); a[i:i + len(k)] += k[:len(a) - i]; t += sec / 25
        return a
    if name == "memo": return norm(band(load(MEMO, 1, 1.20, 3.62)[:, 0], 220, 5200), 0.62)
    if name == "memo-short": return norm(band(load(MEMO, 1, 1.20, 2.92)[:, 0], 220, 5200), 0.62)
    raise KeyError(name)

def events(mod):
    """What moves on screen makes its sound: every label a small tap, every big strip and page a heavier one, typing in the app its keys."""
    import skia, kit
    seen = {}; F = None
    def tap(fn, name, gain, at):
        def g(*a, **k): t0 = a[at] if len(a) > at else k.get("t0"); seen[(round(float(t0), 2), name)] = gain; return fn(*a, **k)
        return g
    kit.label = tap(kit.label, "pop", 0.8, 5); kit.big_strips = tap(kit.big_strips, "thunk", 0.35, 6); kit.paper_page = tap(kit.paper_page, "thunk", 0.6, 5)
    m = importlib.import_module("films." + mod); F = m.FILM; s = skia.Surface(192, 108); c = s.getCanvas(); c.scale(0.1, 0.1); t = 0.0
    ev = list(F.sounds); starts = [a for a, _ in F.scenes] + [F.length]
    for a, b in zip(starts, starts[1:]):
        for u in (0.02, 0.35, 0.65, 0.98): seen.clear() if u == 0.02 else None; c.save(); F.draw(c, a + (b - a) * u); c.restore()
        ev += [(t0, n, g) for (t0, n), g in seen.items() if a + 0.12 < t0 < b - 0.05]
    TYPED = {"frisbee", "attention", "ferry", "live", "moon", "mixed", "scanfind", "shotfind", "fresh", "L1"}
    for v in vars(m).values():
        if not isinstance(v, kit.Stage) or v.name not in TYPED: continue
        b = min([x for x in starts if x > v.t0 + 0.1] or [F.length]); idx = json.load(open(f"{W}/frames/{v.name}/index.json")); last = -1; prev = None; run = []
        for i, k in enumerate(idx):
            if k != prev and i / 60 > 0.3: run.append(i / 60)
            prev = k
        cut = next((i for i in range(4, len(run)) if run[i] - run[i - 1] > 0.33), len(run)) if v.name != "live" else len(run); run = run[:cut]
        fm = np.arange(v.t0 + 0.1, b, 1 / 60); tk = np.array([v.off + (x - v.t0) * v.speed if not v.tmap else kit.keys(x, v.tmap, lambda u: u) for x in fm])
        for r in run:
            i = int(np.searchsorted(tk, r))
            if 0 < i < len(fm) and fm[i] - last > 0.075: ev.append((float(fm[i]), "key", 0.75)); last = fm[i]
    return F, sorted(ev)

def fit(score, info, L, spoken):
    """The score at the film's length: whole bars said again or left out where the join is least heard. The join is moved onto
    the notes themselves (the tempo is only an estimate), it falls under the voice, and the ending is kept."""
    S = len(score) / SR; bar = 4 * 60 / info["bpm"]; r = np.array([np.sqrt((score[i:i + SR // 4] ** 2).mean()) for i in range(0, len(score) - SR // 4, SR // 4)]); last = (np.nonzero(r > np.percentile(r, 80) * 0.22)[0].max() + 1) / 4; k0 = round((L - 2.2 - last) / bar)      # its last chord two seconds before the end, ringing out over the card
    if k0 == 0: return score
    m = score.mean(1); hop = SR // 200; n = len(m) // hop; F = np.abs(np.fft.rfft(m[:n * hop].reshape(n, hop) * np.hanning(hop), 1024, axis=1))[:, 2:400]; F = np.log1p(F * 6); on = np.maximum(0, np.diff(F, axis=0, prepend=F[:1])).sum(1)
    C = np.add.reduceat(F, np.arange(0, F.shape[1], 8), axis=1); best = None; near = lambda t, w: slice(int((t - w) * 200), int((t + w) * 200))
    for k in {k0, k0 - 1 if abs(k0) > 1 else k0}:
        for b in np.arange(info["phase"] + bar * 3, S - bar * 3, bar / 4):
            a0 = b - k * bar
            if a0 < 3 or a0 > S - bar * 3 or b > S - 4: continue
            x = on[near(b, 1.5)]; lag = max(range(-16, 17), key=lambda q: float(np.dot(x, on[near(a0 + q / 200, 1.5)][:len(x)]))); a = a0 + lag / 200       # play to b, go on from a
            y = on[near(a, 1.5)][:len(x)]; rhythm = float(np.corrcoef(x, y)[0, 1]); u, v = C[near(b, 1.0)], C[near(a, 1.0)]; q = min(len(u), len(v)); tone = float(np.corrcoef(u[:q].mean(0), v[:q].mean(0))[0, 1]); e = (1 - rhythm) + 3 * (1 - tone) + (0 if spoken(b) else 0.35) + 0.15 * abs(k - k0)
            if best is None or e < best[0]: best = (e, a, b, rhythm, tone, k)
    e, a, b, rhythm, tone, k = best; xf = int(0.03 * SR); up = np.sin(np.linspace(0, np.pi / 2, xf))[:, None]; h, tl = score[:int(b * SR) + xf // 2].copy(), score[int(a * SR) - xf // 2:].copy(); h[-xf:] *= up[::-1]; tl[:xf] *= up; out = np.zeros((len(h) + len(tl) - xf, 2), np.float32); out[:len(h)] += h; out[len(h) - xf:] += tl; print(f"   score {S:.1f} -> {len(out) / SR:.1f} for {L:.1f}: {k:+d} bars at {b:.1f}, rhythm {rhythm:.2f}, tone {tone:.3f}, {'under the voice' if spoken(b) else 'in the open'}"); return out

def follow(x, down, up, rate):
    y, o, a, r = x[0], np.empty_like(x), math.exp(-1 / (down * rate)), math.exp(-1 / (up * rate))
    for i, v in enumerate(x): k = a if v < y else r; y = k * y + (1 - k) * v; o[i] = y
    return o
def loud(x): return pyloudnorm.Meter(SR).integrated_loudness(x)
def mix(mod):
    F, ev = events(mod); C, L = F.C, F.length; n = int(round(L * SR)); info = json.load(open(f"{W}/score/{F.key}.json")); music = fit(load(f"{W}/score/{info['file']}", 2), info, L, lambda t: any(C.start[i] + 0.3 < t < C.stop[i] - 0.3 for i in C.ids)); m = np.zeros((n, 2), np.float32); m[:min(n, len(music))] = music[:n]
    m *= 10 ** ((-17.5 - loud(m)) / 20); v = np.zeros(n, np.float32)
    for i in C.ids: x = load(f"{W}/vo-ready/{F.key}/{i}.wav", 1)[:, 0]; a = int(C.start[i] * SR); v[a:a + len(x)] += x[:n - a]
    v = band(v, 70, 16000).astype(np.float32); v *= 10 ** ((-15.5 - loud(v[:, None])) / 20)
    s = np.zeros((n, 2), np.float32); memo = np.zeros(n, np.float32)
    for t0, name, g in ev:
        x = make(name) * g; a = int(max(0, t0) * SR); x = x[:n - a]
        if name.startswith("memo"): memo[a:a + len(x)] += x; s[a:a + len(x)] += x[:, None] * 0.9
        else: p = 0.5 + 0.18 * math.sin(t0 * 2.7); s[a:a + len(x), 0] += x * math.cos(p * math.pi / 2) * 1.3; s[a:a + len(x), 1] += x * math.sin(p * math.pi / 2) * 1.3
    level = np.abs(v) + np.abs(memo); w = int(0.05 * SR); gate = (np.convolve(level, np.ones(w) / w, "same") > 0.008).astype(np.float32); hold = int(0.5 * SR); gate = np.minimum(1, np.convolve(gate, np.ones(hold), "same")); target = 1 - gate * (1 - 10 ** (-9.5 / 20)); st = 48
    g = np.interp(np.arange(n), np.arange(0, n, st), follow(target[::st], 0.10, 0.55, SR / st)).astype(np.float32); out = m * g[:, None] + v[:, None] + s
    tail = int(1.0 * SR); out[-tail:] *= (np.linspace(1, 0, tail)[:, None] ** 1.5); out *= 10 ** ((-14 - loud(out)) / 20); os.makedirs(W + "/mix", exist_ok=True); p = f"{W}/mix/{mod}.wav"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "f32le", "-ac", "2", "-ar", str(SR), "-i", "-", "-af", "aresample=192000,alimiter=limit=0.84:attack=2:release=80:level=false,aresample=48000", "-c:a", "pcm_s24le", p], input=out.astype(np.float32).tobytes(), check=True); print(mod, f"{L:.2f}s, {len(ev)} sounds")
if __name__ == "__main__":
    for a in sys.argv[1:]: mix(a)
