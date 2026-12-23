import Foundation
import MLX
import MLXFast
import MLXNN

/// The Qwen3 causal backbone shared by the text and image embedding paths:
/// 28 layers of GQA (per-head q/k RMSNorm, RoPE theta 3.5M) over either token
/// embeddings (text) or injected multimodal embeddings (image). Last-token
/// pooling + L2 normalization match `model.py`.
final class Qwen3Backbone: @unchecked Sendable {
    let cfg: OmniConfig
    let w: WeightStore
    private let rope: RoPE
    /// Activation precision for the transformer matmuls + attention. DEFAULT bf16, which keeps
    /// fp32's 8-bit exponent and so cannot overflow where fp32 would not; RMSNorm variance and
    /// the pooled output stay fp32 regardless. Requires bf16 weights (OMNI_BACKBONE_BF16) for
    /// the matmul to actually run in bf16.
    /// `OMNI_COMPUTE_DTYPE=fp32|bf16|fp16` selects it; `OMNI_BF16_COMPUTE=0` still forces fp32.
    /// fp16 exists to price the Neural Engine, which is fp16-only: it trades bf16's exponent
    /// range for three more mantissa bits, so it is the one option that can overflow.
    private let computeDType: DType

    /// mx.compile of the fixed-shape per-layer transformer block - fuses the per-layer
    /// (rmsNorm+attn+rmsNorm+mlp+residuals) subgraph into one kernel to cut per-op dispatch. Output
    /// is bit-identical to the eager path (same ops, same order); compile only changes the schedule.
    ///
    /// POLICY (measured): compile ONLY the B==1 interactive query forward by default. There the fused
    /// dispatch is a ~15-17% latency win - larger on dispatch-bound low-end GPUs - and the (B,Lmax)
    /// cache is naturally bounded to ~one key per distinct query length (measured 8 keys for 8 queries).
    /// Batched INDEXING (B>1) stays EAGER: its (B,Lmax) space explodes (measured 45+ keys for 60 files),
    /// so recompile churn + per-graph memory outweigh the ~4% throughput gain.
    /// OMNI_COMPILE_BLOCK=0 forces eager everywhere: the compiled graphs are the other suspect for
    /// the open media NaN (see OmniEngine.loadValidated), so this stays as that lever.
    private let compileOff: Bool
    /// Compiled block cache keyed by the shape variant `(B, Lmax, hasArrayMask, causal)`. By default
    /// only B==1 forwards of <=512 tokens compile (see forward), so there is one key per distinct
    /// length: queries cluster in a few and reuse them, while each image under the cap with a new
    /// length adds a key of its own. If this map grows without bound on a workload, compile is recompiling too much -> turn the
    /// flag off (it then costs more than it saves). NSLock-guarded; the engine serializes anyway.
    private let blockCacheLock = NSLock()
    private var blockCache: [BlockKey: @Sendable ([MLXArray]) -> [MLXArray]] = [:]

    private struct BlockKey: Hashable { let b: Int; let l: Int; let hasMask: Bool; let causal: Bool }

    private let tokens: TokenTable

    init(weights: WeightStore, config: OmniConfig) {
        self.w = weights
        self.tokens = weights.tokens!   // a backbone without its token table is no model of ours
        self.cfg = config
        self.rope = RoPE(dimensions: config.text.headDim, traditional: false, base: config.text.ropeTheta)
        // bf16 compute by default (faster, half the backbone VRAM); set OMNI_BF16_COMPUTE=0 for the
        // exact fp32 path (the parity test does this to match the fp32 reference fixtures).
        let env = ProcessInfo.processInfo.environment
        switch env["OMNI_COMPUTE_DTYPE"]?.lowercased() {
        case "fp32", "float32": self.computeDType = .float32
        case "fp16", "float16": self.computeDType = .float16
        case "bf16", "bfloat16": self.computeDType = .bfloat16
        default: self.computeDType = env["OMNI_BF16_COMPUTE"] == "0" ? .float32 : .bfloat16
        }
        self.compileOff = ProcessInfo.processInfo.environment["OMNI_COMPILE_BLOCK"] == "0"
    }

