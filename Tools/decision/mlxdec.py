"""jina-decision-v1 in MLX, for choosing the quantization (the app's engine is Swift: Sources/OmniKit/Decision).

Functional and text-only: no vocabulary head, the marker head read at the last position. `Model(dir)`
loads the Hugging Face checkpoint (bf16) or a build of convert.py. `quantize(policy)` packs it in place.
"""
import glob
import json
import math

import mlx.core as mx

LAYERS, HIDDEN, HEADS, EXPERTS, TOPK = 30, 2816, 16, 128, 8
VOCAB, WINDOW, EPS = 262144, 1024, 1e-6
FULL = {5, 11, 17, 23, 29}
OFFSET = {"choice": 0, "score": 255, "noul": 265}
TEMP = {"choice": 0.86, "noul": 0.174, "score": 0.603}
_inv = 1.0 / (1e6 ** (mx.arange(0, 128, 2, dtype=mx.float32) / 512))
FULL_FREQS = mx.concatenate([1.0 / _inv, mx.full((192,), mx.inf)])


def gelu(x):
    return 0.5 * x * (1 + mx.tanh(math.sqrt(2 / math.pi) * (x + 0.044715 * x ** 3)))


geglu = mx.compile(lambda g, u: gelu(g) * u, shapeless=True)


class Pack:
    """A weight (out, in), plain or quantized along its input axis."""

    def __init__(self, w=None, q=None, bits=0, gs=0):
        self.w, self.q, self.bits, self.gs = w, q, bits, gs

    def quantized(self, bits, gs):
        return Pack(q=mx.quantize(self.w, group_size=gs, bits=bits), bits=bits, gs=gs)

    def arrays(self):
        return [self.w] if self.q is None else list(self.q)

    def __call__(self, x):
        if self.q is None:
            return x @ self.w.T
        return mx.quantized_matmul(x, *self.q, transpose=True, group_size=self.gs, bits=self.bits)

    def gather(self, x, idx, is_sorted):
        if self.q is None:
            return mx.gather_mm(x, self.w.swapaxes(-1, -2), rhs_indices=idx, sorted_indices=is_sorted)
        return mx.gather_qmm(x, *self.q, rhs_indices=idx, transpose=True, group_size=self.gs, bits=self.bits,
                             sorted_indices=is_sorted)


