"""Can the Neural Engine carry jina-decision-v1? The two halves of one layer's feed-forward as Core ML
programs with the checkpoint's own weights in 4 bits, timed on the Neural Engine and placed by
MLComputePlan. Findings: docs/DECISION.md, "The Neural Engine".

    uv run --python 3.12 --with coremltools --with mlx Tools/decision/ane_probe.py <hf model dir> <work dir> \
        [--tokens 1024] [--experts 1,8,32,128] [--rows 64,128,256]

  dense    the dense MLP every token takes (2816 -> 2 x 2112 -> 2816), `--tokens` at a time
  experts  E experts in one program, each over its own R rows: a fixed-shape stand-in for routing,
           whose rows per expert change with every step
"""
import argparse
import shutil
import sys
import time
from pathlib import Path

import coremltools as ct
import coremltools.optimize.coreml as cto
import mlx.core as mx
import numpy as np
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types

ap = argparse.ArgumentParser()
ap.add_argument("model"); ap.add_argument("work"); ap.add_argument("--tokens", type=int, default=1024)
ap.add_argument("--experts", default="1,8,32,128"); ap.add_argument("--rows", default="64,128,256")
ap.add_argument("--layer", type=int, default=3); ap.add_argument("--skip-dense", action="store_true")
a = ap.parse_args()
mx.set_default_device(mx.cpu)
work = Path(a.work); work.mkdir(parents=True, exist_ok=True)

tensors = {}
for f in sorted(Path(a.model).glob("*.safetensors")):
    for k, v in mx.load(str(f)).items():
        if f".language_model.layers.{a.layer}." in k or k.startswith(f"language_model.layers.{a.layer}."): tensors[k.split(f"layers.{a.layer}.")[1]] = v
if not tensors: sys.exit("no tensors for that layer")
get = lambda k: np.array(tensors[k].astype(mx.float32)).astype(np.float16)


def geglu(x, W, down, tag):
    """x (1, C, 1, N); W (2F, C) gate over up."""
    both = mb.conv(x=x, weight=W[:, :, None, None], name=f"{tag}_gu")
    g, u = mb.split(x=both, num_splits=2, axis=1, name=f"{tag}_s")
    return mb.conv(x=mb.mul(x=mb.gelu(x=g, mode="TANH_APPROXIMATION", name=f"{tag}_g"), y=u, name=f"{tag}_m"), weight=down[:, :, None, None], name=f"{tag}_d")


def build(name, shapes, body):
    path = work / f"{name}.mlpackage"
    if path.exists(): shutil.rmtree(path)
    names = list(shapes)
    ns = {"body": body}
    exec(f"def prog({', '.join(names)}): return body([{', '.join(names)}])", ns)
    prog = mb.program(input_specs=[mb.TensorSpec(shape=s, dtype=types.fp16) for s in shapes.values()], opset_version=ct.target.macOS15)(ns["prog"])
    m = ct.convert(prog, minimum_deployment_target=ct.target.macOS15, compute_precision=ct.precision.FLOAT16,
                   compute_units=ct.ComputeUnit.CPU_AND_NE, skip_model_load=True)
    m = cto.palettize_weights(m, cto.OptimizationConfig(cto.OpPalettizerConfig(mode="uniform", nbits=4, granularity="per_grouped_channel", group_size=16)))
    m.save(str(path))
    return path


def measure(path, shapes, runs=20):
    t = time.time(); m = ct.models.MLModel(str(path), compute_units=ct.ComputeUnit.CPU_AND_NE); load = time.time() - t
    plan = ct.models.compute_plan.MLComputePlan.load_from_path(m.get_compiled_model_path(), compute_units=ct.ComputeUnit.CPU_AND_NE)
    where = {}
    for op in plan.model_structure.program.functions["main"].block.operations:
        use = plan.get_compute_device_usage_for_mlprogram_operation(op)
        if use: k = type(use.preferred_compute_device).__name__.replace("ML", "").replace("ComputeDevice", ""); where[k] = where.get(k, 0) + 1
    x = {k: np.random.randn(*s).astype(np.float16) for k, s in shapes.items()}
    m.predict(x); m.predict(x)
    ts = []
    for _ in range(runs):
        t = time.time(); m.predict(x); ts.append((time.time() - t) * 1e3)
    mb_ = sum(f.stat().st_size for f in path.rglob("*") if f.is_file()) / 1e6
    return dict(load_s=round(load, 1), ms=round(float(np.median(ts)), 2), min_ms=round(min(ts), 2), ops=where, MB=round(mb_))


if not a.skip_dense:
    gu = np.concatenate([get("mlp.gate_proj.weight"), get("mlp.up_proj.weight")]); down = get("mlp.down_proj.weight")
    shapes = {"x": (1, 2816, 1, a.tokens)}
    print("dense", a.tokens, "tokens", measure(build(f"dense{a.tokens}", shapes, lambda xs: geglu(xs[0], gu, down, "d")), shapes), flush=True)
EGU, EDOWN = [next(k for k in tensors if "expert" in k and n in k) for n in ("gate_up", "down")]
egu, edown = get(EGU), get(EDOWN)
print(EGU, egu.shape, EDOWN, edown.shape, flush=True)
for E in map(int, a.experts.split(",")):
    for R in map(int, a.rows.split(",")):
        shapes = {"x": (1, 2816, E, R)} if E > 1 else {"x": (1, 2816, 1, R)}

        def body(xs):
            rows = mb.split(x=xs[0], num_splits=E, axis=2) if E > 1 else [xs[0]]
            out = [geglu(r, egu[e], edown[e], f"e{e}") for e, r in enumerate(rows)]
            return mb.concat(values=out, axis=2) if E > 1 else out[0]

        try:
            r = measure(build(f"experts{E}x{R}", shapes, body), shapes)
        except Exception as e:
            r = f"refused: {str(e)[:300]}"
        print("experts", E, "rows", R, r, flush=True)