    /// The embedding of one special token, or nil when the model has no such row: a gather past
    /// the end of the table reads undefined memory instead of failing.
    func embedSpecial(_ id: Int?) -> MLXArray? {
        guard let id, id >= 0, id < tokens.rows else { return nil }
        return embed([id])
    }

    /// A medium's backbone input: [prefix][start] tokens [end][suffix], `tokens` [1, n, dim] from a
    /// tower. The one place the media wrapper is built - the GPU's injection and the Neural Engine's
    /// rows both read it. Returns the input, its length, and the row the medium's tokens start at.
    func mediaSequence(_ tokens: MLXArray, start: Int?, end: Int?, prefixIds: [Int], suffixIds: [Int]) -> (embeds: MLXArray, length: Int, mediaStart: Int) {
        var parts: [MLXArray] = []
        if !prefixIds.isEmpty { parts.append(embed(prefixIds)) }
        let s = embedSpecial(start), e = embedSpecial(end)
        if let s { parts.append(s) }
        parts.append(tokens)
        if let e { parts.append(e) }
        if !suffixIds.isEmpty { parts.append(embed(suffixIds)) }
        let mediaStart = prefixIds.count + (s == nil ? 0 : 1)
        return (MLX.concatenated(parts, axis: 1), mediaStart + tokens.dim(1) + (e == nil ? 0 : 1) + suffixIds.count, mediaStart)
    }

    /// Embed token ids -> [1, L, dim] (computeDType, batch 1).
    func embed(_ ids: [Int]) -> MLXArray {
        let rows = tokens.take(ids.map { Int32($0) }, shape: [ids.count])  // [L, dim]
        return rows.asType(computeDType).reshaped([1, ids.count, cfg.text.hiddenSize])
    }

    /// Embed a batch of token-id sequences, right-padded to the longest, with the pad
    /// id 0. Returns [B, Lmax, dim] (computeDType) and the real lengths.
    func embedBatch(_ idsList: [[Int]]) -> (embeds: MLXArray, lengths: [Int]) {
        let lengths = idsList.map { $0.count }
        let lmax = lengths.max() ?? 0
        let b = idsList.count
        var flat = [Int32](); flat.reserveCapacity(b * lmax)
        for ids in idsList {
            for id in ids { flat.append(Int32(id)) }
            if ids.count < lmax { flat.append(contentsOf: repeatElement(0, count: lmax - ids.count)) }
        }
        let rows = tokens.take(flat, shape: [b, lmax])   // [B, Lmax, dim]
        return (rows.asType(computeDType), lengths)
    }

    /// SAFE TEXT LEVER (a): build the pooled [B, dim] graph but DO NOT host-sync. The caller
    /// drives `asyncEval` and reads it later, so the GPU forward of the next batch can overlap
    /// the CPU readout of this one. Identical math to `poolBatch` - only the eval is deferred.
    func poolBatchGraph(_ hidden: MLXArray, lengths: [Int]) -> MLXArray {
        // One gather instead of B row-slices + a stack (B+1 kernels -> 1): take each row's
        // last-real-token hidden state via takeAlongAxis on the L axis. Identical rows.
        let picked = MLX.takeAlong(hidden, poolIndexGraph(lengths), axis: 1)         // [B, 1, dim]
        return l2RowsGraph(picked, count: lengths.count)
    }

    /// The [B, 1, 1] gather index that selects each row's last REAL token on the L axis.
    /// Shared by poolBatchGraph and forwardPooled so both narrow to exactly the same rows.
    private func poolIndexGraph(_ lengths: [Int]) -> MLXArray {
        MLXArray(lengths.map { Int32($0 - 1) }, [lengths.count, 1, 1])
    }

    /// [B, 1, dim] (or [B, dim]) -> fp32 L2-normalized [B, dim]. Factored out of poolBatchGraph so
    /// the tail-narrowed forward reuses the byte-for-byte same pooling arithmetic.
    private func l2RowsGraph(_ picked: MLXArray, count: Int) -> MLXArray {
        var stacked = picked.reshaped([count, cfg.text.hiddenSize]).asType(.float32)
        stacked = stacked / MLX.sqrt((stacked * stacked).sum(axis: 1, keepDims: true))
        return stacked
    }

