import Foundation

/// Downloads the current generation of an omni model (ModelGeneration.current) into a local
/// directory. Nothing downloads v5 any more: an install that has it keeps it until it upgrades, and one
/// that lost it downloads the current model like a new one.
///
/// The weights come from this repository's GitHub release: the Hugging Face checkpoint with its
/// retrieval adapter already merged and the backbone in bf16 (omni-verify exportmerged), which is
/// exactly what WeightStore builds at load, so the app loads them as stored. GitHub caps a release
/// asset at 2 GiB, so model.safetensors ships as byte parts named by a small manifest, joined as they
/// arrive and checked against its SHA-256. The Hugging Face files are the fallback when the release
/// cannot be reached at all.
public final class ModelDownloader: ReleaseDownloader, @unchecked Sendable {
    /// The folder a model lives in under Application Support/Omni. v5 was installed by size alone
    /// ("nano", "small") and those folders keep their names; a newer model is named in full, so an
    /// upgrade downloads beside the model it replaces and a failed download leaves that one whole.
    public static func installName(for model: EmbeddingModel) -> String {
        model.generation == .v5 ? model.variant.rawValue : model.name
    }

    /// Where a downloaded model is installed.
    public static func installDir(for model: EmbeddingModel) -> URL? {
        let fm = FileManager.default
        guard let appSup = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        return appSup.appendingPathComponent("Omni/\(installName(for: model))")
    }

    public static let repository = "hanxiao/omni-macos"
    public static let releaseTag = "embed-weights-\(ModelGeneration.current.rawValue)"

    /// Release assets are a flat namespace, so the size is folded into the asset name.
    static func releaseURL(_ variant: ModelVariant, _ name: String) -> URL? {
        URL(string: "https://github.com/\(repository)/releases/download/\(releaseTag)/\(variant.rawValue)-\(name)")
    }

    /// `<variant>-omni-model.json`: how model.safetensors was split, and what it must hash to.
    struct Manifest: Decodable {
        let parts: Int
        let partBytes: Int64
        let bytes: Int64
        let sha256: String
        static func read(_ dir: URL) throws -> Manifest {
            try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appendingPathComponent(ModelDownloader.manifestFile)))
        }
    }
    static let manifestFile = "omni-model.json"
    static let smallFiles = ["config.json", "tokenizer.json", "tokenizer_config.json"]
    static let weights = "model.safetensors"

    /// What an earlier attempt left of the weights to go on from; 0 once they are whole.
    public static func begun(_ variant: ModelVariant) -> Int64 {
        guard let dir = installDir(for: EmbeddingModel(variant, .current)), size(dir.appendingPathComponent(weights)) == nil else { return 0 }
        return bytesThere(weights, in: dir)
    }

    /// Download the current generation of `variant` into `dest`: the release when it can be
    /// reached, Hugging Face otherwise.
    public func download(variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try expect(0, at: dest, onProgress: { _ in })
        do {
            try await fetch(Self.manifestFile, from: [Self.releaseURL(variant, Self.manifestFile)], into: dest, attempts: 2, complete: { _ in false })
        } catch {
            if isCancelled { throw URLError(.cancelled) }
            // The release out of reach for a moment is no reason to drop what came from it: the bytes
            // of another copy of the file do not go on from these.
            let begun = (try? Manifest.read(dest)) != nil && Self.bytesThere(Self.weights, in: dest) > 0
            if !begun { return try await downloadFromHub(variant, to: dest, onProgress: onProgress) }
        }
        try await downloadRelease(variant, to: dest, onProgress: onProgress)
    }

    private func downloadRelease(_ variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        let manifest = try Manifest.read(dest)
        for file in Self.smallFiles {
            try await fetch(file, from: [Self.releaseURL(variant, file)], into: dest, complete: { $0 > 0 })
        }
        // What the bar measures is the weights: the rest is a second of it.
        try expect(manifest.bytes, missing: manifest.bytes - min(manifest.bytes, Self.bytesThere(Self.weights, in: dest)),
                   at: dest, onProgress: onProgress)
        try await fetch(Self.weights, from: (1 ... max(1, manifest.parts)).map { Self.releaseURL(variant, "\(Self.weights).part\($0)") },
                        partBytes: manifest.partBytes, bytes: manifest.bytes, into: dest, complete: { $0 == manifest.bytes }, check: { url in
            guard try Self.sha256(url) == manifest.sha256 else { throw OmniError.model("\(Self.weights) arrived damaged; try again") }
        })
    }

    /// The model's MLX repository on the Hugging Face Hub (EmbeddingModel.hubRepo), whose retrieval
    /// merge is already applied.
    private func downloadFromHub(_ variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        func url(_ file: String) -> URL? {
            URL(string: "https://huggingface.co/\(EmbeddingModel(variant, .current).hubRepo)/resolve/main/\(file)")
        }
        for file in Self.smallFiles { try await fetch(file, from: [url(file)], into: dest, complete: { $0 > 0 }) }
        // Its size to within a hundredth: nothing says it before the answer does.
        try expect(variant.downloadBytes, missing: variant.downloadBytes - min(variant.downloadBytes, Self.bytesThere(Self.weights, in: dest)),
                   at: dest, onProgress: onProgress)
        try await fetch(Self.weights, from: [url(Self.weights)], into: dest, complete: { $0 > 0 })
    }
}
