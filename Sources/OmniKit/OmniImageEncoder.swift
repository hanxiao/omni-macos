import Foundation
import CoreGraphics
import MLX

/// Vision path: Qwen3-VL ViT + merger embed an image, the features are wrapped as
/// `<|vision_start|>` + image tokens + `<|vision_end|>` and run through the shared
/// Qwen3 backbone, last-token pooled + L2. Same embedding space as the text path,
/// so scanned PDFs and image files are searchable with text queries.
public final class OmniImageEncoder: @unchecked Sendable {
    private let backbone: Qwen3Backbone
    private let tower: OmniVisionTower
    private let cfg: OmniConfig
    /// Sequence length (tokens: prefix + vision patches + wrappers) of the last encode.
    /// For a batched encode this is the SUM of the per-image sequence lengths (so the indexer's
    /// tok/s accounting matches a serial run of the same images).
    public private(set) var lastSequenceLength = 0

    /// Pixel/token budget that caps how many images go into one vision-tower forward. The vision
    /// attention is block-diagonal (O(sum_i N_i^2)), but patch-embed / pos-embed / the 24 MLP
    /// blocks scale with the PACKED patch count sum_i N_i, and the merger + backbone allocate
    /// O(sum_i N_i) activations. Capping the packed patch count bounds peak VRAM regardless of how
    /// many images the indexer hands us. Default 8192 patches ~= 8 max-resolution images
    /// (1.31M px / 256 px-per-patch ~= 5120 patches each is the worst case; typical doc scans are
    /// far smaller). Override with OMNI_IMAGE_PATCH_BUDGET. Conservative by design.
    private var patchBudget: Int {
        if let s = ProcessInfo.processInfo.environment["OMNI_IMAGE_PATCH_BUDGET"], let v = Int(s), v > 0 {
            return v
        }
        // Scale to the USER'S memory cap, not physical RAM: the packed-patch count is the vision
        // tower's main VRAM driver, and a smaller budget only packs fewer images per forward -
        // per-image vectors are unchanged to fp16 rounding (B=1 is block-diagonal; cosine 0.9999, see
        // `carve`), so retrieval is identical.
        // Down-only: at the default 6GB cap this is the historical 8192, and a tighter cap pulls
        // it down (the old physical-RAM rule ignored a small cap on a big machine). It does NOT
        // scale up - measured at 3x budget the throughput is flat (18.6s vs 18.8s per 60 images;
        // the per-image backbone pass dominates), so a bigger pack only raises transient peak.
        // Computed per call so a Settings change applies immediately.
        return OmniMemoryBudget.scaled(anchor6GB: 8192, floor: 2048, ceiling: 8192)
    }

    public init?(weights: WeightStore, config: OmniConfig) {
        guard weights.has("vision_tower.patch_embed.proj.weight"),
              weights.has("merger.linear_fc2.weight") else { return nil }
        self.backbone = Qwen3Backbone(weights: weights, config: config)
        self.tower = OmniVisionTower(weights: weights, config: config)
        self.cfg = config
    }

    /// Embed one image from a CGImage. `prefixIds` is the retrieval prefix
    /// ("Query: " / "Document: ") tokenized - prepended per the official model card.
    public func encode(_ image: CGImage, prefixIds: [Int] = [], suffixIds: [Int] = [], yieldPoint: GPUYieldPoint? = nil) -> [Float]? {
        let (pixelValues, grid) = OmniVisionPreprocess.preprocess(image)
        return encode(pixelValues: pixelValues, gridTHW: grid, prefixIds: prefixIds, suffixIds: suffixIds, tagger: nil, yieldPoint: yieldPoint).vec
    }

    /// Already-preprocessed (pixelValues, grid) for one image. Used by the batched path so the
    /// CPU preprocess can be done off the GPU-serializer thread (in the indexer's decode stage).
    public typealias Preprocessed = (pixelValues: MLXArray, gridTHW: [(Int, Int, Int)])