    /// Read an already-(async)evaluated pooled [B, dim] tensor back to host rows. `eval` here is
    /// a no-op wait if `asyncEval` already finished (the pipeline overlapped it with the next GPU
    /// forward); it blocks only if the GPU is still mid-batch - so no torn reads either way.
    func poolBatchReadout(_ stacked: MLXArray, count: Int) -> [[Float]] {
        let dim = cfg.text.hiddenSize
        eval(stacked)
        let flat = stacked.asArray(Float.self)
        return (0 ..< count).map { Array(flat[$0 * dim ..< ($0 + 1) * dim]) }
    }

    /// Run the transformer over precomputed embeddings -> hidden after final norm [B, L, dim].
    /// `lengths` (batched, right-padded) is used to build the bidirectional padding mask for
    /// Nano; pass nil for a single sequence.
    /// `pace`: submitted a layer at a time, with a hand-over between two (LayerPace); nil runs whole.
    func forward(inputsEmbeds: MLXArray, length L: Int, lengths: [Int]? = nil, pace: GPUYieldPoint? = nil) -> MLXArray {
        let mask = attentionMask(inputsEmbeds, lengths: lengths)
        var h = inputsEmbeds.asType(computeDType)
        // Compile policy: B==1 SHORT forwards (interactive queries, <=512 tokens) by default; env can
        // force all/none. The L cap keeps LARGE media off the compiled path: image/audio injections
        // are B==1 too, and one past 512 tokens would cold-compile a new (1, L) graph (~1ms on a
        // ~19ms backbone pass) with little chance of reuse. It does not keep all media off: the
        // 262,144 px floor puts an image at 256 visual tokens or more, and the many small images
        // that land in 256-512 DO take the compiled path, each new length compiling and caching a
        // graph. Queries cluster in a handful of short lengths and reuse their graphs (measured
        // 8 keys, 15-17% win).
        let B = inputsEmbeds.dim(0)
        let useCompiled = !compileOff && B == 1 && inputsEmbeds.dim(1) <= 512
        if useCompiled {
            h = forwardCompiled(h, mask: mask)
        } else {
            var steps = pace.map { LayerPace(kind: "text \(cfg.text.hiddenSize)", rows: B * inputsEmbeds.dim(1), yieldPoint: $0) }
            for i in 0 ..< cfg.text.numLayers {
                let p = "language_model.layers.\(i)."
                h = h + attention(rmsNorm(h, p + "input_layernorm.weight"), p, mask: mask)
                h = h + mlp(rmsNorm(h, p + "post_attention_layernorm.weight"), p)
                if i + 1 < cfg.text.numLayers { steps?.layer(h) }
            }
        }
        return rmsNorm(h, "language_model.norm.weight")
    }

