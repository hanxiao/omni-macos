import Foundation

/// jina-decision-v1 as Omni ships it: an optional download, never fetched unless the user asks.
///
/// One build (Tools/decision/convert.py, docs/DECISION.md): the checkpoint's text model and marker
/// head, quantized, laid out to be mapped. Its release is separate from the app's, as the other
/// models' are, so an app update does not republish the weights.
public enum DecisionModelCatalog {
    public static let modelID = "jina-decision-v1"
    static let format = "omni-decision-1"
    public static let releaseTag = "decision-weights-v1"
    public static let repository = "hanxiao/omni-macos"
    public static let manifestFile = "omni-decision.json"
    /// Every file of the release, for the button that downloads it.
    public static let downloadBytes: Int64 = 16_119_404_119
    static let build = "jina-decision-v1-q4-mlx"

    public struct File: Decodable, Sendable { public let name: String; public let bytes: Int; public let sha256: String }

    public struct Manifest: Decodable, Sendable {
        public let format: String
        public let bytes: Int
        public let temperatures: [String: Double]
        public let files: [File]
        var shards: [File] { files.filter { $0.name.hasSuffix(".safetensors") }.sorted { $0.name < $1.name } }
    }

    /// Beside the other downloaded models, named as its release assets are.
    public static var installDir: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Omni/\(build)")
    }

    public static func manifest(at dir: URL) throws -> Manifest {
        let m = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: dir.resolvingSymlinksInPath().appendingPathComponent(manifestFile)))
        guard m.format == format, !m.shards.isEmpty else { throw OmniError.model("\(manifestFile) is not \(format)") }
        return m
    }

    /// Every file the manifest names, at its full size: a download cut short is not an install.
    public static func isInstalled(at dir: URL? = installDir) -> Bool {
        guard let dir, let m = try? manifest(at: dir) else { return false }
        let at = dir.resolvingSymlinksInPath()
        return m.files.allSatisfy { f in
            (try? FileManager.default.attributesOfItem(atPath: at.appendingPathComponent(f.name).path)[.size] as? Int) == f.bytes
        }
    }

    public static func assetURL(_ file: String) -> URL? {
        URL(string: "https://github.com/\(repository)/releases/download/\(releaseTag)/\(build)-\(file)")
    }
}

extension DecisionModelCatalog {
    /// 14.6 GB of weights and 1.5 to run them, beside some 3 GB of Omni: a 24 GB Mac would have 5 left
    /// for everything else (docs/DECISION.md, "Which Macs").
    public static let minimumMemoryGB = 32
    public static var runsHere: Bool { ProcessInfo.processInfo.physicalMemory >= UInt64(minimumMemoryGB) << 30 }
}