    /// Batch-N image embedding. The expensive, dominant step - the vision tower - runs as ONE
    /// block-diagonal forward over all `inputs` (cu_seqlens windows, no cross-image leakage), per
    /// `patchBudget`-bounded chunk. The cheap per-image backbone injection + last-token pool then
    /// runs once per image (B=1). Returns one [Float] per input, in input order.
    ///
    /// `inputs` is capped to `patchBudget` packed patches per tower forward; more images are split
    /// into successive bounded forwards, so peak VRAM stays bounded regardless of how many images
    /// the caller passes.
    ///
    /// N=1 is bit-identical to `encode(pixelValues:gridTHW:)`: a single-item tower forward (cu_seqlens
    /// = [0, h*w], one full-attention window) and the same single-sequence backbone + pool.
    public func encode(images inputs: [Preprocessed], prefixIds: [Int] = [], suffixIds: [Int] = []) -> [[Float]] {
        encode(images: inputs, prefixIds: prefixIds, suffixIds: suffixIds, tagger: nil).vecs
    }

    /// Same batched embedding, optionally scoring each image's patch rows against `tagger`'s
    /// label matrix INSIDE the same per-chunk eval (the hidden states are already computed for
    /// pooling; tagging adds one matmul + reduce per image, no extra forward). `tagScores[i]` is
    /// the raw [2V] score vector for input i (see OmniTagger.finalize), nil array when no tagger.
    /// `yieldPoint` runs between chunks, when nothing is in flight (each chunk evaluates before the
    /// next is built): see OmniTextEncoder.encodeTokenBatchesPipelined. `carve`, asked before each
    /// chunk, makes it ONE image while true: someone is searching, and a query that arrives waits
    /// for the chunk in flight. Asked per chunk, not per call: a batch that began before the first
    /// keystroke ran to its end in full chunks, and a typed query waited p50 51-65 ms behind them
    /// (querylat, 16 mixed images). Vectors are per image either way, to fp16 rounding (cosine
    /// 0.9999: the kernels tile by the packed row count), as the per-call carve always gave.
    public func encode(images inputs: [Preprocessed], prefixIds: [Int] = [], suffixIds: [Int] = [],
                       tagger: OmniTagger?,
                       yieldPoint: @escaping GPUYieldPoint = { _ in },
                       carve: () -> Bool = { false }) -> (vecs: [[Float]], tagScores: [[Float]]?) {
        if inputs.isEmpty { lastSequenceLength = 0; return ([], tagger == nil ? nil : []) }
        var out: [[Float]] = []
        out.reserveCapacity(inputs.count)
        var scores: [[Float]] = []
        var seqTotal = 0
        var i = 0
        while i < inputs.count {
            if i > 0 { yieldPoint {} }
            // Greedily fill a chunk up to the patch budget (always take >=1 to make progress).
            var j = i
            var packed = 0
            let budget = carve() ? 0 : patchBudget
            while j < inputs.count {
                let n = inputs[j].gridTHW.reduce(0) { $0 + $1.0 * $1.1 * $1.2 }
                if j > i && packed + n > budget { break }
                packed += n
                j += 1
            }
            let chunk = Array(inputs[i ..< j])
            let (vecs, chunkScores, seq) = encodeChunk(chunk, prefixIds: prefixIds, suffixIds: suffixIds, tagger: tagger,
                                                       yieldPoint: yieldPoint)
            out.append(contentsOf: vecs)
            if let chunkScores { scores.append(contentsOf: chunkScores) }
            seqTotal += seq
            i = j
        }
        lastSequenceLength = seqTotal
        return (out, tagger == nil ? nil : scores)
    }

