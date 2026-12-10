import Foundation
import CoreGraphics
import PDFKit
import Vision
import OmniKit

/// Where Neural Engine mode's GPU time goes from a launch on: the app's launch steps in its order on
/// one engine (store, engine load without the media self-test, the stamp's probe, the warm-ups, the
/// phases), then a query, a picture and a recording, with this process's own GPU time after each
/// step - ioreg's AppUsage, read as Tools/ane/modestress/gpuq.py reads it, after the counter settles.
///   omni-verify anegpu <modelDir> <aneCache> [index.sqlite of a clone] [recording]
/// (2026-12-09: the load 48 ms, the probe 7, the media phase's install 1, everything after 0.)
@available(macOS 15.0, *)
enum ANEGPU {
    /// This process's accumulated GPU time, every queue of every client it opened, each record once.
    static func gpuNanos() -> Int {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        p.arguments = ["-l", "-w0", "-c", "AGXDeviceUserClient"]
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return 0 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let me = "\"IOUserClientCreator\" = \"pid \(ProcessInfo.processInfo.processIdentifier),"
        var total = 0, usage: [Int]?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.contains("+-o ") { usage = nil }
            if line.contains("\"AppUsage\" = (") {
                usage = line.components(separatedBy: "\"accumulatedGPUTime\"=").dropFirst()
                    .compactMap { Int($0.prefix { $0.isNumber }) }
            }
            if line.contains(me), let u = usage { total += u.reduce(0, +); usage = nil }
        }
        return total
    }

    final class Steps: @unchecked Sendable {
        private var last = ANEGPU.gpuNanos()
        func step(_ name: String) {
            Thread.sleep(forTimeInterval: 2)   // the counter is not live
            let n = ANEGPU.gpuNanos()
            print(String(format: "%@ +%.2f ms (total %.2f)", name.padding(toLength: 34, withPad: " ", startingAt: 0),
                         Double(n - last) / 1e6, Double(n) / 1e6))
            last = n
        }
    }

    static func run(modelDir: URL, cache: URL, store storeURL: URL?, recording: URL?) async throws {
        let s = Steps()
        s.step("process start")
        var store: VectorStore?
        if let storeURL { store = try VectorStore(dbURL: storeURL); s.step("store open") }
        // The load's share that is the towers': a text-only engine first, let go, then the app's.
        do { _ = try await OmniEngine.loadValidated(modelDir: modelDir, keepVision: false, keepAudio: false, validateMedia: false) }
        s.step("engine load, text only")
        let engine = try await OmniEngine.loadValidated(modelDir: modelDir, validateMedia: false)
        s.step("engine load, with the towers")
        // The app's order (AppModel.applyComputeUnit right after the load): the store off the GPU
        // before the stamp's probe and the warm-ups.
        OmniCompute.offGPU = true
        _ = engine.vectorSpaceProbe("Omni vector space probe: a quiet harbor at dawn, invoices and recipes.")
        s.step("stamp probe")
        if !OmniCompute.offGPU { engine.warmText() }        // the launch's warm, as the app has it
        s.step("warm text")
        if let store { if !store.warmScan() { store.warmScanOnFirstRows() }; s.step("warm search") }
        let ok = engine.setComputeUnit(.neuralEngine, cache: cache, onPhase: { s.step("phase \($0)") })
        print("neural engine active: \(ok), offGPU \(OmniCompute.offGPU)")
        _ = engine.embedQuery("a quiet harbor at dawn")
        s.step("a query")
        _ = engine.embedTextBatch(["quarterly budget review", "a recipe for bread", "the harbor pilot"], as: .passage)
        s.step("three passages")
        let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for i in 0 ..< 8 {
            ctx.setFillColor(CGColor(red: CGFloat(i) / 8, green: 0.5, blue: 1 - CGFloat(i) / 8, alpha: 1))
            ctx.fill(CGRect(x: i * 70, y: i * 50, width: 120, height: 90))
        }
        _ = engine.embedImage(ctx.makeImage()!)
        s.step("a picture")
        if let recording { _ = engine.embedAudio(recording); s.step("a recording") }
        print("handed to the GPU: \(engine.neuralEngineFallbacks)")
    }
    /// The Apple frameworks the indexer calls on a file, one call a step: a picture's decode, a
    /// video's frames, a scanned page's render, Vision's reading of a screenshot (default device,
    /// then held to the Neural Engine).
    ///   omni-verify anegpufiles <files...>
    static func files(_ urls: [URL]) {
        let s = Steps()
        s.step("process start")
        for url in urls {
            let name = url.lastPathComponent
            switch url.pathExtension.lowercased() {
            case "mp4", "mov", "m4v":
                let f = FileExtractor.videoFrames(url)
                s.step("\(name.prefix(16)): \(f.count) frames")
            case "pdf":
                guard let doc = PDFDocument(url: url), let img = FileExtractor.renderPDFPage(doc, index: 0, maxDimension: 1568) else { continue }
                s.step("\(name.prefix(16)): page render")
                _ = ScreenText.recognize(img)
                s.step("\(name.prefix(16)): Vision, default")
                _ = read(img, ane: true)
                s.step("\(name.prefix(16)): Vision, ANE")
            default:
                guard let img = FileExtractor.loadImage(url) else { continue }
                s.step("\(name.prefix(16)): decode")
                _ = ScreenText.recognize(screenshot: url)
                s.step("\(name.prefix(16)): Vision pieces, default")
                _ = read(img, ane: true)
                s.step("\(name.prefix(16)): Vision, ANE")
            }
        }
    }

    /// ScreenText's request, its device held to the Neural Engine for every stage.
    static func read(_ image: CGImage, ane: Bool) -> Int {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        if ane, let stages = try? request.supportedComputeStageDevices {
            for (stage, devices) in stages {
                if let d = devices.first(where: { if case .neuralEngine = $0 { return true } else { return false } }) {
                    request.setComputeDevice(d, for: stage)
                }
            }
        }
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.count ?? 0
    }
}

