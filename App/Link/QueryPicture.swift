import CryptoKit
import Foundation
import ImageIO
import OmniKit
import UniformTypeIdentifiers

/// The picture a search was made with, for linked Macs that embed it themselves (FileQueryRoute): at the
/// size the indexer reads pictures, re-encoded, so nothing of the file but its pixels goes. Made once, off
/// the main actor, by the first linked Mac that needs it.
final class QueryPicture: @unchecked Sendable {
    private let lock = NSLock()
    private let load: @Sendable () -> CGImage?
    private var made: (bytes: Data, digest: String)??

    init(_ url: URL) {
        load = {
            // A shot is a frame of the screen video until something asks for it as a file.
            let file = ResultPath.isShot(url.path) ? ShotActions.file(url.path) ?? url : url
            return FileExtractor.loadImage(file)
        }
    }

    func encoded() -> (bytes: Data, digest: String)? {
        lock.withLock {
            if let made { return made }
            let out = load().flatMap(Self.encode).map { ($0, Self.digest($0)) }
            made = .some(out)
            return out
        }
    }

    /// JPEG at 95%; PNG where there is transparency, which JPEG would paint over.
    private static func encode(_ cg: CGImage) -> Data? {
        if [.none, .noneSkipFirst, .noneSkipLast].contains(cg.alphaInfo) { return LinkResponder.jpeg(cg, quality: 0.95) }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    static func digest(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// A linked Mac's bytes as a picture, no larger than the indexer reads one: what it says of its size
    /// is not taken on trust.
    static func decode(_ d: Data) -> CGImage? {
        guard !d.isEmpty, let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1568,
        ] as CFDictionary)
    }
}
