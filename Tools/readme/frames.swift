// swift Tools/readme/frames.swift <demo home> <out dir> <omni-pages>
//
// A day of screens for the timeline picture, drawn from the demo home's own files as a full-screen
// viewer shows them: a paper two pages at a time, a deck's slides, paintings. One folder per shot,
// named as the perf script's `shotfeed` reads it (`<n>[!] <App> - <Title>.png`), and `times.txt`:
// a line per folder, the minutes after the day's first shot. The screen itself is never captured.

import AppKit
import PDFKit

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: frames.swift <demo home> <out dir> <omni-pages>\n".utf8))
    exit(64)
}
let home = URL(fileURLWithPath: args[1], isDirectory: true)
let out = URL(fileURLWithPath: args[2], isDirectory: true)
let size = CGSize(width: 1920, height: 1080)

func frame(gray: CGFloat, _ draw: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(gray: gray, alpha: 1)
    ctx.fill(CGRect(origin: .zero, size: size))
    ctx.interpolationQuality = .high
    draw(ctx)
    return ctx.makeImage()!
}

/// `inner` scaled to fit `outer`, centered.
func fit(_ inner: CGSize, in outer: CGRect) -> CGRect {
    let s = min(outer.width / inner.width, outer.height / inner.height)
    let w = inner.width * s, h = inner.height * s
    return CGRect(x: outer.midX - w / 2, y: outer.midY - h / 2, width: w, height: h)
}

/// Two facing pages on the dark ground of a full-screen reader.
func spread(_ pdf: PDFDocument, from first: Int) -> CGImage {
    frame(gray: 0.13) { ctx in
        for side in 0 ..< 2 {
            guard let page = pdf.page(at: first + side) else { continue }
            let box = page.bounds(for: .mediaBox)
            let slot = CGRect(x: side == 0 ? 150 : size.width / 2 + 6, y: 28, width: size.width / 2 - 156, height: size.height - 56)
            var r = fit(box.size, in: slot)
            r.origin.x = side == 0 ? slot.maxX - r.width : slot.minX
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(r)
            ctx.saveGState()
            ctx.translateBy(x: r.minX, y: r.minY)
            ctx.scaleBy(x: r.width / box.width, y: r.height / box.height)
            ctx.translateBy(x: -box.minX, y: -box.minY)
            page.draw(with: .mediaBox, to: ctx)
            ctx.restoreGState()
        }
    }
}

/// A picture or a slide alone on black.
func alone(_ url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    return frame(gray: 0) { ctx in
        ctx.draw(image, in: fit(CGSize(width: image.width, height: image.height), in: CGRect(origin: .zero, size: size)))
    }
}

var shots = 0
var times: [String] = []
func add(_ image: CGImage?, app: String, title: String, minute: Double, settled: Bool = false) {
    guard let image else { return }
    shots += 1
    let folder = String(format: "%02d", shots)
    let dir = out.appendingPathComponent(folder, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let name = "1\(settled ? "!" : "") \(app) - \(title.replacingOccurrences(of: "/", with: " ")).png"
    if let dest = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
    times.append("\(folder) \(minute)")
}

func paper(_ name: String, at start: Double, every minutes: [Double]) {
    guard let pdf = PDFDocument(url: home.appendingPathComponent("Papers/\(name)")) else { return }
    var t = start
    for (i, gap) in minutes.enumerated() where i * 2 < pdf.pageCount {
        t += gap
        add(spread(pdf, from: i * 2), app: "Preview", title: name, minute: t, settled: i % 2 == 0)
    }
}

// The morning: a paper read through.
paper("Attention Is All You Need.pdf", at: 0, every: [0, 4, 3, 6, 2, 5])

// A deck presented: its slides as the app's own helper draws them.
let deck = home.appendingPathComponent("Documents/Work/board-update.pptx")
let slides = out.appendingPathComponent("slides", isDirectory: true)
try? FileManager.default.createDirectory(at: slides, withIntermediateDirectories: true)
let helper = Process()
helper.executableURL = URL(fileURLWithPath: args[3])
helper.arguments = [deck.path, slides.path, "--max", "1920"]
try? helper.run()
helper.waitUntilExit()
let drawn = ((try? FileManager.default.contentsOfDirectory(at: slides, includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
for (i, slide) in drawn.enumerated() {
    add(alone(slide), app: "Keynote", title: deck.lastPathComponent, minute: 71 + Double(i) * 2.5, settled: true)
}
try? FileManager.default.removeItem(at: slides)

// Paintings looked through.
let paintings = ((try? FileManager.default.contentsOfDirectory(at: home.appendingPathComponent("Pictures/Paintings"), includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
for (i, painting) in paintings.prefix(8).enumerated() {
    add(alone(painting), app: "Preview", title: painting.lastPathComponent, minute: 148 + Double(i) * 1.5, settled: i % 3 == 0)
}

// The afternoon: a second paper.
paper("UMAP.pdf", at: 205, every: [0, 3, 5, 2, 4, 6, 3])

try? times.joined(separator: "\n").appending("\n").write(to: out.appendingPathComponent("times.txt"), atomically: true, encoding: .utf8)
print("\(shots) shots in \(out.path)")