class Model:
    def __init__(self, path):
        raw = {}
        for f in sorted(glob.glob(f"{path}/*.safetensors")):
            raw.update(mx.load(f))
        p = "model.language_model."
        self.embed = raw[p + "embed_tokens.weight"]
        self.marks = raw[p + "embed_tokens.fusion_embedding.weight"]
        self.head = raw["marker_head.weight"]
        self.norm = raw[p + "norm.weight"]
        self.layers = []
        for i in range(LAYERS):
            q = f"{p}layers.{i}."
            g = lambda n: raw[q + n]
            L = {n: g(n + ".weight") for n in (
                "input_layernorm", "post_attention_layernorm", "pre_feedforward_layernorm", "post_feedforward_layernorm",
                "post_feedforward_layernorm_1", "post_feedforward_layernorm_2", "pre_feedforward_layernorm_2")}
            L["q_norm"], L["k_norm"] = g("self_attn.q_norm.weight"), g("self_attn.k_norm.weight")
            L["scalar"], L["pes"], L["rscale"] = g("layer_scalar"), g("router.per_expert_scale"), g("router.scale")
            for n, k in (("q", "self_attn.q_proj.weight"), ("k", "self_attn.k_proj.weight"), ("v", "self_attn.v_proj.weight"),
                         ("o", "self_attn.o_proj.weight"), ("gate", "mlp.gate_proj.weight"), ("up", "mlp.up_proj.weight"),
                         ("down", "mlp.down_proj.weight"), ("router", "router.proj.weight"), ("egu", "experts.gate_up_proj"),
                         ("edown", "experts.down_proj")):
                if q + k in raw:
                    L[n] = Pack(raw[q + k])
            self.layers.append(L)

    def quantize(self, policy):
        """policy(layer, name) -> (bits, group size) or None."""
        for i, L in enumerate(self.layers):
            for n, v in list(L.items()):
                if isinstance(v, Pack) and (p := policy(i, n)):
                    L[n] = v.quantized(*p)
                    mx.eval(L[n].arrays())

    def bytes(self):
        n = self.marks.nbytes + self.head.nbytes + self.norm.nbytes
        for L in self.layers:
            for v in L.values():
                n += sum(a.nbytes for a in (v.arrays() if isinstance(v, Pack) else [v]))
        return n

    def lookup(self, ids):
        ids = mx.array(ids)
        base = self.embed[mx.minimum(ids, VOCAB - 1)]
        mark = self.marks[mx.maximum(ids - VOCAB, 0)]
        h = mx.where((ids < VOCAB)[..., None], base, mark)
        return (h.astype(mx.float32) * math.sqrt(HIDDEN)).astype(h.dtype)

    def attn(self, i, L, x, cache, last):
        n, full = x.shape[0], i in FULL
        d, kv = (512, 2) if full else (256, 8)
        start = cache[0].shape[2] if cache else 0
        pos = cache[2] if cache else 0
        rope = (lambda t, o: mx.fast.rope(t, d, traditional=False, base=None, scale=1.0, offset=o, freqs=FULL_FREQS)) if full \
            else (lambda t, o: mx.fast.rope(t, d, traditional=False, base=10000.0, scale=1.0, offset=o))
        xq = x[-1:] if last else x
        q = mx.fast.rms_norm(L["q"](xq).reshape(1, -1, HEADS, d), L["q_norm"], EPS).transpose(0, 2, 1, 3)
        k0 = L["k"](x).reshape(1, n, kv, d)
        v0 = k0 if full else L["v"](x).reshape(1, n, kv, d)
        k = rope(mx.fast.rms_norm(k0, L["k_norm"], EPS).transpose(0, 2, 1, 3), pos)
        v = mx.fast.rms_norm(v0, None, EPS).transpose(0, 2, 1, 3)
        q = rope(q, pos + n - 1 if last else pos)
        if cache:
            k, v = mx.concatenate([cache[0], k], 2), mx.concatenate([cache[1], v], 2)
        total, m = k.shape[2], q.shape[2]
        if not full and total > WINDOW:
            row = mx.arange(total - m, total)[:, None]
            col = mx.arange(total)[None]
            mask = (col <= row) & (col > row - WINDOW)
        else:
            mask = None if m == 1 else "causal"
        y = mx.fast.scaled_dot_product_attention(q, k, v, scale=1.0, mask=mask)
        return L["o"](y.transpose(0, 2, 1, 3).reshape(m, -1)), (k, v, pos + n)

    def moe(self, L, h):
        r = mx.fast.rms_norm(h, L["rscale"] * (HIDDEN ** -0.5), EPS)
        s = L["router"](r).astype(mx.float32)
        idx = mx.argpartition(s, kth=-TOPK, axis=-1)[..., -TOPK:]
        w = mx.softmax(mx.take_along_axis(s, idx, axis=-1), axis=-1) * L["pes"][idx]
        x = mx.fast.rms_norm(h, L["pre_feedforward_layernorm_2"], EPS)
        n = x.shape[0]
        flat = idx.flatten()
        order = mx.argsort(flat)
        srt = n * TOPK >= 64
        if srt:
            xs, ids = x[:, None][order // TOPK], flat[order]  # expanded before the take: gather_mm (sorted, plain) reads x[...][:, None] wrongly
        else:
            xs, ids = mx.repeat(x, TOPK, axis=0)[:, None], flat
        gu = L["egu"].gather(xs, ids, srt)
        g, u = mx.split(gu, 2, axis=-1)
        y = L["edown"].gather(geglu(g, u), ids, srt)[:, 0]
        if srt:
            y = y[mx.argsort(order)]
        return (y.reshape(n, TOPK, -1) * w[..., None].astype(y.dtype)).sum(1)

    def forward(self, ids, cache=None, trace=None):
        """(marker scores at the last token, the cache)."""
        h = self.lookup(ids)
        out = []
        for i, L in enumerate(self.layers):
            last = i == LAYERS - 1 and trace is None
            a, kv = self.attn(i, L, mx.fast.rms_norm(h, L["input_layernorm"], EPS), cache[i] if cache else None, last)
            out.append(kv)
            if last:
                h = h[-1:]
            h = h + mx.fast.rms_norm(a, L["post_attention_layernorm"], EPS)
            f = mx.fast.rms_norm(h, L["pre_feedforward_layernorm"], EPS)
            f = mx.fast.rms_norm(L["down"](geglu(L["gate"](f), L["up"](f))), L["post_feedforward_layernorm_1"], EPS)
            f = f + mx.fast.rms_norm(self.moe(L, h), L["post_feedforward_layernorm_2"], EPS)
            h = (h + mx.fast.rms_norm(f, L["post_feedforward_layernorm"], EPS)) * L["scalar"]
            if trace is not None:
                trace.append(h[-1].astype(mx.float32))
        h = mx.fast.rms_norm(h[-1:], self.norm, EPS)
        return (h @ self.head.T)[0].astype(mx.float32), out

    def scores(self, ids, kind, n, cache=None):
        s, _ = self.forward(ids, cache)
        return s[OFFSET[kind]: OFFSET[kind] + n]
