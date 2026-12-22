import Foundation
import MLX
import OmniKit

/// omni-verify mediaparity <modelDir> <fixtureDir>
///
/// The towers of a new checkpoint against its own reference. `<fixtureDir>` holds what
/// Tools/gen_torch_fixtures.py wrote from the official PyTorch model: `image.safetensors`,
/// `video.safetensors` and `audio.safetensors`, each the exact tower input (pixel values or mel
/// features), the full token sequence the reference ran and its embedding. The engine is given
/// the same input and the same tokens either side of the media (the "Document: " prefix and the
/// text end token the app appends), so what is compared is the weights and the port, nothing
/// else. Image and video run the shipped fp16 tower; audio its stored dtype.
func mediaParityRun(_ modelDir: URL, _ fixtures: URL) throws -> Int32 {
    let cfg = try OmniConfig(modelDir: modelDir)
    let weights = try WeightStore(modelDir: modelDir, loraScale: cfg.loraScale, keepVision: true, keepAudio: true)
    func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0 ..< min(a.count, b.count) { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        return dot / max((na * nb).squareRoot(), 1e-12)
    }
    /// The ids before the first and after the last token that is part of the media run.
    func split(_ ids: [Int], media: Set<Int>) -> (prefix: [Int], suffix: [Int]) {
        guard let first = ids.firstIndex(where: media.contains), let last = ids.lastIndex(where: media.contains) else { return (ids, []) }
        return (Array(ids[..<first]), Array(ids[(last + 1)...]))
    }
    var worst: Float = 1
    var ran = 0
    let visionRun = Set([cfg.imageTokenId, cfg.videoTokenId] + [cfg.visionStartTokenId, cfg.visionEndTokenId].compactMap { $0 })
    if let image = OmniImageEncoder(weights: weights, config: cfg) {
        for name in ["image", "video"] {
            let url = fixtures.appendingPathComponent("\(name).safetensors")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let a = try loadArrays(url: url)
            let g = a["grid_thw"]!.asArray(Int32.self)
            let ids = a["input_ids"]!.reshaped([-1]).asArray(Int32.self).map(Int.init)
            let (prefix, suffix) = split(ids, media: visionRun)
            let grid = [(Int(g[0]), Int(g[1]), Int(g[2]))]
            let ref = a["embedding"]!.reshaped([-1]).asArray(Float.self)
            let out = image.encode(pixelValues: a["pixel_values"]!, gridTHW: grid, prefixIds: prefix, suffixIds: suffix)
            // The fp32 arm (the tower's non-finite fallback) is the port itself; the fp16 one is what
            // ships, held to fp32 as VisionEncoderTests holds it.
            OmniVisionTower.fp32ForTesting = true
            let out32 = image.encode(pixelValues: a["pixel_values"]!, gridTHW: grid, prefixIds: prefix, suffixIds: suffix)
            OmniVisionTower.fp32ForTesting = false
            let c = cosine(out, ref), c32 = cosine(out32, ref), c1632 = cosine(out, out32)
            print(String(format: "%@  fp16 %.5f  fp32 %.5f  fp16 vs fp32 %.5f  tokens %d  prefix %@ suffix %@",
                         name, c, c32, c1632, ids.count, "\(prefix)", "\(suffix)"))
            worst = min(worst, c32); ran += 1
        }
    }
    let audioURL = fixtures.appendingPathComponent("audio.safetensors")
    if FileManager.default.fileExists(atPath: audioURL.path), let audio = OmniAudioEncoder(weights: weights, config: cfg) {
        let a = try loadArrays(url: audioURL)
        let ids = a["input_ids"]!.reshaped([-1]).asArray(Int32.self).map(Int.init)
        let (prefix, suffix) = split(ids, media: [cfg.audioTokenId, cfg.audioStartTokenId, cfg.audioEndTokenId])
        let lens = a["feature_lens"]!.asArray(Int32.self).map(Int.init)
        let out = audio.encode(inputFeatures: a["input_features"]!, featureLens: lens, prefixIds: prefix, suffixIds: suffix)
        let c = cosine(out, a["embedding"]!.reshaped([-1]).asArray(Float.self))
        print(String(format: "audio  cos %.5f  tokens %d  prefix %@ suffix %@", c, ids.count, "\(prefix)", "\(suffix)"))
        worst = min(worst, c); ran += 1
    }
    print(String(format: "mediaparity: %d fixtures, worst cosine %.5f (fp32 towers)", ran, worst))
    return ran > 0 && worst >= 0.999 ? 0 : 1
}
