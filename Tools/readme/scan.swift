import AppKit
import PDFKit

// A one-page typeset note, rendered to a bitmap and wrapped as an image-only PDF: a scan with no text layer.
let html = """
<html><body style="font-family: 'Times New Roman', serif; font-size: 13pt; line-height: 1.45; color: #111;">
<h1 style="font-size: 22pt; margin-bottom: 2pt;">Field Notes on Dense Retrieval</h1>
<p style="color:#444; margin-top:0;">Reading group handout, week 6</p>
<h2 style="font-size: 15pt;">1. Similarity</h2>
<p>A dense retriever embeds a query <i>q</i> and a document <i>d</i> into the same representation space and ranks documents by the cosine of the angle between the two vectors:</p>
<p style="text-align:center; font-size: 14pt;"><i>s</i>(<i>q</i>, <i>d</i>) = (<i>q</i> &middot; <i>d</i>) / (&#x2016;<i>q</i>&#x2016; &#x2016;<i>d</i>&#x2016;)</p>
<p>When every vector is normalized to unit length, the cosine reduces to a dot product, and the ranking over a whole index becomes one matrix product.</p>
<h2 style="font-size: 15pt;">2. Storage per vector</h2>
<table border="1" cellspacing="0" cellpadding="6" style="border-collapse: collapse; font-size: 12pt; width: 100%;">
<tr><th align="left">Encoding</th><th align="right">Dimensions</th><th align="right">Bytes</th><th align="right">One million vectors</th></tr>
<tr><td>float32</td><td align="right">768</td><td align="right">3,072</td><td align="right">3.07 GB</td></tr>
<tr><td>float16</td><td align="right">768</td><td align="right">1,536</td><td align="right">1.54 GB</td></tr>
<tr><td>int8</td><td align="right">768</td><td align="right">768</td><td align="right">0.77 GB</td></tr>
<tr><td>binary</td><td align="right">768</td><td align="right">96</td><td align="right">0.10 GB</td></tr>
</table>
<h2 style="font-size: 15pt;">3. Checklist</h2>
<ol>
<li>Normalize the vectors once, at index time.</li>
<li>Scan the compact encoding first, then rescore the best candidates in full precision.</li>
<li>Report recall against the exact ranking for every compression setting.</li>
</ol>
</body></html>
"""
let attr = NSAttributedString(html: Data(html.utf8), options: [.characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil)!
let page = NSSize(width: 612, height: 792), margin: CGFloat = 64
let scale: CGFloat = 2.5
let px = NSSize(width: page.width * scale, height: page.height * scale)
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px.width), pixelsHigh: Int(px.height), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = page
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(calibratedWhite: 0.985, alpha: 1).setFill()
NSRect(origin: .zero, size: page).fill()
// A slight tilt, as a sheet on a flatbed has.
let t = NSAffineTransform(); t.translateX(by: page.width / 2, yBy: page.height / 2); t.rotate(byDegrees: 0.35); t.translateX(by: -page.width / 2, yBy: -page.height / 2); t.concat()
attr.draw(with: NSRect(x: margin, y: margin, width: page.width - 2 * margin, height: page.height - 2 * margin), options: [.usesLineFragmentOrigin])
NSGraphicsContext.restoreGraphicsState()
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let image = NSImage(size: page); image.addRepresentation(rep)
let doc = PDFDocument(); doc.insert(PDFPage(image: image)!, at: 0)
doc.write(to: out)
try! rep.representation(using: .png, properties: [:])!.write(to: out.deletingPathExtension().appendingPathExtension("png"))
print("wrote", out.path, doc.pageCount, "page; text layer:", (doc.string ?? "").count, "chars")
