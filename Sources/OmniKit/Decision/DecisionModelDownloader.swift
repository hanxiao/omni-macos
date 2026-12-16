import CryptoKit
import Foundation

/// The decision model from its GitHub release (DecisionModelCatalog), every file checked against the
/// manifest's SHA-256 before it takes its place.
public final class DecisionModelDownloader: ReleaseDownloader, @unchecked Sendable {
    public func download(to destination: URL, onProgress: @escaping @Sendable (Progress) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        expect(0)
        // The manifest every time: shards of an older build must not pass for this one's.
        try await fetch(DecisionModelCatalog.manifestFile, from: DecisionModelCatalog.assetURL(DecisionModelCatalog.manifestFile),
                        into: destination, index: 0, count: 1, complete: { _ in false }, onProgress: { _ in })
        let manifest = try DecisionModelCatalog.manifest(at: destination)
        let missing = manifest.files.reduce(0) { sum, f in
            let there = (try? fm.attributesOfItem(atPath: destination.appendingPathComponent(f.name).path)[.size] as? Int) == f.bytes
            return sum + (there ? 0 : f.bytes)
        }
        if let free = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < Int64(missing) + 1_000_000_000 {
            throw OmniError.model(String(format: "needs %.0f GB free on this disk", Double(missing) / 1e9 + 1))
        }
        expect(Int64(manifest.bytes))
        for (index, file) in manifest.files.enumerated() {
            if isCancelled { throw URLError(.cancelled) }
            try await fetch(file.name, from: DecisionModelCatalog.assetURL(file.name), into: destination,
                            index: index, count: manifest.files.count, complete: { $0 == file.bytes },
                            check: { url in
                                guard try Self.sha256(url) == file.sha256 else { throw OmniError.model("\(file.name) arrived damaged; try again") }
                            }, onProgress: onProgress)
        }
    }

    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 8 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
