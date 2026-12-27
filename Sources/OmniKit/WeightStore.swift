import Foundation
import MLX

/// Loads jina-embeddings-v5-omni weights and merges the retrieval LoRA adapter at load time,
/// mirroring `utils.JinaMultiTaskModel` + `sanitize`. The weights the app downloads are this merge
/// already applied (omni-verify exportmerged), and load as stored:
///   - retrieval LoRA merged in place in fp32: W += (alpha/r) * (B @ A)
///   - `language_model.*` then stored in bf16 by default (only the LoRA targets take the fp32
///     round-trip); OMNI_BACKBONE_DTYPE picks fp16 or fp32, and OMNI_BACKBONE_BF16=0 keeps it
///     fp32 as the reference does
///   - vision/merger stored in fp16, the dtype that tower computes in; audio kept in its stored
///     dtype (either tower dropped when `keepVision` / `keepAudio` is false)
public struct WeightStore {
    public private(set) var weights: [String: MLXArray]
    /// The token table, which is not among `weights` when it is read out of the file (TokenTable).
    public let tokens: TokenTable?

    public subscript(_ key: String) -> MLXArray { weights[key]! }
    public func has(_ key: String) -> Bool { weights[key] != nil }

    /// - Parameters:
    ///   - modelDir: directory with model.safetensors and adapters/retrieval/adapter_model.safetensors
    ///   - loraScale: alpha / r (retrieval = 1.0)
    ///   - keepVision: also keep vision_tower.* / merger.* (image path)
    ///   - keepAudio: also keep audio_tower.* / audio_projector.* (audio path)
    ///   - mapsTokens: false keeps the token table among `weights`, for a tool that wants every tensor
    public init(modelDir: URL, loraScale: Float = 1.0, keepVision: Bool = true, keepAudio: Bool = true, mapsTokens: Bool = true) throws {
        // The release weights (ModelDownloader) are this same merge, written once; their metadata
        // says so, and an adapter left beside them from an older download must not merge twice.
        // Bound once, not kept as a second dictionary: a converted tensor's source must be free to
        // go when its replacement is evaluated, or every converted tower sits in memory twice at load.
        var w: [String: MLXArray]
        let meta: [String: String]
        let file = modelDir.appendingPathComponent("model.safetensors")
        (w, meta) = try loadArraysAndMetadata(url: file)
        // The part that hears, once it has been fetched (ModelParts); a model from elsewhere has it in the one file.
        let hearing = modelDir.appendingPathComponent(ModelParts.audio)
        if keepAudio, FileManager.default.fileExists(atPath: hearing.path) { w.merge(try loadArrays(url: hearing)) { mine, _ in mine } }
        let alreadyMerged = meta["omni"] == "retrieval-lora-merged"

        // Drop modalities we do not run.
        for key in Array(w.keys) {
            if key.contains("position_ids")
                || (!keepAudio && (key.hasPrefix("audio_tower.") || key.hasPrefix("audio_projector.")))
                || (!keepVision && (key.hasPrefix("vision_tower.") || key.hasPrefix("merger.")))
            {
                w.removeValue(forKey: key)
            }
        }

        // Storage precision for the backbone. bf16 by default. fp16 exists to price the Neural
        // Engine, which is fp16-only: with bf16 weights an fp16 activation promotes the matmul
        // back to fp32, so a compute-dtype flag ALONE does not measure fp16 arithmetic.
        let backboneDType: DType = {
            switch ProcessInfo.processInfo.environment["OMNI_BACKBONE_DTYPE"]?.lowercased() {
            case "fp32", "float32": return .float32
            case "fp16", "float16": return .float16
            case "bf16", "bfloat16": return .bfloat16
            default:
                return ProcessInfo.processInfo.environment["OMNI_BACKBONE_BF16"] != "0"
                    ? .bfloat16 : .float32
            }
        }()
        let bf16Backbone = backboneDType != .float32

        // Load the retrieval LoRA adapter and compute which backbone weights it modifies, so the
        // fp32 round-trip is paid only where it matters.
        let adapterURL = modelDir
            .appendingPathComponent("adapters/retrieval/adapter_model.safetensors")
        let adapter = !alreadyMerged && FileManager.default.fileExists(atPath: adapterURL.path)
            ? try loadArrays(url: adapterURL) : [:]
        var loraTargets = Set<String>()
        for key in adapter.keys where key.contains("lora_A") {
            loraTargets.insert(key
                .replacingOccurrences(of: "base_model.model.", with: "")
                .replacingOccurrences(of: ".lora_A.weight", with: ".weight"))
        }

        // Upcast to fp32 for the merge (reference sanitize() upcasts the whole backbone). In the
        // default bf16 path we only need fp32 on the LoRA-target linears - every other weight is
        // bf16->fp32->bf16, which is the identity, so upcasting the whole backbone (incl. the large
        // embed_tokens) is pure transient memory + time. The exact path (OMNI_BACKBONE_BF16=0, used
        // by the fp32 parity fixtures) still upcasts everything so the result stays fp32.
        for key in Array(w.keys) where key.hasPrefix("language_model.") {
            let needsFP32 = !bf16Backbone || loraTargets.contains(key)
            if needsFP32 && w[key]!.dtype != .float32 {
                w[key] = w[key]!.asType(.float32)
            }
        }

        // Merge the retrieval LoRA adapter into the backbone (in fp32).
        for (key, aArr) in adapter where key.contains("lora_A") {
            let baseKey = key
                .replacingOccurrences(of: "base_model.model.", with: "")
                .replacingOccurrences(of: ".lora_A.weight", with: ".weight")
            let bKey = key.replacingOccurrences(of: "lora_A", with: "lora_B")
            guard let bArr = adapter[bKey], let base = w[baseKey] else { continue }
            let a = aArr.asType(.float32)        // [r, in]
            let b = bArr.asType(.float32)         // [out, r]
            let delta = matmul(b, a)              // [out, in]
            w[baseKey] = base + (loraScale * delta)
        }

        // Cast the fp32-merged weights back to bf16. In the default path only the LoRA targets were
        // upcast, so only they need casting back; non-target weights are already bf16. The result is
        // byte-identical to upcasting + casting the whole backbone, at a fraction of the load memory.
        if bf16Backbone {
            // Cast the whole backbone to the target. For bf16 this touches only the LoRA targets
            // (everything else is already bf16, so the guard makes it a no-op) and is exactly the
            // previous behaviour; for fp16 it also narrows the bf16 weights that were never
            // upcast, which is what makes the matmul actually run in fp16.
            for key in Array(w.keys) where key.hasPrefix("language_model.") {
                if w[key]!.dtype != backboneDType { w[key] = w[key]!.asType(backboneDType) }
            }
        }

        // The vision tower and merger compute in fp16 (OmniVisionTower): store them that way, so no
        // converted copy sits beside the stored bf16 (or Nano's fp32 merger).
        for key in Array(w.keys) where key.hasPrefix("vision_tower.") || key.hasPrefix("merger.") {
            let a = w[key]!
            if a.dtype == .bfloat16 || a.dtype == .float32 { w[key] = a.asType(.float16) }
        }

        // Force-evaluate EVERY loaded tensor before any forward runs, the upstream norm (mlx-lm
        // loads with lazy=False; mlx-swift-lm ends loadWeights with eval(model)). This is NOT a fix
        // for the cold-launch media NaN (see OmniEngine.loadValidated): reading every tensor off
        // disk before any GPU work exists was measured and still produced a broken process.
        // What is stored in the type it is computed in stays in the file (ModelFile), which is every tensor of
        // the weights the app downloads: tensors are read as they are evaluated, so one replaced before that is
        // never read.
        let inFiles = alreadyMerged ? [file, hearing].compactMap(ModelFile.init) : []
        let mapped = mapsTokens ? inFiles.first.flatMap { TokenTable($0) } : nil
        if mapped != nil { w.removeValue(forKey: TokenTable.key) }
        for f in inFiles {
            for (key, a) in w where f.tensors[key] != nil { if let there = f.array(key, a.dtype) { w[key] = there } }
            // Not the audio tower, most of Nano and needed by a recording alone.
            f.willNeed { w[$0] != nil && !ModelParts.hears($0) || $0 == TokenTable.key }
        }
        eval(Array(w.values))
        self.weights = w
        self.tokens = mapped ?? w[TokenTable.key].map { TokenTable($0) }
    }

    /// Build from an already-merged, already-evaluated weight dictionary: no disk read, no LoRA
    /// merge, no eval. Used by OmniEngine.setTowers to drop a tower in-place by filtering the live
    /// dict (the surviving arrays are the exact same evaluated MLXArray instances). (F11)
    public init(rawWeights: [String: MLXArray], tokens: TokenTable? = nil) { self.weights = rawWeights; self.tokens = tokens }
}
