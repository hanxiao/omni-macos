"""Pack jina-decision-v1 for Omni: quantized, text only, laid out to be mapped instead of read.

    python convert.py <hf model dir> <out dir> [--config d8e4]

Out: model-0000k-of-0000n.safetensors, tokenizer.json, tokenizer_config.json, omni-decision.json.

Every shard is a valid safetensors file whose header is padded to a 16 KB page, so the app maps a
shard and hands Metal the mapping itself: no copy, no second set of 14 GB in memory, and pages the
system can drop and read back. What the model does not use is not shipped: the vision tower and the
vocabulary head (answers are read from the marker head). The word table is a lookup, done on the CPU
from the mapping, so it has a shard of its own and never goes to the GPU.
"""
import argparse
import hashlib
import json
import os
import shutil

import mlx.core as mx
import numpy as np

from mlxdec import LAYERS, Model, Pack, TEMP
from quantstudy import config

PAGE = 16384
LIMIT = 1_900_000_000          # GitHub caps a release asset at 2 GiB
DTYPE = {mx.bfloat16: "BF16", mx.uint32: "U32", mx.float32: "F32"}


def raw(a):
    a = mx.contiguous(a)
    mx.eval(a)
    return np.array(a.view(mx.uint16) if a.dtype == mx.bfloat16 else a).tobytes()


def write(path, tensors, meta):
    header, at = {"__metadata__": meta}, 0
    for name, a in tensors:
        header[name] = {"dtype": DTYPE[a.dtype], "shape": list(a.shape), "data_offsets": [at, at + a.nbytes]}
        at += a.nbytes
    h = json.dumps(header, separators=(",", ":")).encode()
    h += b" " * (-(len(h) + 8) % PAGE)
    sha = hashlib.sha256()
    with open(path, "wb") as f:
        for part in (len(h).to_bytes(8, "little"), h):
            f.write(part); sha.update(part)
        for _, a in tensors:
            b = raw(a)
            f.write(b); sha.update(b)
    return os.path.getsize(path), sha.hexdigest()


ap = argparse.ArgumentParser()
ap.add_argument("model"); ap.add_argument("out")
ap.add_argument("--config", default="d8e4")
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)

m = Model(a.model)
m.quantize(config(a.config))

quant = {}
def pack(name, p):
    if p.q is None: return [(name, p.w)]
    quant[name] = [p.gs, p.bits]
    return [(name + s, t) for s, t in zip((".w", ".scales", ".biases"), p.q)]

groups = [[("embed", m.embed)]]
for i, L in enumerate(m.layers):
    g = []
    for n, v in L.items():
        if isinstance(v, Pack): g += pack(f"layers.{i}.{n}", v)
    groups.append(g)
# The small vectors ride together, after everything that wants alignment.
small = [("marks", m.marks), ("head", m.head), ("norm", m.norm)]
for i, L in enumerate(m.layers):
    small += [(f"layers.{i}.{n}", v) for n, v in L.items() if not isinstance(v, Pack) and n != "scalar"]
small.append(("scalars", mx.concatenate([L["scalar"] for L in m.layers])))
groups.append(small)

shards, cur, size = [], [], 0
for k, g in enumerate(groups):
    n = sum(t.nbytes for _, t in g)
    if cur and (size + n > LIMIT or k == 1):      # the table stays alone
        shards.append(cur); cur, size = [], 0
    cur += g; size += n
shards.append(cur)

meta = {"format": "omni-decision-1", "source": "jinaai/jina-decision-v1", "config": a.config,
        "quant": json.dumps(quant, separators=(",", ":"))}
files, total = [], 0
for k, t in enumerate(shards):
    name = f"model-{k + 1:05d}-of-{len(shards):05d}.safetensors"
    n, sha = write(f"{a.out}/{name}", t, meta)
    files.append({"name": name, "bytes": n, "sha256": sha}); total += n
    print(name, round(n / 1e9, 3), "GB", flush=True)
for name in ("tokenizer.json", "tokenizer_config.json"):
    shutil.copyfile(f"{a.model}/{name}", f"{a.out}/{name}")
    b = open(f"{a.out}/{name}", "rb").read()
    files.append({"name": name, "bytes": len(b), "sha256": hashlib.sha256(b).hexdigest()}); total += len(b)
assert json.load(open(f"{a.model}/decision_config.json"))["temperatures"] == TEMP
json.dump({"format": "omni-decision-1", "model": "jina-decision-v1", "config": a.config, "bytes": total,
           "temperatures": TEMP, "files": files, "license": "CC-BY-NC-4.0"},
          open(f"{a.out}/omni-decision.json", "w"), indent=1)
print("total", round(total / 1e9, 3), "GB")
