import Foundation
import PDFKit
import CoreGraphics
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

/// Coarse file category used for indexing decisions and the search "kind" filter.
public enum FileKind: String, Sendable, CaseIterable {
    case image, video, audio, text
    /// Scanned (image-only) PDF pages, embedded by the VISION tower. A real modality of its own
    /// in the index - so the user can filter for it, and future model-specific processing (OCR)
    /// can target `kind='scan'` rows directly - but a SUB-KIND of text everywhere policy is
    /// concerned: detection still categorizes .pdf as text (scanned-ness is only known at
    /// extraction), the Text enable-toggle governs it, and `type:text` keeps matching it.
    case scan

    // THE WORDS SOMEONE READS ARE LOOKED UP IN THE APP'S CATALOG (`bundle: .main`, App/Localizable.xcstrings): a tool or a
    // test has no catalog and gets the English here. What an agent is told names a kind by its `rawValue`, never by these.
    public var title: String {
        switch self {
        case .image: return String(localized: "Images", bundle: .main, comment: "File kind, plural, as a heading or a menu item")
        case .video: return String(localized: "Videos", bundle: .main, comment: "File kind, plural, as a heading or a menu item")
        case .audio: return String(localized: "Audio", bundle: .main, comment: "File kind (sound recordings), as a heading or a menu item")
        case .text: return String(localized: "Text", bundle: .main, comment: "File kind (documents and code), as a heading or a menu item")
        case .scan: return String(localized: "Scans", bundle: .main, comment: "File kind (scanned pages), plural, as a heading or a menu item")
        }
    }

    /// One file's kind, for a row's Kind column: a picture is an "Image", not "Images" (the
    /// category `title` names, in Settings and the filter menu).
    public var singular: String {
        switch self {
        case .image: return String(localized: "Image", bundle: .main, comment: "The kind of one file, in a Kind column")
        case .video: return String(localized: "Video", bundle: .main, comment: "The kind of one file, in a Kind column")
        case .audio: return String(localized: "Audio", bundle: .main, comment: "The kind of one file (a sound recording), in a Kind column")
        case .text: return String(localized: "Text", bundle: .main, comment: "The kind of one file (a document), in a Kind column")
        case .scan: return String(localized: "Scan", bundle: .main, comment: "The kind of one file (a scanned page), in a Kind column")
        }
    }

    /// The kind inside a sentence ("Stop indexing images?"): lower case in English, as each language writes a noun
    /// in running text. Never `title.lowercased()`: German keeps its capital and Chinese has none.
    public var nameInSentence: String {
        switch self {
        case .image: return String(localized: "images", bundle: .main, comment: "File kind inside a sentence, e.g. \"Stop indexing images?\"")
        case .video: return String(localized: "videos", bundle: .main, comment: "File kind inside a sentence, e.g. \"Stop indexing videos?\"")
        case .audio: return String(localized: "audio", bundle: .main, comment: "File kind inside a sentence, e.g. \"Stop indexing audio?\"")
        case .text: return String(localized: "text", bundle: .main, comment: "File kind inside a sentence, e.g. \"Stop indexing text?\"")
        case .scan: return String(localized: "scans", bundle: .main, comment: "File kind inside a sentence, e.g. \"Stop indexing scans?\"")
        }
    }

    public var symbol: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .text: return "doc.text"
        case .scan: return "doc.viewfinder"
        }
    }

    /// The file-level categories detection can assign (`kind(for:)`). `scan` is decided at
    /// extraction time and never appears here - the File Types settings, crawl gating, and
    /// ignore synthesis iterate THESE, not `allCases`.
    public static let indexable: [FileKind] = [.image, .video, .audio, .text]

    /// The kind whose enable-toggle governs this stored kind: scanned-PDF rows live under the
    /// Text toggle (a PDF is a text-category file at detection time). Consult this - never the
    /// raw stored kind - when checking a stored row against `enabledKinds`.
    public var governing: FileKind { self == .scan ? .text : self }
}