    /// One bounded (block-diagonal) vision-tower forward over the chunk, then a B=1 backbone pass
    /// per image. Returns the per-image vectors and the sum of per-image sequence lengths (tok/s).
    /// With a `tagger`, each image's patch hidden rows (already computed for the pool) are also
    /// scored against the label matrix as part of the SAME eval; the [2V] score rows come back
    /// alongside the vectors.
    private func encodeChunk(_ inputs: [Preprocessed], prefixIds: [Int], suffixIds: [Int],
                             tagger: OmniTagger? = nil,
                             yieldPoint: @escaping GPUYieldPoint = { _ in }) -> (vecs: [[Float]], tagScores: [[Float]]?, seqTotal: Int) {
        // Pack pixel values + grids for a single block-diagonal tower forward.
        let packedPixels = inputs.count == 1 ? inputs[0].pixelValues
            : MLX.concatenated(inputs.map { $0.pixelValues }, axis: 0)
        let packedGrid = inputs.flatMap { $0.gridTHW }
        let tT = Self.mediaTiming ? Date() : nil
        let perImage = tower.forwardPerItem(packedPixels, gridTHW: packedGrid, yieldPoint: yieldPoint)  // [[N_i/merge^2, dim]]
        let tBuilt = Self.mediaTiming ? Date() : nil
        // Realize the (packed) tower features before the backbone runs. This frees the tower's large
        // packed activations before the backbone allocates its own - bounding peak memory per chunk.
        eval(perImage)
        yieldPoint {}   // the tower's output is resident: a waiting query can have the GPU here
        if let tT, let tBuilt {
            let toks = perImage.reduce(0) { $0 + $1.dim(0) }
            print(String(format: "[media] tower(%d imgs, %d toks) build=%.1fms eval=%.1fms", inputs.count, toks,
                         tBuilt.timeIntervalSince(tT) * 1000, -tBuilt.timeIntervalSinceNow * 1000))
        }

        // Backbone injection is kept at B=1 PER IMAGE (the proven, bit-identical scalar path).
        // The vision tower - the media bottleneck per the profile (~163ms nano / 418ms small,
        // tower-dominated) - is what we batch into ONE block-diagonal forward above. The backbone
        // pass over a single ~1.2k-token sequence is cheap, and a batched bidirectional (Nano)
        // backbone forward over packed vision-feature sequences was measured to be numerically
        // unstable on this GPU (intermittent cos~0.97 vs single), so we deliberately do NOT batch
        // it: every returned vector is exactly what the single-image path produces. Small (causal)
        // is stable batched, but keeping ONE code path keeps N=1 bit-identical for both variants.
        //
        // Two chunk-level cheapenings that do NOT change any graph:
        //  - the wrapper embeds (prefix / vision_start / vision_end / suffix) are identical for
        //    every image, so they are built once per chunk instead of once per image;
        //  - each image's pooled vector is built as a GRAPH and all of them evaluate in ONE eval,
        //    instead of a full GPU drain + host readback per image (the graphs are independent, so
        //    peak memory matches the largest single forward, as before).
        let tLoop = Self.mediaTiming ? Date() : nil
        let dim = cfg.text.hiddenSize
        let preEmbed: MLXArray? = prefixIds.isEmpty ? nil : backbone.embed(prefixIds)
        let startEmbed = backbone.embedSpecial(cfg.visionStartTokenId)
        let endEmbed = backbone.embedSpecial(cfg.visionEndTokenId)
        let wrap = (startEmbed == nil ? 0 : 1) + (endEmbed == nil ? 0 : 1)
        let sufEmbed: MLXArray? = suffixIds.isEmpty ? nil : backbone.embed(suffixIds)
        // Each image's backbone sequence: [prefix][vision_start] patches [vision_end][suffix].
        var seqs: [(embeds: MLXArray, length: Int, n: Int)] = []
        seqs.reserveCapacity(perImage.count)
        var seqTotal = 0
        for feats in perImage {
            let n = feats.dim(0)
            var parts: [MLXArray] = []
            if let preEmbed { parts.append(preEmbed) }
            if let startEmbed { parts.append(startEmbed) }
            parts.append(feats.asType(.float32).reshaped([1, n, dim]))
            if let endEmbed { parts.append(endEmbed) }
            if let sufEmbed { parts.append(sufEmbed) }
            let length = prefixIds.count + n + wrap + suffixIds.count
            seqs.append((MLX.concatenated(parts, axis: 1), length, n))
            seqTotal += length
        }
        // The image's patch rows sit between [prefix][vision_start] and [vision_end]: rows
        // [pStart, pStart + n) of its hidden state, the same tensor the pool reads - the tag score
        // graph joins this chunk's single eval below.
        let pStart = prefixIds.count + (startEmbed == nil ? 0 : 1)
        var pooledAt = [MLXArray?](repeating: nil, count: seqs.count)
        var tagAt = [MLXArray?](repeating: nil, count: seqs.count)
        for group in Self.backboneGroups(seqs.map(\.length)) {
            if group.count == 1 {
                let i = group[0], s = seqs[i]
                let hidden = backbone.forward(inputsEmbeds: s.embeds, length: s.length, pace: yieldPoint)
                let pool = backbone.poolGraph(hidden, length: s.length)
                pooledAt[i] = pool
                if let tagger { tagAt[i] = tagger.scoreGraph(patches: hidden[0, pStart ..< (pStart + s.n)], pooled: pool) }
                continue
            }
            // ONE forward for the group, right-padded to its longest; equal lengths need no mask.
            let lens = group.map { seqs[$0].length }
            let lmax = lens.max() ?? 0
            let rows = group.map { i -> MLXArray in
                let s = seqs[i]
                guard s.length < lmax else { return s.embeds }
                return MLX.concatenated([s.embeds, MLXArray.zeros([1, lmax - s.length, dim], dtype: s.embeds.dtype)], axis: 1)
            }
            let uniform = lens.allSatisfy { $0 == lmax }
            let hidden = backbone.forward(inputsEmbeds: MLX.concatenated(rows, axis: 0), length: lmax,
                                          lengths: uniform ? nil : lens, pace: yieldPoint)
            let stacked = backbone.poolBatchGraph(hidden, lengths: lens)        // [B, dim] fp32, L2
            for (k, i) in group.enumerated() {
                let pool = stacked[k]
                pooledAt[i] = pool
                if let tagger { tagAt[i] = tagger.scoreGraph(patches: hidden[k, pStart ..< (pStart + seqs[i].n)], pooled: pool) }
            }
        }
        let pooled = pooledAt.map { $0! }
        let tagGraphs = tagAt.compactMap { $0 }
        let tB = Self.mediaTiming ? Date() : nil
        if let tLoop, let tB { print(String(format: "[media] bb-graph-build(%d imgs) %.1fms", perImage.count, tB.timeIntervalSince(tLoop) * 1000)) }
        eval(pooled + tagGraphs)
        if let tB { print(String(format: "[media] bb-eval(%d imgs, %d toks) %.1fms", perImage.count, seqTotal, -tB.timeIntervalSinceNow * 1000)) }
        return (pooled.map { $0.asArray(Float.self) },
                tagger == nil ? nil : tagGraphs.map { $0.asArray(Float.self) },
                seqTotal)
    }

