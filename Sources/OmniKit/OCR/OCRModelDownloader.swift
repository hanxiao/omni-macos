import Foundation

/// The OCR model from its GitHub release (OCRModelCatalog). The file LIST is not known up front:
/// `omni-ocr.json` is fetched first and names the shards, so a build that is re-sharded later does not
/// need an app update.
public final class OCRModelDownloader: ReleaseDownloader, @unchecked Sendable {
    public func download(variant: OCRModelCatalog.Variant, to destination: URL,
                         onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        func get(_ file: String) async throws {
            try await fetch(file, from: [OCRModelCatalog.assetURL(variant: variant, file: file)], into: destination, complete: { $0 > 0 })
        }
        try expect(0, at: destination, onProgress: { _ in })
        try await get(OCRModelCatalog.manifestFile)
        let manifest = try OCRModelCatalog.readManifest(at: destination)
        try expect(manifest.bytes, missing: max(0, manifest.bytes - Self.there(manifest, in: destination)), at: destination, onProgress: onProgress)
        for file in manifest.files where file != OCRModelCatalog.manifestFile { try await get(file) }
    }

    private static func there(_ m: OCRModelCatalog.Manifest, in dir: URL) -> Int64 {
        m.files.filter { $0 != OCRModelCatalog.manifestFile }.reduce(0) { $0 + bytesThere($1, in: dir) }
    }

    /// What an earlier attempt left to go on from; 0 once the model is whole.
    public static func begun(_ variant: OCRModelCatalog.Variant) -> Int64 {
        guard let dir = OCRModelCatalog.installDir(for: variant), !OCRModelCatalog.isInstalled(variant),
              let m = try? OCRModelCatalog.readManifest(at: dir) else { return 0 }
        return there(m, in: dir)
    }

    /// Remove an installed variant. Deleting 4 GB is the user's call, so this is only ever
    /// reached from an explicit action.
    public static func remove(_ variant: OCRModelCatalog.Variant) throws {
        guard let dir = OCRModelCatalog.installDir(for: variant) else { return }
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}
