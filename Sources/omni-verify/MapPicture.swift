import AppKit
import OmniKit

/// A plain drawing of a folder map for `mapplaces`: land, files, names. The app's own is Metal and SwiftUI.
enum MapPicture {
    static func write(_ m: FolderMap, kinds: [String], to url: URL) throws {
        let w = 1_800, h = 1_200
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        var mn = SIMD2<Float>(repeating: .greatestFiniteMagnitude), mx = -mn
        for p in m.positions { mn = SIMD2(min(mn.x, p.x), min(mn.y, p.y)); mx = SIMD2(max(mx.x, p.x), max(mx.y, p.y)) }
        let k = min(Float(w - 120) / (mx.x - mn.x), Float(h - 120) / (mx.y - mn.y)), mid = (mn + mx) / 2
        func at(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: Double((p.x - mid.x) * k) + Double(w) / 2, y: Double(h) / 2 - Double((p.y - mid.y) * k)) }
        let cell = m.extent / Float(m.side)
        for y in 0 ..< m.side { for x in 0 ..< m.side where m.field[y * m.side + x] >= 1 {
            let v = Double(min(1, (m.field[y * m.side + x] - 1) / 12))
            c.setFillColor(CGColor(gray: 0.95 - 0.09 * v, alpha: 1))
            let o = at(m.origin + SIMD2(Float(x), Float(y) + 1) * cell), s = Double(cell * k)
            c.fill(CGRect(x: o.x, y: o.y, width: s + 0.6, height: s + 0.6))
        } }
        c.setFillColor(CGColor(gray: 0.35, alpha: 0.5))
        for p in m.positions { let q = at(p); c.fillEllipse(in: CGRect(x: q.x - 2, y: q.y - 2, width: 4, height: 4)) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        for p in m.places {
            let q = at(p.at), t = NSAttributedString(string: p.name, attributes: [.font: NSFont.systemFont(ofSize: [26, 16, 11][p.level], weight: .semibold), .foregroundColor: [NSColor.black, .systemBlue, .systemRed][p.level]])
            t.draw(at: CGPoint(x: q.x - t.size().width / 2, y: q.y - t.size().height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let im = c.makeImage() else { return }
        try NSBitmapImageRep(cgImage: im).representation(using: .png, properties: [:])?.write(to: url)
    }
}