    static let mediaTiming = ProcessInfo.processInfo.environment["OMNI_MEDIA_TIMING"] == "1"

    // THE PER-IMAGE BACKBONE PASSES OF A CHUNK ARE BATCHED (2026-10-22 kernel review). They ran one
    // image per forward, ~7 ms each on Nano where the same tokens cost ~3 ms batched, because a
    // batched Nano backbone was "numerically unstable (intermittent cos~0.97)". That instability was
    // Nano's image sequences wrapped in rows read past the end of its embedding table, fixed
    // 2026-10-14 (roadmap.md): batched vectors are now exact under any regrouping, and differ from
    // the B=1 compiled path only at the rounding level the text path has always had (0.9999).
    // Measured: the image backbone 343 -> 266 ms per 46 images, retrieval eval and tags unchanged.

    /// Indices of a chunk's sequences grouped for one backbone forward each: sorted by length, and a
    /// group grows only while its padded size stays within 120% of its real tokens. Lone images keep
    /// the single-sequence path.
    static func backboneGroups(_ lengths: [Int]) -> [[Int]] {
        guard lengths.count > 1 else { return lengths.indices.map { [$0] } }
        let order = lengths.indices.sorted { lengths[$0] < lengths[$1] }
        var groups: [[Int]] = []
        var cur: [Int] = []
        var real = 0
        for i in order {
            let l = lengths[i]
            // Sorted ascending, so the newcomer is the group's longest.
            if !cur.isEmpty, l * (cur.count + 1) * 5 > (real + l) * 6 {
                groups.append(cur); cur = []; real = 0
            }
            cur.append(i); real += l
        }
        if !cur.isEmpty { groups.append(cur) }
        return groups
    }

