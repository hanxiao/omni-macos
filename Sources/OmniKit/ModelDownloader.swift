import Foundation

/// Downloads the current generation of an omni model (ModelGeneration.current) into a local
/// directory. Nothing downloads v5 any more: an install that has it keeps it until it upgrades, and one
/// that lost it downloads the current model like a new one.
///
/// The weights come from this repository's GitHub release: the Hugging Face checkpoint with its
/// retrieval adapter already merged and the backbone in bf16 (omni-verify exportmerged), which is
/// exactly what WeightStore builds at load, so the app loads them as stored. They travel packed (ModelPack), in two parts
/// (ModelParts): what every search needs, and what hears, which is fetched when there is something to listen to. A new
/// install's download was 1.9 GB and is 0.4 (Small 3.1 and 1.3). The Hugging Face files, one part and not packed, are the
/// fallback when the release cannot be reached at all.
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
    public static let releaseTag = "embed-weights-\(ModelGeneration.current.rawValue)-packed"
    /// A test's, or a release that is not out yet (OMNI_WEIGHTS_URL).
    nonisolated(unsafe) static var releaseBase = ProcessInfo.processInfo.environment["OMNI_WEIGHTS_URL"]
        ?? "https://github.com/\(repository)/releases/download/\(releaseTag)"

    /// Release assets are a flat namespace, so the size is folded into the asset name.
    static func releaseURL(_ variant: ModelVariant, _ name: String) -> URL? {
        URL(string: "\(releaseBase)/\(variant.rawValue)-\(name)")
    }

    /// `<variant>-omni-model.json`: the packs of this size, and how long each is.
    struct Manifest: Codable {
        var packs: [String: Int64]
        static func read(_ dir: URL) throws -> Manifest {
            try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.appendingPathComponent(ModelDownloader.manifestFile)))
        }
    }
    static let manifestFile = "omni-model.json"
    static let smallFiles = ["config.json", "tokenizer_config.json"]
    static let tokenizer = "tokenizer.json", weights = ModelParts.model
    static func pack(_ file: String) -> String { file + ".pack" }

    /// What an earlier attempt left of the weights to go on from; 0 once they are whole.
    public static func begun(_ variant: ModelVariant) -> Int64 {
        installDir(for: EmbeddingModel(variant, .current)).map { begun(weights, in: $0) } ?? 0
    }
    /// The same of the part that hears, in the folder of the model that is loaded.
    public static func begunAudio(in dir: URL) -> Int64 { begun(ModelParts.audio, in: dir) }
    public static func hasAudio(in dir: URL) -> Bool { size(dir.appendingPathComponent(ModelParts.audio)) != nil }
    private static func begun(_ file: String, in dir: URL) -> Int64 {
        size(dir.appendingPathComponent(file)) == nil ? bytesThere(pack(file), in: dir) : 0
    }

    /// Download the current generation of `variant` into `dest`, without the part that hears: the release when it can be
    /// reached, Hugging Face otherwise, whose one file has both.
    public func download(variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        do { try await fetchManifest(variant, to: dest) } catch {
            if isCancelled { throw URLError(.cancelled) }
            // The release out of reach for a moment is no reason to drop what came from it: the bytes
            // of another copy of the file do not go on from these.
            let begun = (try? Manifest.read(dest)) != nil && Self.bytesThere(Self.pack(Self.weights), in: dest) > 0
            if !begun { return try await downloadFromHub(variant, to: dest, onProgress: onProgress) }
        }
        for file in Self.smallFiles {
            try await fetch(file, from: [Self.releaseURL(variant, file)], into: dest, complete: { $0 > 0 })
        }
        try await fetchPacked([Self.tokenizer, Self.weights], variant, to: dest, onProgress: onProgress)
        // An older build's download of the same weights, given up half way.
        try? FileManager.default.removeItem(at: dest.appendingPathComponent(Self.weights + ".partial"))
    }

    /// The part that hears, beside a model that came without it.
    public func downloadAudio(variant: ModelVariant, to dir: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try await fetchManifest(variant, to: dir)
        try await fetchPacked([ModelParts.audio], variant, to: dir, onProgress: onProgress)
    }

    private func fetchManifest(_ variant: ModelVariant, to dest: URL) async throws {
        try expect(0, at: dest, onProgress: { _ in })
        // Four tries, six seconds: the other source is four times the download.
        try await fetch(Self.manifestFile, from: [Self.releaseURL(variant, Self.manifestFile)], into: dest, attempts: 4, complete: { _ in false })
    }

    /// Each fetched, opened and checked, and its pack deleted. The bar is of what is fetched: opening one takes a second or two.
    private func fetchPacked(_ files: [String], _ variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        let packs = try Manifest.read(dest).packs
        let wanted = try files.filter { Self.size(dest.appendingPathComponent($0)) == nil }.map { f -> (file: String, bytes: Int64) in
            guard let n = packs[f] else { throw OmniError.model("the release has no \(f)") }
            return (f, n)
        }
        let total = wanted.reduce(0) { $0 + $1.bytes }
        let there = wanted.reduce(0) { $0 + min($1.bytes, Self.bytesThere(Self.pack($1.file), in: dest)) }
        // On the disk they are half as long again, beside their packs.
        try expect(total, missing: total - there + total * 8 / 5, at: dest, onProgress: onProgress)
        for (file, bytes) in wanted {
            let pack = Self.pack(file)
            try await fetch(pack, from: [Self.releaseURL(variant, pack)], bytes: bytes, into: dest, complete: { $0 == bytes })
            let from = dest.appendingPathComponent(pack), to = dest.appendingPathComponent(file)
            defer { try? FileManager.default.removeItem(at: from) }   // damaged, it is no use to the next attempt either
            try await Task.detached(priority: .userInitiated) { try ModelPack.unpack(from, to: to) }.value
        }
    }

    /// The model's MLX repository on the Hugging Face Hub (EmbeddingModel.hubRepo), whose retrieval
    /// merge is already applied.
    private func downloadFromHub(_ variant: ModelVariant, to dest: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        func url(_ file: String) -> URL? {
            URL(string: "https://huggingface.co/\(EmbeddingModel(variant, .current).hubRepo)/resolve/main/\(file)")
        }
        for file in Self.smallFiles + [Self.tokenizer] { try await fetch(file, from: [url(file)], into: dest, complete: { $0 > 0 }) }
        // Its size to within a hundredth: nothing says it before the answer does.
        let whole: Int64 = variant == .small ? 3_120_000_000 : 1_900_000_000
        try expect(whole, missing: whole - min(whole, Self.bytesThere(Self.weights, in: dest)),
                   at: dest, onProgress: onProgress)
        try await fetch(Self.weights, from: [url(Self.weights)], into: dest, complete: { $0 > 0 })
    }
}
