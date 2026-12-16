"""What a quantization changes, on labelled questions: agreement with bf16, distance between the answers, accuracy.

    python quantstudy.py <hf model dir> <prepared.jsonl> <results dir> <config>...

`prepared.jsonl` is prepare_bench.py's output (token ids, the options, the expected answer). Every
configuration is packed from the bf16 checkpoint in memory. Scores are kept per question in
<results dir>/<config>.npz, so any two runs can be compared pair by pair afterwards.
"""
import json
import os
import sys
import time

import mlx.core as mx
import numpy as np

from mlxdec import Model, TEMP

DENSE = ("q", "k", "v", "o", "gate", "up", "down")
EXPERT = ("egu", "edown")


def config(name):
    """e.g. bf16, d8e4 (dense 8 bits, experts 4), d8e4g32, d8e3, d6e5; router always 8 bits, gs 64."""
    import re
    if name == "bf16": return lambda i, n: None
    m = re.fullmatch(r"d(\d+)e(\d)(?:u(\d))?(?:g(\d+))?", name)
    d, e, down, gs = int(m[1]), int(m[2]), int(m[3] or m[2]), int(m[4] or 64)
    def policy(i, n):
        if n == "router": return (8, 64)
        if n == "egu": return (e, gs)
        if n == "edown": return (down, gs)
        return None if d == 16 else (d, 64)
    return policy


def probs(s, kind):
    s = np.asarray(s, np.float64) / TEMP[kind]
    e = np.exp(s - s.max())
    return e / e.sum()


if __name__ == "__main__":
    model, prepared, out, names = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
    os.makedirs(out, exist_ok=True)
    rows = [json.loads(l) for l in open(prepared)]
    prefix = os.path.commonprefix([r["ids"] for r in rows])
    for name in names:
        m = Model(model)
        m.quantize(config(name))
        _, kv = m.forward(prefix)
        mx.eval([a for c in kv for a in c[:2]])
        mx.clear_cache(); mx.reset_peak_memory()
        got, t0, tokens = {}, time.time(), 0
        for i, r in enumerate(rows):
            s, _ = m.forward(r["ids"][len(prefix):], kv)
            got[str(i)] = np.array(s[r["offset"]: r["offset"] + len(r["options"])])
            tokens += len(r["ids"]) - len(prefix)
            if i % 50 == 49: mx.clear_cache()
        dt = time.time() - t0
        np.savez(f"{out}/{name}.npz", **got)
        print(json.dumps({"config": name, "GB": round(m.bytes() / 1e9, 2), "s": round(dt, 1), "tok_s": round(tokens / dt),
                          "ms_q": round(1000 * dt / len(rows), 1), "peak_GB": round(mx.get_peak_memory() / 1e9, 1)}), flush=True)
        del m, kv
        mx.clear_cache()