/// Content pulled from a file, ready to embed.
public enum ExtractedContent {
    case text(String)         // embed with the text tower
    /// Text with page boundaries (text-layer PDFs): `pageStarts[i]` is the CHARACTER offset of
    /// page i in the string, so chunk positions can be mapped back to page numbers.
    case pagedText(String, pageStarts: [Int])
    case images([CGImage])    // embed with the vision tower (images, video frames)
    /// A scanned (image-only) PDF. Pages are NOT rasterized here: the indexer streams them in
    /// small groups (render -> patchify -> embed -> free), so a 500-page scan never holds more
    /// than a group of pages in memory. Use `renderPDFPage` to rasterize one page.
    case scannedPDF(pageCount: Int)
    /// A deck or a workbook, a page a slide or a sheet (OfficeDocument), with the pages drawn when
    /// they were drawn to read them (a Numbers sheet's words come from its preview: DocumentPictures).
    case document([DocumentPage], pictures: RenderedPages?)
    case empty
    /// It could not be read just now: gone a moment ago, a read error, a save still under way. Not
    /// the same as `.empty`, which is a file with nothing in it: only that one leaves the index.
    case unreadable
}

/// Pulls embeddable content from a file. Plain text and code are read directly;
/// PDFs use PDFKit (rasterizing scans); office docs go through NSAttributedString;
/// image files and sampled video frames are handed to the vision path.
public enum FileExtractor {
    public static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "rst", "org", "tex",
        "csv", "tsv", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "jsonc", "adoc", "xml", "html", "htm", "css", "scss", "sass", "less", "log",
        "swift", "py", "js", "mjs", "ts", "tsx", "jsx", "vue", "svelte", "c", "h", "cpp", "cc", "cxx", "hpp", "hh", "hxx",
        "m", "mm", "metal", "cs", "java", "kt", "kts", "groovy", "go", "rs", "zig", "rb", "php", "pl", "lua", "r", "jl", "scala",
        "dart", "ex", "exs", "erl", "hs", "clj",
        "sh", "bash", "zsh", "fish", "ps1", "sql", "graphql", "proto", "make", "cmake", "gradle", "tf", "hcl",
        "dockerfile", "gitignore", "env",
    ]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let officeExtensions: Set<String> = ["rtf", "rtfd", "doc", "docx", "odt", "pages", "key", "webarchive"]
    /// Read by `IWorkText`: NSAttributedString has no importer for them and fails on every file.
    static let iWorkExtensions: Set<String> = ["pages", "key"]
    /// Read a page at a time, a slide or a sheet: their words by OfficeDocument (a Numbers sheet's
    /// from the preview Quick Look draws of it).
    public static let documentExtensions: Set<String> = ["pptx", "xlsx", "numbers"]
    /// Of those, the ones whose pages are also embedded as pictures (DocumentPictures): slides. A
    /// sheet's picture is a picture of its cells, which outranked the cells' own piece and lost the
    /// row it was found at (docs/notes/index.md, "Decks and workbooks").
    public static let slideExtensions: Set<String> = ["pptx"]
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "avif"]
    public static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "wmv", "flv", "3gp"]
    public static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg", "oga", "aiff", "aif", "caf", "wma"]

    public static let maxTextBytes = 2_000_000
    public static let minCharsPerPage = 8
    public static let maxVideoFrames = 6

    /// True if the file is dataless - its content lives on a remote server (iCloud Optimize Mac
    /// Storage / FileProvider eviction) and any body read implicitly DOWNLOADS it. Per TN3150 the
    /// canonical check is SF_DATALESS in st_flags, and stat itself never materializes - so callers
    /// can use this to decide whether to read at all (the indexer's skip policy, the thumbnailer's
    /// direct-decode bypass).
    public static func isDataless(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return st.st_flags & UInt32(SF_DATALESS) != 0
    }

    /// What a caller is told of such a file instead of its content, which only a download would give.
    public static let inICloudOnly = "the file's content is in iCloud, not on this Mac; open it once in Finder to download it"

    /// File category from extension, or nil if unknown.
    public static func kind(for url: URL) -> FileKind? { kind(forExtension: url.pathExtension) }

    /// The same answer from a bare extension. The crawl asks this once per FILE, and building a URL
    /// to ask it allocated a CFURL and an NSPathStore2 per entry - 63k of them on one root - purely
    /// to read a suffix the walker already had in hand.
    public static func kind(forExtension rawExt: String) -> FileKind? {
        let ext = rawExt.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if textExtensions.contains(ext) || pdfExtensions.contains(ext) || officeExtensions.contains(ext)
            || documentExtensions.contains(ext) { return .text }
        return nil
    }

    /// All extensions a kind covers, sorted for display. Text bundles code/plain-text, PDF, office.
    public static func extensions(for kind: FileKind) -> [String] {
        switch kind {
        case .image: return imageExtensions.sorted()
        case .video: return videoExtensions.sorted()
        case .audio: return audioExtensions.sorted()
        case .text: return (textExtensions.union(pdfExtensions).union(officeExtensions).union(documentExtensions)).sorted()
        case .scan: return []   // .pdf belongs to text; scanned-ness is an extraction-time fact
        }
    }

    /// Is this file an enabled kind, extractable, and not an individually disabled extension?
    public static func isSupported(_ url: URL, enabledKinds: Set<FileKind>, disabledExtensions: Set<String> = []) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !disabledExtensions.contains(ext), let k = kind(for: url) else { return false }
        return enabledKinds.contains(k)
    }

    public static func extract(_ url: URL, maxImageDimension: Int = 1568, maxVideoFrames: Int = 6) throws -> ExtractedContent {
        let ext = url.pathExtension.lowercased()
        if textExtensions.contains(ext) { return try extractText(url) }
        if pdfExtensions.contains(ext) { return try extractPDF(url, maxImageDimension: maxImageDimension) }
        if officeExtensions.contains(ext) { return try extractOffice(url) }
        if documentExtensions.contains(ext) { return try extractDocument(url, maxImageDimension: maxImageDimension) }
        if imageExtensions.contains(ext) {
            guard let img = loadImage(url, maxDimension: maxImageDimension) else { throw OmniError.extraction("cannot read image \(url.lastPathComponent)") }
            return .images([img])
        }
        if videoExtensions.contains(ext) {
            let frames = videoFrames(url, maxFrames: maxVideoFrames, maxDimension: maxImageDimension)
            guard !frames.isEmpty else { throw OmniError.extraction("no frames read from \(url.lastPathComponent)") }
            return .images(frames)
        }
        return .empty   // audio handled separately by the audio tower
    }

    // MARK: - Text

    /// BYTES, NOT TEXT: a NUL in the first 8,000 bytes, the test git and grep use. No text
    /// encoding Omni reads (UTF-8, or Latin-1 when not) puts a NUL in text, so a file with one is
    /// a binary that happens to carry a text extension - 200 KB of random bytes named .txt was
    /// indexed as 103 chunks of Latin-1 noise (full test 2026-11-03). A UTF-16 or UTF-32 byte-order
    /// mark is text with NULs in it, and is left to the reading it always had.
    public static func looksBinary(_ head: Data) -> Bool {
        let b = head.prefix(8000)
        if b.starts(with: [0xFF, 0xFE]) || b.starts(with: [0xFE, 0xFF]) || b.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return false }
        return b.contains(0)
    }

    /// `looksBinary` on the file's first bytes; false when it cannot be read.
    public static func looksBinary(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return looksBinary((try? h.read(upToCount: 8000)) ?? Data())
    }

    private static func extractText(_ url: URL) throws -> ExtractedContent {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        // The throwing read: `readData(ofLength:)` raises an Objective-C exception on an I/O error,
        // and one a drive pulled mid-read takes the app with it.
        let data = try handle.read(upToCount: maxTextBytes) ?? Data()
        if looksBinary(data) { return .empty }
        // A file larger than maxTextBytes is cut at the cap, which can split a multi-byte UTF-8
        // codepoint at the boundary. String(data:.utf8) then returns nil and we would fall through to
        // isoLatin1, decoding the ENTIRE file as Latin-1 mojibake (every CJK/emoji char garbled). When
        // the read hit the cap, drop up to 3 trailing bytes to reach a codepoint boundary so a valid
        // UTF-8 file stays UTF-8; only a genuinely non-UTF-8 file then falls back to Latin-1.
        var str = String(data: data, encoding: .utf8)
        if str == nil && data.count == maxTextBytes {
            for drop in 1 ... 3 where str == nil {
                str = String(data: data.subdata(in: 0 ..< (data.count - drop)), encoding: .utf8)
            }
        }
        let decoded = str ?? String(data: data, encoding: .isoLatin1) ?? ""
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .empty : .text(trimmed)
    }

    // MARK: - PDF

    private static func extractPDF(_ url: URL, maxImageDimension: Int) throws -> ExtractedContent {
        guard let doc = PDFDocument(url: url) else { throw OmniError.extraction("cannot open PDF \(url.lastPathComponent)") }
        // A PDF that needs a password to open shows nothing to read and nothing to see: its pages
        // came out blank, and it was indexed as a one-page scan of them (full test 2026-11-03).
        if doc.isLocked { return .empty }
        let pageCount = doc.pageCount
        guard pageCount > 0 else { return .empty }
        // Per-page text (not doc.string) so chunk offsets map back to page numbers exactly.
        var pageStarts: [Int] = []
        var text = ""
        var totalChars = 0
        // Where each page starts, as a RUNNING count. `text.count` walks every character so far,
        // so asking it once a page made a book quadratic in its pages. Each page is counted with
        // its closing newline: the text so far always ends in a line feed, which no character
        // spans, so the counts add up to exactly `text.count` (a page ending in CR included).
        var chars = 0
        for i in 0 ..< pageCount {
            pageStarts.append(chars)
            let s = doc.page(at: i)?.string ?? ""
            let piece = s.hasSuffix("\n") ? s : s + "\n"
            text += piece
            chars += piece.count
            // Trimmed: a whitespace-only "text layer" must still classify as a scan.
            totalChars += s.trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        // Same scan heuristic as always: a real text layer averages >= minCharsPerPage chars per
        // page; below that the "text" is OCR junk or absent, so treat the PDF as a scan and let
        // the indexer stream-render its pages (every page, no cap).
        if totalChars >= minCharsPerPage * pageCount {
            return .pagedText(text, pageStarts: pageStarts)
        }
        return .scannedPDF(pageCount: pageCount)
    }

    /// Rasterize one PDF page (white background, capped at 2x scale / `maxDimension` on the long
    /// side). Public so the indexer can stream scanned-PDF pages without holding the whole
    /// document's bitmaps; wrap calls in autoreleasepool to free CG buffers between pages.
    public static func renderPDFPage(_ doc: PDFDocument, index: Int, maxDimension: Int) -> CGImage? {
        guard let page = doc.page(at: index) else { return nil }
        return render(page: page, maxDimension: maxDimension)
    }

    private static func render(page: PDFPage, maxDimension: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let maxSide = max(bounds.width, bounds.height)
        let scale = maxSide > 0 ? min(2.0, CGFloat(maxDimension) / maxSide) : 1.0
        let w = Int(saturating: bounds.width * scale), h = Int(saturating: bounds.height * scale)   // the page's own word for its size
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    /// A PDF page's size as it is shown, in points: cropped and turned as the page says.
    public static func shownSize(_ page: PDFPage) -> CGSize {
        let box = page.bounds(for: .cropBox).size
        return page.rotation % 180 == 0 ? box : CGSize(width: box.height, height: box.width)
    }

    /// A page as it is shown, or `part` of it (points from its top left), drawn so the longer edge is
    /// `maxEdge` pixels: what an agent asked to look at. A part is DRAWN at that size, not cut from a
    /// picture of the page, so small print in it is as sharp as the file has it; past 600 dpi there is
    /// no more to see. Drawn by PDFKit, which draws what was typed into a form; CGPDF leaves it out.
    public static func picture(of page: PDFPage, part: CGRect? = nil, maxEdge: Int) -> CGImage? {
        let size = shownSize(page)
        let part = part ?? CGRect(origin: .zero, size: size)
        guard size.width > 0, size.height > 0, part.width > 0, part.height > 0 else { return nil }
        let scale = min(CGFloat(maxEdge) / max(part.width, part.height), 600 / 72)
        let w = max(1, Int((part.width * scale).rounded())), h = max(1, Int((part.height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -part.minX, y: -(size.height - part.maxY))
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }

    // MARK: - Office

    private static func extractOffice(_ url: URL) throws -> ExtractedContent {
        if iWorkExtensions.contains(url.pathExtension.lowercased()) {
            guard let s = IWorkText.extract(url) else { throw OmniError.extraction("cannot read \(url.lastPathComponent)") }
            return s.isEmpty ? .empty : .text(s)
        }
        #if canImport(AppKit)
        let attr = try NSAttributedString(url: url, options: [:], documentAttributes: nil)
        let s = attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? .empty : .text(s)
        #else
        return .empty
        #endif
    }

    /// The documents whose words come out of a drawing (below): reading one runs the helper and
    /// Quick Look, most of a second, where every other text file is read in a millisecond or two.
    static func wordsAreDrawn(_ ext: String) -> Bool { wordsDrawnExtensions.contains(ext) }
    /// Those documents: their sheets' pictures come back with their words, and are embedded.
    static let wordsDrawnExtensions: Set<String> = ["numbers"]

    /// A deck's slides or a workbook's sheets. A Numbers document's words are read from the pages
    /// Quick Look draws (its tables live in IWA tiles IWorkText does not read), so those pictures
    /// come back with them; a deck's and a workbook's are drawn by whoever wants them.
    private static func extractDocument(_ url: URL, maxImageDimension: Int) throws -> ExtractedContent {
        if wordsAreDrawn(url.pathExtension.lowercased()) {
            guard let drawn = DocumentPictures.render(url, maxDimension: maxImageDimension) else { throw OmniError.extraction("cannot draw \(url.lastPathComponent)") }
            let pages = drawn.pages.filter { !$0.text.isEmpty }.map { DocumentPage(label: $0.label, text: $0.text) }
            return .document(pages, pictures: drawn)
        }
        guard let pages = OfficeDocument.extract(url) else { throw OmniError.extraction("cannot read \(url.lastPathComponent)") }
        return pages.isEmpty ? .empty : .document(pages, pictures: nil)
    }

    // MARK: - Image

    /// Decode an image, downsampled so the largest side is <= maxDimension. The vision
    /// model resizes to <= ~1.3MP, so decoding full-resolution photos is wasted work.
    /// Pixel dimensions of an image without decoding it (reads only metadata).
    public static func imagePixelSize(_ url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }

    /// Duration in seconds of an audio/video file, or nil.
    public static func mediaDuration(_ url: URL) -> Double? {
        let d = CMTimeGetSeconds(AVURLAsset(url: url).duration)
        return d.isFinite && d > 0 ? d : nil
    }

    /// Duration plus the ORIGINAL pixel dimensions of a video (rotation applied, so portrait
    /// phone clips report portrait dims), from the SAME single AVURLAsset header read that
    /// mediaDuration does - no extra file open. (duration, 0, 0) for audio-only assets;
    /// nil when the duration is unusable.
    public static func mediaInfo(_ url: URL) -> (duration: Double, width: Int, height: Int)? {
        mediaInfo(asset: AVURLAsset(url: url))
    }

    /// The same answer for an asset that is not a file: a Photos video comes back from PhotoKit as
    /// an AVAsset, and an edited or slow-motion one is a composition with no URL at all.
    public static func mediaInfo(asset: AVAsset) -> (duration: Double, width: Int, height: Int)? {
        let d = CMTimeGetSeconds(asset.duration)
        guard d.isFinite, d > 0 else { return nil }
        guard let track = asset.tracks(withMediaType: .video).first else { return (d, 0, 0) }
        let sz = track.naturalSize.applying(track.preferredTransform)
        return (d, Int(abs(sz.width).rounded()), Int(abs(sz.height).rounded()))
    }

    public static func loadImage(_ url: URL, maxDimension: Int = 1568) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    // MARK: - Video

    /// Sample up to `maxFrames` UNIFORMLY spaced frames from `[start, end)` of the video.
    /// Uniform spacing is the reference policy (the official jina-v5-omni pipeline
    /// linspace-samples 32 frames over a clip, no dedup) - the model was benchmarked on that
    /// distribution. The old policy scanned 4x candidates in order and kept the FIRST N
    /// visually distinct ones, which biased a long video's embedding toward its beginning.
    /// The average-hash dedup is kept purely as a token saver for static content (screen
    /// recordings, slideshows): it collapses near-identical frames, never re-searches for
    /// replacements, so kept frames stay uniformly placed.
    public static func videoFrames(_ url: URL, maxFrames: Int = 6, maxDimension: Int = 1568,
                            start: Double = 0, end: Double = .infinity) -> [CGImage] {
        videoFrames(asset: AVURLAsset(url: url), maxFrames: maxFrames, maxDimension: maxDimension,
                    start: start, end: end)
    }

    /// The same sampling for an AVAsset that is not a file (a Photos video; see mediaInfo above).
    static func videoFrames(asset: AVAsset, maxFrames: Int = 6, maxDimension: Int = 1568,
                            start: Double = 0, end: Double = .infinity) -> [CGImage] {
        let durationSec = CMTimeGetSeconds(asset.duration)
        guard durationSec.isFinite, durationSec > 0 else { return [] }
        let lo = max(0, start)
        let hi = min(end, durationSec)
        guard hi > lo else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .positiveInfinity
        gen.requestedTimeToleranceAfter = .positiveInfinity
        gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)

        var kept: [CGImage] = []
        var hashes: [UInt64] = []
        let n = max(1, maxFrames)
        for i in 0 ..< n {
            // Pool each sample so dedup-discarded frames are freed immediately rather than
            // piling up for the whole clip. Kept frames live in `kept` and survive the drain.
            autoreleasepool {
                let t = lo + (hi - lo) * (Double(i) + 0.5) / Double(n)
                guard let img = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) else { return }
                let h = averageHash(img)
                if hashes.allSatisfy({ hammingDistance($0, h) >= 8 }) {   // distinct from every kept frame
                    kept.append(img); hashes.append(h)
                }
            }
        }
        if kept.isEmpty,
           let img = try? gen.copyCGImage(at: CMTime(seconds: (lo + hi) * 0.5, preferredTimescale: 600), actualTime: nil) {
            kept.append(img)
        }
        return kept
    }

    /// 64-bit average hash: render to 8x8 grayscale, bit set where the pixel is brighter
    /// than the frame mean. Hamming distance approximates perceptual difference.
    private static func averageHash(_ image: CGImage) -> UInt64 {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side)
        guard let ctx = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let avg = pixels.reduce(0) { $0 + Int($1) } / (side * side)
        var hash: UInt64 = 0
        for (i, p) in pixels.enumerated() where Int(p) > avg { hash |= (1 << UInt64(i)) }
        return hash
    }

    private static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
}