    /// Single-sequence inject + forward + last-token pool (the original scalar path). With a
    /// `tagger`, the vision-token hidden rows are also scored against the label matrix in the
    /// same eval (the exact scalar analogue of the batched path's tag hook).
    private func injectAndPool(_ features: MLXArray, prefixIds: [Int], suffixIds: [Int],
                               tagger: OmniTagger? = nil, yieldPoint: GPUYieldPoint? = nil) -> (vec: [Float], tagScores: [Float]?, length: Int) {
        let n = features.dim(0)
        let feats = features.asType(.float32).reshaped([1, n, cfg.text.hiddenSize])
        let (inputsEmbeds, length, pStart) = backbone.mediaSequence(feats, start: cfg.visionStartTokenId, end: cfg.visionEndTokenId,
                                                                   prefixIds: prefixIds, suffixIds: suffixIds)
        let hidden = backbone.forward(inputsEmbeds: inputsEmbeds, length: length, pace: yieldPoint)
        guard let tagger else {
            return (backbone.pool(hidden, length: length), nil, length)
        }
        let pool = backbone.poolGraph(hidden, length: length)
        let score = tagger.scoreGraph(patches: hidden[0, pStart ..< (pStart + n)], pooled: pool)
        eval([pool, score])
        return (pool.asArray(Float.self), score.asArray(Float.self), length)
    }

    /// Embed a clip from sampled frames as a single temporal video embedding.
    /// Reuses the vision tower (grid_t > 1) and the same vision-wrapper injection;
    /// the placeholder token is overwritten, so the image and video paths are
    /// identical given the (temporal) features.
    public func encodeVideo(_ frames: [CGImage], prefixIds: [Int] = [], suffixIds: [Int] = []) -> [Float]? {
        encodeVideo(frames, prefixIds: prefixIds, suffixIds: suffixIds, tagger: nil).vec
    }

    /// Video clip embedding, optionally tag-scored (temporal vision patches through the same
    /// backbone rows the pool reads - the video analogue of the image tag hook).
    public func encodeVideo(_ frames: [CGImage], prefixIds: [Int] = [], suffixIds: [Int] = [],
                            tagger: OmniTagger?) -> (vec: [Float]?, tagScores: [Float]?) {
        let tP = Self.mediaTiming ? Date() : nil
        guard let (pixelValues, grid) = OmniVideoPreprocess.preprocess(frames) else { return (nil, nil) }
        if let tP { print(String(format: "[media] video-preprocess(%d frames) %.1fms", frames.count, -tP.timeIntervalSinceNow * 1000)) }
        let r = encode(pixelValues: pixelValues, gridTHW: grid, prefixIds: prefixIds, suffixIds: suffixIds, tagger: tagger)
        return (r.vec, r.tagScores)
    }

    /// Embed from already-preprocessed pixel values (used by the parity test).
    /// Sequence: [prefix] + [vision_start] + features + [vision_end], last-token pooled.
    public func encode(pixelValues: MLXArray, gridTHW: [(Int, Int, Int)], prefixIds: [Int] = [], suffixIds: [Int] = []) -> [Float] {
        encode(pixelValues: pixelValues, gridTHW: gridTHW, prefixIds: prefixIds, suffixIds: suffixIds, tagger: nil).vec
    }

    /// `yieldPoint`: a caller holding the GPU for indexing gives way between the layers (LayerPace) and
    /// between the tower and the backbone. A video segment is the longest forward there is.
    public func encode(pixelValues: MLXArray, gridTHW: [(Int, Int, Int)], prefixIds: [Int] = [], suffixIds: [Int] = [],
                       tagger: OmniTagger?, yieldPoint: GPUYieldPoint? = nil) -> (vec: [Float], tagScores: [Float]?) {
        let features = tower.forward(pixelValues, gridTHW: gridTHW, yieldPoint: yieldPoint)   // [N_merged, dim], evaluated
        yieldPoint?({})
        // image/video tokens are replaced by the vision features. Contiguous, so we build
        // inputs_embeds by concatenation rather than scatter. The suffix (e.g. Nano's end-of-text)
        // makes last-token pooling land on the same token the text path pools at.
        let r = injectAndPool(features, prefixIds: prefixIds, suffixIds: suffixIds, tagger: tagger, yieldPoint: yieldPoint)
        lastSequenceLength = r.length
        return (r.vec, r.tagScores)
    }
}
