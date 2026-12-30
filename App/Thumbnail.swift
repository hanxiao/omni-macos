import SwiftUI
import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers
import ImageIO
import OmniKit
import OmniLink

extension NSWorkspace {
    /// Open a file without blocking the caller. The plain `open(URL)` is the deprecated SYNCHRONOUS
    /// variant (LaunchServices IPC on the main thread); the configuration form returns immediately.
    func openAsync(_ url: URL) { open(url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil) }
    /// Reveal a file in Finder off the main actor (there is no async API; the sync call does
    /// LaunchServices/Finder IPC that can stutter on a cold LS database or a slow volume).
    func revealAsync(_ url: URL) { Task.detached { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
}

/// In-memory thumbnail cache keyed by path + pixel size, plus a small file-type icon cache.
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()
    private let icons = NSCache<NSString, NSImage>()
    init() {
        cache.countLimit = 1024
        // Byte cap on top of the count cap: 1024 grid-size content thumbnails (~256KB each at 128pt@2x)
        // is ~256MB - fine on a big Mac, a real bite out of an 8GB one. NSCache also evicts under
        // system memory pressure, but the explicit cost limit keeps the steady-state bounded.
        cache.totalCostLimit = ProcessInfo.processInfo.physicalMemory < 16_000_000_000
            ? 96_000_000 : 256_000_000
        icons.countLimit = 256
    }
    func image(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func store(_ image: NSImage, _ key: String, cost: Int = 0) {
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// The system fallback icon for a file, cached by extension so all files of a type share one
    /// `NSWorkspace.icon(forFile:)` (a synchronous Launch Services call) instead of re-fetching it on
    /// every view-body eval while the QuickLook thumbnail is still loading.
    func fallbackIcon(for path: String) -> NSImage {
        let ext = (path as NSString).pathExtension.lowercased()
        let key = (ext.isEmpty ? "\u{1}none" : ext) as NSString
        if let cached = icons.object(forKey: key) { return cached }
        // From the TYPE, not the path. The cache is keyed by extension, so asking about a specific
        // file would let the first one seen decide the icon for every file of that type - and a
        // Photos row's path does not exist on disk at all, so it would answer with the generic
        // blank document and poison the entry for real files of the same kind.
        let img = UTType(filenameExtension: ext).map { NSWorkspace.shared.icon(for: $0) }
            ?? NSWorkspace.shared.icon(for: .item)
        icons.setObject(img, forKey: key)
        return img
    }
}

/// Finder-style thumbnail for any file via QuickLook, falling back to the system
/// file icon while loading or when no thumbnail is available.
struct Thumbnail: View {
    let path: String
    var side: CGFloat = 44
    var corner: CGFloat = 6
    @State private var image: NSImage?

    /// A list row's tile: the size Finder's list view draws a file's icon at.
    static let rowSide: CGFloat = 24

    /// AT ROW SIZE A DOCUMENT IS ITS ICON, as in Finder's list view: QuickLook's icon mode, the
    /// page with its border, drawn whole. Its plain thumbnail is a white page (a square of white
    /// with the text at the top, for a note) that the filled tile cropped to a band: on a white
    /// row, a 2-3 px grey sliver (review 2026-11-01). Pictures and videos keep the filled tile.
    private var asIcon: Bool { side <= Self.rowSide && !Self.isPicture(path) }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: asIcon ? .fit : .fill)
            } else {
                Image(nsImage: ThumbnailCache.shared.fallbackIcon(for: path))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(side * 0.12)
            }
        }
        .frame(width: side, height: side)
        // NO WELL AND NO BORDER. There used to be a translucent card behind every thumbnail with a
        // faint stroke around it, which put a second background behind file icons that already have
        // a shape of their own - Finder draws neither, in list view or in icon view, and a page of
        // them read as a grid of boxes. The clip stays: a photo still gets the rounded corners.
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .task(id: "\(path)@\(Int(side))") { await load() }
    }

    /// Drawn as a picture at every size: what the image decoder reads, a Photos asset, a video.
    nonisolated static func isPicture(_ path: String) -> Bool {
        if PhotoLibrary.Ref(path) != nil { return true }
        let ext = (path as NSString).pathExtension.lowercased()
        return imageExts.contains(ext) || (UTType(filenameExtension: ext)?.conforms(to: .movie) ?? false)
    }

    private func load() async {
        let icon = asIcon
        // A PLAIN-TEXT FILE AT ROW SIZE IS ITS TYPE'S ICON, which is what Finder's list view draws
        // for one: the page with ruled lines. QuickLook's icon mode drew its preview, a blank page
        // with a tiny type label, faint at 1x (darkest pixel 220 of 255); compared on one screen
        // with Finder's list, 2026-11-03. Notes, code and logs; documents keep their previews.
        if icon, FileExtractor.textExtensions.contains((path as NSString).pathExtension.lowercased()) {
            image = ThumbnailCache.shared.fallbackIcon(for: path)
            return
        }
        let key = "\(path)@\(Int(side))\(icon ? "i" : "")"
        if let cached = ThumbnailCache.shared.image(key) { image = cached; return }
        // This view is reused for a new path on scroll (the cell is the same struct, `path` changes);
        // drop the prior file's thumbnail so a cache miss shows the fallback icon, not a stale image.
        if image != nil { image = nil }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let maxPixel = Swift.max(32, Int((side * scale).rounded()))
        // A linked Mac's file is not here: that Mac renders the thumbnail from its own copy, the
        // same way it would for its own window, and sends the picture. Not a document's at row size:
        // what comes back is its page (a JPEG, a white square for a note) where a local row draws
        // the icon, so the row keeps the type's icon, as Finder does for a file it cannot preview.
        let cg: CGImage?
        if RemotePath.isRemote(path) {
            guard !icon else { return }
            cg = await RemoteFiles.shared.thumbnail(path, maxPixel: maxPixel)
        } else {
            cg = await Self.render(path: path, maxPixel: maxPixel, side: side, scale: scale, icon: icon)
        }
        guard let cg, !Task.isCancelled else { return }
        let img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale,
                                                    height: CGFloat(cg.height) / scale))
        ThumbnailCache.shared.store(img, key, cost: cg.bytesPerRow * cg.height)
        image = img
    }

    /// The thumbnail of a file on this Mac (or a Photos asset), at `maxPixel` for a tile of `side`
    /// points: the row's own picture, and what this Mac sends a linked Mac that asks for one.
    /// `icon`: the document as QuickLook's icon mode draws it (see `asIcon`), not its page.
    nonisolated static func render(path: String, maxPixel: Int, side: CGFloat, scale: CGFloat,
                                   icon: Bool = false) async -> CGImage? {
        // A Photos asset has no file to read: PhotoKit serves the thumbnail, from the same local
        // cache Photos.app draws its own grid from. Network access stays OFF - scrolling results
        // must never start an iCloud download - so an asset that is not on this Mac falls through
        // to the type icon, exactly as an evicted file does below.
        if let ref = PhotoLibrary.Ref(path) {
            let cg = await Self.decodeBounded {
                PhotoLibrary.image(ref, maxDimension: maxPixel, allowNetwork: false)
            }
            if cg == nil {
                omniPerfLog("photo-thumb nil auth=\(PhotoLibrary.authorization.rawValue) "
                            + "assetFound=\(PhotoLibrary.debugAssetExists(ref)) id=\(ref.localIdentifier)")
            }
            return cg
        }

        // A shot of the screen history has no file either: its frame out of the video, the short
        // side covering the tile as a picture file's does. A path the history does not answer for
        // (0.20.2's files, until they are taken in) is read as the file below.
        if let history = ScreenShots.history(holding: path) {
            let cg = await Self.decodeBounded { () -> CGImage? in
                guard let shot = history.shot(atPath: path) else { return nil }
                let long = history.size(of: shot).map { coverPixels(maxPixel, width: $0.width, height: $0.height) } ?? maxPixel
                return history.picture(of: shot, maxDimension: long, fit: .display)?.image
            }
            if Task.isCancelled { return nil }
            if let cg { return cg }
        }

        let url = URL(fileURLWithPath: path)
        let ext = (path as NSString).pathExtension.lowercased()

        // Images and PDFs: decode DIRECTLY off the main thread (ImageIO / PDFKit), not via QuickLook.
        // QLThumbnailGenerator returns only the type-icon placeholder for large files (multi-megapixel
        // PNGs, big PDFs) under its in-app budget - exactly the photos/diagrams that most want a real
        // preview - even though qlmanage can render them. ImageIO/PDFKit reliably downsample any size,
        // are faster (no thumbnail-daemon IPC), and the work is pure synchronous decode in a detached
        // task (no actor-isolation hazard). QuickLook still covers video/audio/docs below. Returning nil
        // here (unreadable/odd file) falls through to the QuickLook path.
        // Dataless files (iCloud Optimize Mac Storage / FileProvider evictions) are skipped: ImageIO
        // and CGPDF read the file body, which IMPLICITLY MATERIALIZES it - a scroll over an evicted
        // photo library would queue real downloads into the 4 decode slots (or stall them offline).
        // QuickLook below serves its cached thumbnail for evicted files without materializing,
        // exactly like Finder. stat is exempt from materialization (TN3150), so the check is free.
        if (Self.imageExts.contains(ext) || (ext == "pdf" && !icon)) && !FileExtractor.isDataless(path) {
            let isPDF = ext == "pdf"
            let cg = await Self.decodeBounded {
                isPDF ? Self.pdfThumbnail(url, maxPixel: maxPixel) : Self.imageThumbnail(url, maxPixel: maxPixel)
            }
            if Task.isCancelled { return nil }
            if let cg { return cg }
        }

        // `.all` (icon + low-quality + full thumbnail), not `.thumbnail` alone: the bulk of an index is
        // text/source/data files that have no CONTENT thumbnail, where `.thumbnail` returns nil and we
        // fell back to NSWorkspace's generic icon. generateBestRepresentation with `.all` returns the
        // BEST available - the real content thumbnail for media, QuickLook's faithful Finder-matching
        // type icon otherwise. Same iconservicesd/QuickLook daemon and disk cache Finder uses, so a file
        // Finder has shown is ~free.
        // Immutable once built, and only handed to QuickLook and its own cancel.
        nonisolated(unsafe) let request = QLThumbnailGenerator.Request(
            fileAt: url,
            // Twice the tile: QuickLook FITS the box, and the tile fills it (see coverPixels). An
            // iCloud-only file is served from the thumbnail iCloud keeps, at no download - measured
            // 92x256 for a tall screenshot at a 256 box, 512x363 for a photo at 512.
            size: CGSize(width: side * 2, height: side * 2),
            scale: scale,
            representationTypes: .all
        )
        request.iconMode = icon
        // IMPORTANT: keep the QuickLook completion handler inside withCheckedContinuation, whose body is
        // @Sendable (non-isolated). A handler written in a @MainActor context would inherit MainActor
        // isolation; QuickLook calls it on its OWN dispatch queue, and the Swift runtime then traps
        // (dispatch_assert_queue / swift_task_isCurrentExecutor) - an EXC_BREAKPOINT crash with
        // `.all` specifically, because that enables QL's icon-generation callback. A progressive
        // (icon-then-thumbnail) variant via generateRepresentations re-introduced exactly that crash; the
        // single best-representation call is the safe pattern. The async overlay does NOT forward Swift
        // cancellation to QuickLook, so bridge the completion and cancel the request when the row's .task
        // is cancelled (fast scroll), else every row that ever appeared runs its generation to completion.
        // cgImage is Sendable; the QLThumbnailRepresentation must not cross out of QuickLook's queue.
        let cg: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<CGImage?, Never>) in
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                    // Scaled here, on QuickLook's queue, not on the main actor after the await.
                    cont.resume(returning: rep.map { Self.coverDownscale($0.cgImage, tile: maxPixel) })
                }
            }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
        return Task.isCancelled ? nil : cg
    }

    /// Async width gate for direct decodes. A `Task.detached` sync decode would (a) occupy one of
    /// Swift's cooperative-pool threads - the SAME small pool the app's search tasks run on, so a
    /// scroll burst of decodes could starve a search dispatch for hundreds of ms on a low-core Mac -
    /// and (b) admit cores-many concurrent full-image decodes, each holding a multi-megapixel decode
    /// buffer (a transient memory burst on 8GB machines). Acquire one of `width` slots (suspending,
    /// not blocking), then run the decode on a dedicated GCD queue bridged through a continuation:
    /// the cooperative pool is never occupied, at most `width` decode buffers exist at once, and at
    /// most `width` GCD threads are in flight (no thread explosion from queued blocked blocks).
    private actor DecodeGate {
        private var available: Int
        private var waiters: [CheckedContinuation<Void, Never>] = []
        init(width: Int) { available = width }
        func acquire() async {
            if available > 0 { available -= 1; return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            if waiters.isEmpty { available += 1 } else { waiters.removeFirst().resume() }
        }
    }
    private static let decodeGate = DecodeGate(width: 4)
    private static let decodeQueue = DispatchQueue(label: "omni.thumbnail.decode",
                                                   qos: .userInitiated, attributes: .concurrent)
    nonisolated static func decodeBounded(_ work: @escaping @Sendable () -> CGImage?) async -> CGImage? {
        await decodeGate.acquire()
        // A cell that scrolled away while queued for a slot skips its decode (the slot still cycles).
        if Task.isCancelled { await decodeGate.release(); return nil }
        let result: CGImage? = await withCheckedContinuation { cont in
            decodeQueue.async { cont.resume(returning: work()) }
        }
        await decodeGate.release()
        return result
    }

    /// File extensions decoded directly by ImageIO (CGImageSource handles all of these natively).
    nonisolated static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "tif", "bmp", "webp", "avif",
        "jp2", "ico", "icns", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
    ]

    /// Downsample an image file to <= maxPixel on its long edge via ImageIO. Reads only what it needs
    /// and never returns the type-icon placeholder for a valid image (the QuickLook in-app failure mode
    /// for multi-megapixel files). `WithTransform` honors EXIF orientation. Synchronous CPU decode -
    /// call off the main thread.
    /// The long side a thumbnail needs so its SHORT side covers a `tile`-pixel square.
    ///
    /// THE TILE FILLS, IT DOES NOT FIT. Thumbnails draw `.aspectRatio(contentMode: .fill)` into a
    /// square, and every path decoded to fit the long side to the tile, so a 1280x749 photo came back
    /// 256x150 and was stretched 1.7x to cover, a tall screenshot 2.8x: visibly soft in the gallery
    /// next to Finder's. Capped at 4x so a panorama does not decode a strip the width of a wall.
    nonisolated static func coverPixels(_ tile: Int, width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return tile }
        let ratio = Double(Swift.max(width, height)) / Double(Swift.min(width, height))
        return Int((Double(tile) * Swift.min(ratio, 4)).rounded(.up))
    }

    /// Scales `cg` down so its short side is `tile`, the most a filled square ever shows. QuickLook
    /// is asked for a bigger box than the tile (it fits, and does not say the aspect first), and a
    /// square answer would otherwise be cached at four times the pixels it needs.
    nonisolated static func coverDownscale(_ cg: CGImage, tile: Int) -> CGImage {
        let short = Swift.min(cg.width, cg.height)
        guard short > tile else { return cg }
        let s = Double(tile) / Double(short)
        let w = Swift.max(1, Int((Double(cg.width) * s).rounded())), h = Swift.max(1, Int((Double(cg.height) * s).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cg
    }

    nonisolated static func imageThumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Sized from the header (no decode) so the SHORT side covers the tile; see coverPixels.
        var longSide = maxPixel
        if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int {
            longSide = coverPixels(maxPixel, width: w, height: h)
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Render page 1 of a PDF to <= maxPixel on its long edge via pure CoreGraphics. Reliable where
    /// QuickLook returns the icon for a large PDF. CGPDFDocument + CGContext.drawPDFPage is thread-safe
    /// and has no AppKit/@MainActor dependency, so it runs in the detached decode task. CGPDF pages are
    /// 1-indexed. White backing so a transparent PDF does not render as black on the dark detail pane.
    nonisolated static func pdfThumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let doc = CGPDFDocument(url as CFURL), let page = doc.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        // A page says its own size, and Core Graphics hands it on as said: 1e23 points wide was a trap here.
        guard box.width > 0, box.height > 0 else { return nil }
        let s = CGFloat(coverPixels(maxPixel, width: Int(saturating: box.width), height: Int(saturating: box.height)))
            / Swift.max(box.width, box.height)
        let w = Swift.max(1, Int(saturating: (box.width * s).rounded())), h = Swift.max(1, Int(saturating: (box.height * s).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.translateBy(x: -box.minX * s, y: -box.minY * s); ctx.scaleBy(x: s, y: s)
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }
}