    /// SAFE TEXT LEVER (c): `forward` + last-token pool, with the FINAL layer's per-row tail run only
    /// on the rows the pool keeps.
    ///
    /// Last-token pooling reads exactly one row per sequence (poolBatchGraph). Attention mixes rows,
    /// so layers 0..N-2 and the last layer's attention must run at full [B, Lmax] width. But after
    /// the last attention nothing mixes rows again: the post-attention rmsNorm, gate/up/down, the
    /// second residual and the final norm are all strictly per-row, and every row but the pooled one
    /// is then discarded. So we gather the pooled rows right after the last attention and run that
    /// tail on [B, 1, dim] instead of [B, Lmax, dim]. For a B=16, Lmax~500 batch that is 16 rows of
    /// MLP instead of 8000. The last layer's MLP is 3 x hidden x intermediate of the 12-layer
    /// backbone's parameters (6.25% on nano: 7.08M of 113.2M), removed for (Lmax-1)/Lmax of the rows,
    /// plus one [B, Lmax, intermediate] transient, two full-width residual adds and two full-width
    /// norm passes per forward.
    ///
    /// NOT bit-identical to forward+poolBatchGraph: the tail GEMMs go from M = B*Lmax to M = B, and a
    /// different tile config regroups the fp32 K-accumulation. Every op and its order on the
    /// surviving row are unchanged, so the drift is at rounding level - gated by levercheck
    /// (cos >= 0.999) and the reference fixtures, not by a bit compare.
    ///
    /// Falls back to the plain route when disabled OR when the compiled whole-block path would be
    /// used (that graph is traced at full width and must not be bypassed silently).
    /// OMNI_TAIL_ROWS=0 disables.
    func forwardPooled(inputsEmbeds: MLXArray, lengths: [Int], pace: GPUYieldPoint? = nil) -> MLXArray {
        let B = inputsEmbeds.dim(0)
        let wouldCompile = !compileOff && B == 1 && inputsEmbeds.dim(1) <= 512
        guard Self.tailRowsEnabled, !wouldCompile, cfg.text.numLayers > 1, B == lengths.count else {
            let hidden = forward(inputsEmbeds: inputsEmbeds, length: 0, lengths: lengths, pace: pace)
            return poolBatchGraph(hidden, lengths: lengths)
        }
        let mask = attentionMask(inputsEmbeds, lengths: lengths)
        var h = inputsEmbeds.asType(computeDType)
        let last = cfg.text.numLayers - 1
        var steps = pace.map { LayerPace(kind: "text \(cfg.text.hiddenSize)", rows: B * inputsEmbeds.dim(1), yieldPoint: $0) }
        for i in 0 ..< last {
            let p = "language_model.layers.\(i)."
            h = h + attention(rmsNorm(h, p + "input_layernorm.weight"), p, mask: mask)
            h = h + mlp(rmsNorm(h, p + "post_attention_layernorm.weight"), p)
            steps?.layer(h)
        }
        // Final layer: attention at full width (it is the last op that reads other rows), then narrow.
        let p = "language_model.layers.\(last)."
        h = h + attention(rmsNorm(h, p + "input_layernorm.weight"), p, mask: mask)
        h = MLX.takeAlong(h, poolIndexGraph(lengths), axis: 1)                       // [B, 1, dim]
        h = h + mlp(rmsNorm(h, p + "post_attention_layernorm.weight"), p)
        h = rmsNorm(h, "language_model.norm.weight")
        return l2RowsGraph(h, count: lengths.count)
    }

    // PAPER LEVER: var so the paper suite can A/B tail-row narrowing in-process (see PaperLevers).
    nonisolated(unsafe) static var tailRowsEnabled = ProcessInfo.processInfo.environment["OMNI_TAIL_ROWS"] != "0"

    /// SAFE TEXT LEVER (b): run all `numLayers` blocks through one compiled kernel.
    ///
    /// The block function takes `h` plus that layer's weight tensors as MLXArray *inputs* (never
    /// closed-over constants), so a single compiled graph is reused for every layer - only the
    /// input weights differ per call. It is keyed by the shape variant `(B, Lmax, maskKind)`;
    /// bucketing keeps Lmax near-uniform so only a handful of compiles ever happen. The mask, when
    /// it is an additive array (Nano batched), is also an input so its values don't bake in.
    ///
    /// Numerics are identical to the eager loop: the exact same ops (rmsNorm, q/k/v proj, optional
    /// head-norm, rope, SDPA, o_proj, gate/up/down) in the exact same order. compile() only fuses
    /// dispatch; it does not reorder or re-associate float math.
    private func forwardCompiled(_ hIn: MLXArray, mask: MLXFast.ScaledDotProductAttentionMaskMode) -> MLXArray {
        let B = hIn.dim(0), Lmax = hIn.dim(1)
        // Distinguish an additive array mask (whose VALUES we pass as an input) from the
        // structural .causal / .none modes (baked into the compiled graph, no values to vary).
        var maskArray: MLXArray? = nil
        var causal = false
        switch mask {
        case .array(let m): maskArray = m
        case .causal: causal = true
        default: break
        }
        let key = BlockKey(b: B, l: Lmax, hasMask: maskArray != nil, causal: causal)
        let block = compiledBlock(for: key)

        var h = hIn
        // Per-layer weight set, in a FIXED order that both the call site and the compiled body agree on.
        for i in 0 ..< cfg.text.numLayers {
            let p = "language_model.layers.\(i)."
            var args: [MLXArray] = [h]
            for name in Qwen3Backbone.layerWeightNames {
                // q_norm / k_norm are absent on Nano. Feed a 1x1 sentinel so the input arity is
                // fixed; the compiled body skips it when the model has no head-norm (cfg-constant).
                let key = p + name
                args.append(w.has(key) ? w[key] : oneSentinel)
            }
            if let m = maskArray { args.append(m) }
            h = block(args)[0]
        }
        return h
    }

