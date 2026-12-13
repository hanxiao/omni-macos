"""How much of a dense scan could FlashRetrieve-style upper bounds skip, on Omni's real vectors?

Rows: bf16, dim 768, raw in index.sqlite.vecs (no header). A block is skipped when its upper bound
on q.x is below the k-th best true score (the exact top-k is unchanged). Three bounds:
  box/storage  per-dimension max and min over 64 rows in storage order (BlockMax's analogue)
  box/kmeans   the same over 64-row blocks of rows sorted by k-means cluster (the best layout)
  ball/kmeans  q.mu + |q| * max|x - mu| per k-means cluster
Queries are other rows of the index (find similar), which match their neighbours more closely than
a typed query does: a higher bar, so more is skipped than a text query would see.

uv run --with numpy python blockbound.py <index.sqlite.vecs> <first row | -slices> <rows> <queries> <clusters>
(docs/notes/index.md, "FlashRetrieve's block bounds": <bench-index>/index.sqlite.vecs -10 1000000 200 16384)
"""
import os, sys, time
import numpy as np

path, start, n, nq = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
D = 768
rng = np.random.default_rng(0)

def rows(off, cnt):
    a = np.fromfile(path, dtype=np.uint16, count=cnt * D, offset=off * D * 2).reshape(cnt, D)
    return (a.astype(np.uint32) << 16).view(np.float32)

t = time.time()
TOTAL = os.path.getsize(path) // (D * 2)
if start < 0:   # -k: k slices of n // k rows (a whole number of 64-row blocks) spread over the index
    k = -start; per = (n // k) // 64 * 64
    offs = [int(i * (TOTAL - per) / (k - 1)) // 64 * 64 for i in range(k)]
    X = np.concatenate([rows(o, per) for o in offs])
    taken = np.zeros(TOTAL, dtype=bool)
    for o in offs: taken[o:o+per] = True
    free = np.flatnonzero(~taken)
    qrows = np.sort(rng.choice(free, nq, replace=False))
    Q = np.concatenate([rows(int(r), 1) for r in qrows])
    print(f"slices at {offs[0]:,} ... {offs[-1]:,}, {per:,} rows each")
else:
    X = rows(start, n)
    qoff = start + n + 1_000_000
    Q = rows(qoff, 200_000)[rng.choice(200_000, nq, replace=False)]
print(f"read {n:,} rows + {nq} queries in {time.time()-t:.1f}s; norms {np.linalg.norm(X[:1000],axis=1).min():.4f}-{np.linalg.norm(X[:1000],axis=1).max():.4f}")
X = X[np.linalg.norm(X, axis=1) > 0.5]
n = len(X)

# exact scores and thresholds
S = np.empty((nq, n), dtype=np.float32)
for i in range(0, n, 262144):
    S[:, i:i+262144] = Q @ X[i:i+262144].T
thr = {k: -np.partition(-S, k - 1, axis=1)[:, k - 1] for k in (10, 120)}
for k, v in thr.items():
    print(f"k={k}: k-th best score median {np.median(v):.3f} (p10 {np.percentile(v,10):.3f}, p90 {np.percentile(v,90):.3f})")

def box_fraction(Xb, label):
    B = 64
    m = (len(Xb) // B) * B
    Z = Xb[:m].reshape(-1, B, D)
    MX, MN = Z.max(axis=1), Z.min(axis=1)
    pos, neg = np.maximum(Q, 0), np.minimum(Q, 0)
    bound = pos @ MX.T + neg @ MN.T            # (nq, blocks)
    print(f"{label}: block bound median {np.median(bound):.2f}")
    for k, v in thr.items():
        f = (bound >= v[:, None]).mean(axis=1)
        print(f"  k={k}: rows still scored, median {np.median(f)*100:.1f}%  p90 {np.percentile(f,90)*100:.1f}%  min {f.min()*100:.1f}%")

box_fraction(X, "box/storage")

# k-means (spherical-ish: plain Lloyd on the rows), C clusters
C = int(sys.argv[5]) if len(sys.argv) > 5 else 4096
t = time.time()
mu = X[rng.choice(n, C, replace=False)].copy()
for it in range(8):
    assign = np.empty(n, dtype=np.int32)
    for i in range(0, n, 131072):
        d = X[i:i+131072] @ mu.T
        d -= 0.5 * (mu * mu).sum(axis=1)[None, :]
        assign[i:i+131072] = d.argmax(axis=1)
    cnt = np.bincount(assign, minlength=C)
    o = np.argsort(assign, kind="stable"); starts = np.r_[0, np.cumsum(cnt)[:-1]]
    sums = np.zeros((C, D), dtype=np.float64)
    nz = cnt > 0
    sums[nz] = np.add.reduceat(X[o], starts[nz], axis=0)
    keep = cnt > 0
    mu[keep] = (sums[keep] / cnt[keep, None]).astype(np.float32)
print(f"k-means C={C}: {time.time()-t:.1f}s, cluster size median {np.median(cnt):.0f}, largest three {np.sort(cnt)[-3:][::-1].tolist()} of {n:,}")

order = np.argsort(assign, kind="stable")
box_fraction(X[order], "box/kmeans")

dist = np.empty(n, dtype=np.float32)
for i in range(0, n, 131072):
    a = assign[i:i+131072]
    dist[i:i+131072] = np.linalg.norm(X[i:i+131072] - mu[a], axis=1)
r = np.zeros(C, dtype=np.float32)
starts = np.r_[0, np.cumsum(cnt)[:-1]]; nz = cnt > 0
r[nz] = np.maximum.reduceat(dist[order], starts[nz])
qn = np.linalg.norm(Q, axis=1)
ball = Q @ mu.T + qn[:, None] * r[None, :]
print(f"ball/kmeans: radius median {np.median(r[cnt>0]):.3f}")
for k, v in thr.items():
    f = ((ball >= v[:, None]) * cnt[None, :]).sum(axis=1) / n
    print(f"  k={k}: rows still scored, median {np.median(f)*100:.1f}%  p90 {np.percentile(f,90)*100:.1f}%  min {f.min()*100:.1f}%")
