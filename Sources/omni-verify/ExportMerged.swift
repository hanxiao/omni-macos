import Foundation
import MLX
import OmniKit

/// omni-verify exportmerged <modelDir> <outDir> [jina-embeddings-<generation>-omni-<size>]
///
/// Writes the weights exactly as WeightStore holds them after load (retrieval LoRA merged, backbone
/// bf16) as one model.safetensors with the runtime's config and tokenizer, then reloads that
/// directory through WeightStore and checks every tensor is bit-identical to the merge it came from.
/// A directory without adapters/ loads as-is, so the app reads the result with no merge at all.
/// The name, when given, is written into config.json as `omni_model` and into the weights' metadata:
/// what EmbeddingModel.read reports for the folder, whatever Hugging Face's own config calls it.
func exportMergedRun(_ src: URL, _ out: URL, name: String? = nil) throws -> Int32 {
    if let name, EmbeddingModel(name: name) == nil { print("unknown model name \(name)"); return 2 }
    let cfg = try OmniConfig(modelDir: src)
    let merged = try WeightStore(modelDir: src, loraScale: cfg.loraScale, keepVision: true, keepAudio: true, mapsTokens: false)
    let fm = FileManager.default
    try fm.createDirectory(at: out, withIntermediateDirectories: true)
    let target = out.appendingPathComponent("model.safetensors")
    try? fm.removeItem(at: target)
    var metadata = ["format": "mlx", "omni": "retrieval-lora-merged"]
    if let name { metadata["omni_model"] = name }
    try save(arrays: merged.weights, metadata: metadata, url: target)
    for f in ["config.json", "tokenizer.json", "tokenizer_config.json"] {
        let dst = out.appendingPathComponent(f)
        try? fm.removeItem(at: dst)
        try fm.copyItem(at: src.appendingPathComponent(f).resolvingSymlinksInPath(), to: dst)   // HF snapshots are symlinks
    }
    if let name {
        let url = out.appendingPathComponent("config.json")
        guard var root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            print("config.json is not an object"); return 1
        }
        root["omni_model"] = name
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        guard EmbeddingModel.read(modelDir: out)?.name == name else { print("config.json does not read back as \(name)"); return 1 }
    }
    let reloaded = try WeightStore(modelDir: out, loraScale: cfg.loraScale, keepVision: true, keepAudio: true, mapsTokens: false)
    var bad = 0
    for (k, a) in merged.weights {
        guard let b = reloaded.weights[k] else { print("missing \(k)"); bad += 1; continue }
        if a.dtype != b.dtype || a.shape != b.shape || !arrayEqual(a, b).item(Bool.self) {
            print("differs \(k) \(a.dtype) \(b.dtype) \(a.shape) \(b.shape)"); bad += 1
        }
    }
    if reloaded.weights.count != merged.weights.count { print("key count \(reloaded.weights.count) vs \(merged.weights.count)"); bad += 1 }
    let bytes = (try? fm.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? 0
    print("exportmerged: \(merged.weights.count) tensors, \(bytes) bytes, \(bad == 0 ? "bit-identical on reload" : "\(bad) MISMATCHES")")
    return bad == 0 ? 0 : 1
}

func packModelRun(_ model: URL, _ size: String, _ out: URL) throws -> Int32 {
    let fm = FileManager.default, work = out.appendingPathComponent("work-\(size)", isDirectory: true)
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: work) }
    try ModelParts.split(model.appendingPathComponent(ModelParts.model), into: work)
    try fm.copyItem(at: model.appendingPathComponent("tokenizer.json"), to: work.appendingPathComponent("tokenizer.json"))
    var packs: [String: Int64] = [:]
    for (f, lanes) in [(ModelParts.model, 2), (ModelParts.audio, 2), ("tokenizer.json", 1)] {
        let from = work.appendingPathComponent(f), pack = out.appendingPathComponent("\(size)-\(f).pack"), t = Date()
        try ModelPack.pack(from, to: pack, lanes: lanes)
        let packed = -t.timeIntervalSinceNow, t1 = Date(), back = work.appendingPathComponent(f + ".back")
        try ModelPack.unpack(pack, to: back)
        guard fm.contentsEqual(atPath: from.path, andPath: back.path) else { print("\(f) does not come back as it was"); return 1 }
        func mb(_ u: URL) -> Double { Double((try? fm.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0) / 1e6 }
        packs[f] = try fm.attributesOfItem(atPath: pack.path)[.size] as? Int64
        print(String(format: "%@: %.0f MB -> %.0f MB, packed in %.0f s, opened in %.1f s", f, mb(from), mb(pack), packed, -t1.timeIntervalSinceNow))
    }
    try JSONEncoder().encode(["packs": packs]).write(to: out.appendingPathComponent("\(size)-omni-model.json"))
    for f in ["config.json", "tokenizer_config.json"] {
        let to = out.appendingPathComponent("\(size)-\(f)")
        try? fm.removeItem(at: to)
        try fm.copyItem(at: model.appendingPathComponent(f), to: to)
        if f == "config.json" { try? fm.copyItem(at: to, to: work.appendingPathComponent(f)) }
    }
    // The two files are the one: every tensor, type and shape, as the app loads them.
    let one = try WeightStore(modelDir: model, mapsTokens: false), two = try WeightStore(modelDir: work, mapsTokens: false)
    let bad = one.weights.filter { k, a in two.weights[k].map { $0.dtype != a.dtype || $0.shape != a.shape || !arrayEqual($0, a).item(Bool.self) } ?? true }
    print("packmodel \(size): \(one.weights.count) tensors, \(bad.isEmpty && one.weights.count == two.weights.count ? "the same" : "\(bad.count) DIFFERENT")")
    return bad.isEmpty && one.weights.count == two.weights.count ? 0 : 1
}

/// omni-verify fetchmodel <nano|small|ocr|decision> <outDir> [stop after MB]: the app's own download
/// into a scratch directory. Stopped part-way (as Cancel does, or by a kill) and run again, it goes on.
func fetchModelRun(_ what: String, _ out: URL, stopAfterMB: Int64?) async throws -> Int32 {
    let t0 = Date()
    let first = Locked<Int64?>(nil)
    func note(_ d: ReleaseDownloader) -> @Sendable (ReleaseDownloader.Progress) -> Void {
        { [weak d] p in
            if first.set(p.received) { print("from \(p.received / 1_000_000) of \(p.total / 1_000_000) MB\(p.waiting ? ", waiting" : "")") }
            if let stopAfterMB, p.received >= stopAfterMB * 1_000_000 { d?.cancel() }
        }
    }
    do {
        switch what {
        case "ocr":
            let d = OCRModelDownloader()
            try await d.download(variant: .balanced, to: out, onProgress: note(d))
        case "decision":
            let d = DecisionModelDownloader()
            try await d.download(to: out, onProgress: note(d))
        default:
            guard let v = ModelVariant(rawValue: what) else { print("unknown model \(what)"); return 2 }
            let d = ModelDownloader()
            try await d.download(variant: v, to: out, onProgress: note(d))
        }
    } catch let e as URLError where e.code == .cancelled {
        print(String(format: "fetchmodel: %@ stopped after %.1f s", what, Date().timeIntervalSince(t0))); return 0
    }
    print(String(format: "fetchmodel: %@ done in %.1f s", what, Date().timeIntervalSince(t0)))
    return 0
}

/// A value set once.
private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ v: T) { value = v }
    func set(_ v: Int64) -> Bool where T == Int64? { lock.withLock { if value != nil { return false }; value = v; return true } }
}