    /// Shared placeholder for absent optional weights (nano has no q/k head-norms) - previously a
    /// fresh tiny host array per missing weight per layer per compiled forward (56 allocs/forward).
    /// Instance-held (the class is @unchecked Sendable; forwards are engine-serialized).
    private lazy var oneSentinel = MLXArray([Float(1)])

    /// Weight tensor names consumed by one transformer block, in the order `forwardCompiled` packs
    /// them and `buildBlock` unpacks them. Must stay in sync between the two.
    private static let layerWeightNames = [
        "input_layernorm.weight",
        "self_attn.q_proj.weight", "self_attn.k_proj.weight", "self_attn.v_proj.weight",
        "self_attn.q_norm.weight", "self_attn.k_norm.weight",
        "self_attn.o_proj.weight",
        "post_attention_layernorm.weight",
        "mlp.gate_proj.weight", "mlp.up_proj.weight", "mlp.down_proj.weight",
    ]

    private func compiledBlock(for key: BlockKey) -> @Sendable ([MLXArray]) -> [MLXArray] {
        blockCacheLock.lock(); defer { blockCacheLock.unlock() }
        if let f = blockCache[key] { return f }
        let f = compile(shapeless: false, buildBlock(causal: key.causal, hasMask: key.hasMask))
        blockCache[key] = f
        // OMNI_COMPILE_DEBUG=1 surfaces recompile churn: if this count climbs past a handful of
        // buckets on a sustained index, compile is recompiling too much and is a net loss.
        if ProcessInfo.processInfo.environment["OMNI_COMPILE_DEBUG"] == "1" {
            FileHandle.standardError.write(Data("compiledBlock cache size=\(blockCache.count) key=(B=\(key.b),L=\(key.l),mask=\(key.hasMask),causal=\(key.causal))\n".utf8))
        }
        return f
    }

