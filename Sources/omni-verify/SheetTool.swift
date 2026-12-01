import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#if canImport(OmniKit)
import OmniKit
#endif

/// `omni-verify sheet <out.jpg> [--plain] [--whole] [--boxes] [--count N] [--width W] <pictures, PDFs or folders...>`:
/// the pictures (a PDF's pages) as one sheet (ContactSheet), as a served search of pictures answers
/// with it: numbered in the order given, each under its number, its name, its date and its size
/// (`--plain`: the numbers alone), each cut to what it shows (`--whole`: margins and all;
/// `--boxes`: where each one's content was found). Prints the sheet's size, its bytes as a JPEG,
/// what it took, and what it costs a model to look at (28 x 28 pixel patches, after the scaling
/// each resolution tier applies).
enum SheetTool {
    static func run(_ args: [String]) {
        guard args.count >= 2 else { print("usage: sheet <out.jpg> [--plain] [--whole] [--boxes] [--count N] [--width W] <pictures, PDFs or folders...>"); return }
        let out = args[0]
        var plain = false, whole = false, boxes = false, count = Int.max, width = ContactSheet.width
        var paths: [String] = []
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--plain": plain = true
            case "--whole": whole = true
            case "--boxes": boxes = true
            case "--count": i += 1; count = Int(args[i]) ?? count
            case "--width": i += 1; width = Int(args[i]) ?? width
            default: paths.append(args[i])
            }
            i += 1
        }
        let kinds: Set<String> = ["jpg", "jpeg", "png", "heic", "tiff", "gif", "webp", "pdf"]
        var files: [URL] = []
        for p in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: p), includingPropertiesForKeys: nil)
                var found: [URL] = []
                while let u = walk?.nextObject() as? URL { if kinds.contains(u.pathExtension.lowercased()) { found.append(u) } }
                files += found.sorted { $0.path < $1.path }
            } else { files.append(URL(fileURLWithPath: p)) }
        }
        // A PDF is its pages, as a scan's results are.
        var pages: [(url: URL, page: Int)] = []
        for url in files {
            if url.pathExtension.lowercased() == "pdf" {
                let n = CGPDFDocument(url as CFURL)?.numberOfPages ?? 0
                pages += (0 ..< n).map { (url, $0 + 1) }
            } else { pages.append((url, 0)) }
        }
        pages = Array(pages.prefix(count))
        files = pages.map(\.url)
        guard !files.isEmpty else { print("sheet: no pictures"); return }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let t0 = Date()
        // Each picture once, at the size its count asks for, and where its content is.
        let edge = ContactSheet.pictureEdge(count: files.count)
        let pictures: [CGImage?] = pages.map { url, page in
            if page > 0 { return pdfPage(url, page, edge: edge) }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: edge]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        }
        var cut = 0, reading = 0.0
        let tiles: [ContactSheet.Tile] = files.enumerated().map { n, url in
            var w = 0, h = 0
            if pages[n].page == 0, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                w = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
                h = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
                // A picture stored on its side is as tall as it is shown.
                if let o = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }
            }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let detail = [date.map(day.string(from:)), w > 0 ? "\(w) x \(h)" : nil].compactMap { $0 }.joined(separator: "  ")
            let t = Date()
            let content = whole ? CGRect(x: 0, y: 0, width: 1, height: 1)
                : pictures[n].map { ContactSheet.content(of: $0) } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            reading -= t.timeIntervalSinceNow * 1000
            if content.width < 0.98 || content.height < 0.98 { cut += 1 }
            if boxes {
                print(String(format: "  %2d  x %.3f  y %.3f  w %.3f  h %.3f  %@", n + 1, content.minX, content.minY, content.width, content.height,
                             url.lastPathComponent + (pages[n].page > 0 ? " p\(pages[n].page)" : "")))
            }
            return ContactSheet.Tile(number: n + 1, width: pictures[n]?.width ?? w, height: pictures[n]?.height ?? h, content: content,
                                     name: plain ? "" : url.lastPathComponent, place: plain || pages[n].page == 0 ? "" : "Page \(pages[n].page)",
                                     detail: plain ? "" : detail)
        }
        let made = -t0.timeIntervalSinceNow * 1000
        let layout = ContactSheet.layout(tiles, width: width, maxHeight: width)
        // As the app does it: each picture scaled to its tile four at a time, then the one draw.
        let t1 = Date()
        final class Cuts: @unchecked Sendable { var all: [CGImage?]; init(_ n: Int) { all = .init(repeating: nil, count: n) } }
        struct Shared: @unchecked Sendable { let pictures: [CGImage?]; let tiles: [ContactSheet.Tile]; let layout: ContactSheet.Layout }
        let cuts = Cuts(tiles.count), shared = Shared(pictures: pictures, tiles: tiles, layout: layout), lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: min(4, tiles.count)) { lane in
            for i in stride(from: lane, to: shared.tiles.count, by: 4) {
                let made = shared.pictures[i].flatMap { ContactSheet.cut($0, for: shared.tiles[i], frame: shared.layout.frames[i]) }
                lock.lock(); cuts.all[i] = made; lock.unlock()
            }
        }
        let scaled = -t1.timeIntervalSinceNow * 1000
        let sheet = ContactSheet.draw(tiles, layout: layout, cut: { cuts.all[$0] })
        guard let sheet else { print("sheet: could not be drawn"); return }
        let drawn = -t1.timeIntervalSinceNow * 1000 - scaled
        let t2 = Date()
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, sheet, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(dest)
        let written = -t2.timeIntervalSinceNow * 1000
        try? (data as Data).write(to: URL(fileURLWithPath: out))
        let ms = -t0.timeIntervalSinceNow * 1000
        func tokens(_ w: Int, _ h: Int, edge: Int, cap: Int) -> (Int, Int, Int) {
            var (w, h) = (Double(w), Double(h))
            let long = max(w, h)
            if long > Double(edge) { w *= Double(edge) / long; h *= Double(edge) / long }
            func count(_ w: Double, _ h: Double) -> Int { Int((w / 28).rounded(.up)) * Int((h / 28).rounded(.up)) }
            while count(w, h) > cap { w *= 0.99; h *= 0.99 }
            return (Int(w.rounded()), Int(h.rounded()), count(w, h))
        }
        let std = tokens(sheet.width, sheet.height, edge: 1568, cap: 1568), high = tokens(sheet.width, sheet.height, edge: 2576, cap: 4784)
        print("sheet: \(tiles.count) pictures (\(cut) cut to their content, found in \(String(format: "%.1f", reading)) ms) in \(layout.columns) columns, tiles \(layout.tileWidth) wide, \(sheet.width) x \(sheet.height), \(data.length / 1024) KB, \(Int(ms)) ms")
        print("  as a model sees it: \(std.0) x \(std.1), \(std.2) tokens (1,568 tier); \(high.0) x \(high.1), \(high.2) tokens (2,576 tier)")
        let each = tokens(800, 450, edge: 1568, cap: 1568).2
        print("  ten separate 800 x 450 pictures: \(each * 10) tokens, ten images")
        print(String(format: "  pictures made and read %.0f ms, scaled to their tiles (four at a time) %.0f ms, sheet drawn %.0f ms, JPEG %.0f ms", made, scaled, drawn, written))
    }

    /// A PDF's page (from 1) on white, its long edge `edge`.
    private static func pdfPage(_ url: URL, _ number: Int, edge: Int) -> CGImage? {
        guard let page = CGPDFDocument(url as CFURL)?.page(at: number) else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let k = CGFloat(edge) / max(box.width, box.height)
        let w = max(1, Int((box.width * k).rounded())), h = max(1, Int((box.height * k).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cg.scaleBy(x: k, y: k)
        cg.translateBy(x: -box.minX, y: -box.minY)
        cg.drawPDFPage(page)
        return cg.makeImage()
    }
}