    /// Pure-graph body of one transformer block, taking `[h, <layer weights...>, mask?]` and
    /// returning `[h_out]`. Closes over only cfg constants (dims, eps, whether head-norm exists),
    /// never over any MLXArray - so compile sees the weights/mask purely as inputs.
    private func buildBlock(causal: Bool, hasMask: Bool) -> ([MLXArray]) -> [MLXArray] {
        let t = cfg.text
        let eps = t.rmsNormEps
        let cdt = computeDType
        let rope = self.rope
        let hasHeadNorm = w.has("language_model.layers.0.self_attn.q_norm.weight")
        let scale = Float(pow(Double(t.headDim), -0.5))

        let fused = Self.fusedNorm
        func rms(_ x: MLXArray, _ wt: MLXArray) -> MLXArray {
            if fused { return MLXFast.rmsNorm(x, weight: wt, eps: eps) }
            let xf = x.asType(.float32)
            let v = MLX.mean(xf * xf, axis: -1, keepDims: true)
            return (xf * MLX.rsqrt(v + eps) * wt.asType(.float32)).asType(cdt)
        }
        func lin(_ x: MLXArray, _ wt: MLXArray) -> MLXArray { matmul(x, wt.transposed(1, 0)) }

        return { args in
            var idx = 0
            func next() -> MLXArray { defer { idx += 1 }; return args[idx] }
            let h = next()
            let inLN = next()
            let qW = next(), kW = next(), vW = next()
            let qNorm = next(), kNorm = next()      // sentinels when !hasHeadNorm
            let oW = next()
            let postLN = next()
            let gateW = next(), upW = next(), downW = next()
            let mArr: MLXArray? = hasMask ? args[idx] : nil

            // --- attention ---
            let xn = rms(h, inLN)
            let B = xn.dim(0)
            var q = lin(xn, qW).reshaped([B, -1, t.numHeads, t.headDim]).transposed(0, 2, 1, 3)
            var k = lin(xn, kW).reshaped([B, -1, t.numKVHeads, t.headDim]).transposed(0, 2, 1, 3)
            let v = lin(xn, vW).reshaped([B, -1, t.numKVHeads, t.headDim]).transposed(0, 2, 1, 3)
            if hasHeadNorm {
                q = rms(q, qNorm)
                k = rms(k, kNorm)
            }
            q = rope(q, offset: 0)
            k = rope(k, offset: 0)
            let maskMode: MLXFast.ScaledDotProductAttentionMaskMode =
                causal ? .causal : (mArr.map { .array($0) } ?? .none)
            var o = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: maskMode)
            o = o.transposed(0, 2, 1, 3).reshaped([B, -1, t.numHeads * t.headDim])
            let h1 = h + lin(o, oW)

            // --- mlp ---
            let xn2 = rms(h1, postLN)
            let gate = MLXNN.silu(lin(xn2, gateW))
            let up = lin(xn2, upW)
            let h2 = h1 + lin(gate * up, downW)
            return [h2]
        }
    }

    /// Small (Qwen3) is causal. Nano (bidirectional LLaMA / EuroBERT) attends everywhere, with a
    /// padding-only additive mask (-1e9 on pad columns) when batched - matching the reference
    /// `_bidi_mask` - and full attention for a single sequence.
    private func attentionMask(_ embeds: MLXArray, lengths: [Int]?) -> MLXFast.ScaledDotProductAttentionMaskMode {
        if cfg.text.isCausal { return .causal }
        let B = embeds.dim(0), Lmax = embeds.dim(1)
        guard let lengths, B > 1 else { return .none }
        var m = [Float](repeating: 0, count: B * Lmax)
        for b in 0 ..< B where lengths[b] < Lmax {
            for j in lengths[b] ..< Lmax { m[b * Lmax + j] = -1e9 }
        }
        // The additive mask must share the query dtype: MLX fast SDPA rejects a fp32 mask against
        // bf16 q/k/v (the default compute dtype), which crashed the batched text path.
        return .array(MLXArray(m, [B, 1, 1, Lmax]).asType(computeDType))
    }

    // MARK: - Whole-forward compiled query path

    /// Bucket lengths for the padded B==1 whole-forward graphs.
    private static let queryBuckets = [16, 32, 64, 128, 256, 512]
    /// One compiled graph per bucket spanning the token rows (TokenTable) -> all layers -> final norm ->
    /// last-real-token pool -> L2 normalize. qbench measured the warm single-query embed at a
    /// FLAT 2.5ms regardless of query length, vs 0.55ms/query amortized inside a batch - i.e.
    /// ~2ms of per-call dispatch (graph build + per-block submission). Padding to a handful of
    /// fixed bucket lengths makes the whole forward one pre-traced graph. Parity: padded columns
    /// are masked exactly like the batched right-padded path (whose equality to per-string
    /// encode is an existing test gate); pads sit AFTER the real tokens so absolute rope
    /// positions of real tokens are unchanged, and the pool reads index n-1. Weights are
    /// trace-time constants; the cache is per-instance, and weight recovery swaps instances.
    private var queryWholeCache: [Int: ([MLXArray]) -> [MLXArray]] = [:]

    /// The pooled, L2-normalized query vector as an UNEVALUATED graph - the caller can fuse its
    /// evaluation into downstream work (the store's scan), paying ONE GPU round-trip for
    /// embed + search instead of two. nil when the ids exceed the largest bucket or compilation
    /// is disabled. OMNI_QUERY_WHOLE=0 disables (A/B + safety).
    func pooledQueryGraph(ids: [Int]) -> MLXArray? {
        guard Self.queryWholeEnabled, !compileOff, !ids.isEmpty,
              let L = Self.queryBuckets.first(where: { $0 >= ids.count }) else { return nil }
        let n = ids.count
        let f = cachedQueryWhole(L)
        var padded = ids.map(Int32.init)
        padded.append(contentsOf: repeatElement(0, count: L - n))
        var inputs: [MLXArray] = [tokens.take(padded, shape: [1, L]), MLXArray([Int32(n - 1)], [1, 1, 1])]
        if !cfg.text.isCausal {
            // Padding-column additive mask, the B==1 row of attentionMask's batched formula
            // (which skips B==1 - unpadded single sequences never needed one). Causal models
            // need none: real rows can never attend forward into the pad tail under .causal.
            var m = [Float](repeating: 0, count: L)
            for j in n ..< L { m[j] = -1e9 }
            inputs.append(MLXArray(m, [1, 1, 1, L]).asType(computeDType))
        }
        return f(inputs)[0]
    }

    /// nil when the ids exceed the largest bucket or compilation is disabled - the caller falls
    /// back to the layered path.
    func encodePooledBucketed(ids: [Int]) -> [Float]? {
        guard let out = pooledQueryGraph(ids: ids) else { return nil }
        eval(out)
        return out.asArray(Float.self)
    }
    static let queryWholeEnabled = ProcessInfo.processInfo.environment["OMNI_QUERY_WHOLE"] != "0"

    private func cachedQueryWhole(_ L: Int) -> ([MLXArray]) -> [MLXArray] {
        if let f = queryWholeCache[L] { return f }
        let causal = cfg.text.isCausal
        let f: ([MLXArray]) -> [MLXArray] = compile(shapeless: false) { [unowned self] xs in
            let mask: MLXFast.ScaledDotProductAttentionMaskMode = causal ? .causal : .array(xs[2])
            var h = xs[0].asType(computeDType)   // [1, L, dim]
            for i in 0 ..< cfg.text.numLayers {
                let p = "language_model.layers.\(i)."
                h = h + attention(rmsNorm(h, p + "input_layernorm.weight"), p, mask: mask)
                h = h + mlp(rmsNorm(h, p + "post_attention_layernorm.weight"), p)
            }
            h = rmsNorm(h, "language_model.norm.weight")
            let picked = MLX.takeAlong(h, xs[1], axis: 1)                                  // [1, 1, dim]
            var v = picked.reshaped([cfg.text.hiddenSize]).asType(.float32)
            v = v / MLX.sqrt((v * v).sum())
            return [v]
        }
        queryWholeCache[L] = f
        return f
    }

    /// Last-token pool of a [1, L, dim] hidden state -> L2-normalized [Float].
    func pool(_ hidden: MLXArray, length L: Int, truncateDim: Int? = nil) -> [Float] {
        var pooled = poolGraph(hidden, length: L)
        if let d = truncateDim, d < cfg.text.hiddenSize {
            pooled = pooled[0 ..< d]
            pooled = pooled / MLX.sqrt((pooled * pooled).sum())
        }
        eval(pooled)
        return pooled.asArray(Float.self)
    }

    /// Graph-only last-token pool (fp32, L2-normalized, UNEVALUATED). Lets a caller build several
    /// sequences' pools and evaluate them in ONE eval instead of one GPU drain per sequence.
    func poolGraph(_ hidden: MLXArray, length L: Int) -> MLXArray {
        let pooled = hidden[0, L - 1].asType(.float32)
        return pooled / MLX.sqrt((pooled * pooled).sum())
    }

    // MARK: - Layers

    private func linear(_ x: MLXArray, _ key: String) -> MLXArray {
        matmul(x, w[key].transposed(1, 0))
    }

    /// Fused RMSNorm (MLXFast.rmsNorm, one kernel) vs the hand-rolled chain (cast + square + mean +
    /// rsqrt + 2 muls + cast = ~6 dispatches and intermediates, x3 norms x28 layers per forward).
    /// The fused kernel accumulates the variance in fp32 internally - the same numeric intent as the
    /// hand-rolled fp32 path - and it is what the Python reference itself runs (mlx nn.RMSNorm wraps
    /// mx.fast.rms_norm), so the fixture parity gate validates the swap directly. OMNI_FUSED_NORM=0
    /// restores the hand-rolled chain. KEPT DELIBERATELY: its off arm is also the only switch that
    /// takes the towers' `compile(shapeless:)` kernels out of the media path, which is where the open
    /// cold-launch NaN lives (see OmniEngine.loadValidated) - a lever for that, not a settled A/B.
    static let fusedNorm = ProcessInfo.processInfo.environment["OMNI_FUSED_NORM"] != "0"

    private func rmsNorm(_ x: MLXArray, _ key: String) -> MLXArray {
        if Self.fusedNorm { return MLXFast.rmsNorm(x, weight: w[key], eps: cfg.text.rmsNormEps) }
        let xf = x.asType(.float32)
        let v = MLX.mean(xf * xf, axis: -1, keepDims: true)
        return (xf * MLX.rsqrt(v + cfg.text.rmsNormEps) * w[key].asType(.float32)).asType(computeDType)
    }

    private func attention(_ x: MLXArray, _ p: String, mask: MLXFast.ScaledDotProductAttentionMaskMode) -> MLXArray {
        let t = cfg.text
        let B = x.dim(0)   // batch (1 for single, B for batched right-padded sequences)
        var q = linear(x, p + "self_attn.q_proj.weight").reshaped([B, -1, t.numHeads, t.headDim]).transposed(0, 2, 1, 3)
        var k = linear(x, p + "self_attn.k_proj.weight").reshaped([B, -1, t.numKVHeads, t.headDim]).transposed(0, 2, 1, 3)
        let v = linear(x, p + "self_attn.v_proj.weight").reshaped([B, -1, t.numKVHeads, t.headDim]).transposed(0, 2, 1, 3)
        // Per-head q/k RMSNorm is a Qwen3 feature (Small). Nano is Qwen2-style and omits these
        // weights, so apply the norm only when present - matching the reference.
        if w.has(p + "self_attn.q_norm.weight") { q = headNorm(q, p + "self_attn.q_norm.weight") }
        if w.has(p + "self_attn.k_norm.weight") { k = headNorm(k, p + "self_attn.k_norm.weight") }
        q = rope(q, offset: 0)
        k = rope(k, offset: 0)
        let scale = Float(pow(Double(t.headDim), -0.5))
        var out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: mask)
        out = out.transposed(0, 2, 1, 3).reshaped([B, -1, t.numHeads * t.headDim])
        return linear(out, p + "self_attn.o_proj.weight")
    }

    private func headNorm(_ x: MLXArray, _ key: String) -> MLXArray {
        if Self.fusedNorm { return MLXFast.rmsNorm(x, weight: w[key], eps: cfg.text.rmsNormEps) }
        let xf = x.asType(.float32)
        let v = MLX.mean(xf * xf, axis: -1, keepDims: true)
        return (xf * MLX.rsqrt(v + cfg.text.rmsNormEps) * w[key].asType(.float32)).asType(computeDType)
    }

    /// silu(g) * u is 3 elementwise kernels eagerly (sigmoid, mul, mul) over the [B*L, inter]
    /// activation per layer; one fused shapeless-compiled kernel instead (purely elementwise, the
    /// shapeless-safe case; same expression tree). The compiled B==1 query path already fuses this
    /// inside its block graph - this covers the EAGER batched indexing path. OMNI_FUSED_NORM=0
    /// restores eager.
    private static let siluGateCompiled: @Sendable ([MLXArray]) -> [MLXArray] = compile(shapeless: true) { xs in
        let (g, u) = (xs[0], xs[1])
        return [(g * MLX.sigmoid(g)) * u]
    }

    private func mlp(_ x: MLXArray, _ p: String) -> MLXArray {
        let g = linear(x, p + "mlp.gate_proj.weight")
        let up = linear(x, p + "mlp.up_proj.weight")
        let a = Self.fusedNorm ? Self.siluGateCompiled([g, up])[0] : MLXNN.silu(g) * up
        return linear(a, p + "mlp.down_proj.weight")
    }
}
