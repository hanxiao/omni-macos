import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import OmniKit

/// A query that arrives during a long indexing hold is handed the GPU at the next batch or chunk
/// boundary (OmniEngine.yieldToWaitingQuery), and the hold's vectors come out bit-identical to an
/// uninterrupted run. Each test first proves a hand-over happened, or it would pass vacuously.
private final class HoldResult<T>: @unchecked Sendable { var value: T?; var done: Date? }

final class QueryHandOverTests: XCTestCase {
    private func nanoEngine() async throws -> OmniEngine {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMNI_NANO_MODEL_DIR"] ?? "/private/tmp/omni-nano")
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            throw XCTSkip("Nano model not found: \(dir.path)")
        }
        return try await OmniEngine(modelDir: dir)
    }

    /// Runs `hold` on a background thread, sends `query` once it is under way, and returns the
    /// hold's result together with whether the query finished first and how many hand-overs ran.
    private func interrupt<T>(_ hold: @escaping @Sendable () -> T, query: () -> Void) -> (T, queryFirst: Bool, handOvers: Int) {
        let box = HoldResult<T>(), finished = DispatchSemaphore(value: 0)
        let before = OmniEngine.handOvers
        Thread.detachNewThread { box.value = hold(); box.done = Date(); finished.signal() }
        Thread.sleep(forTimeInterval: 0.15)
        query()
        let queryDone = Date()
        finished.wait()
        return (box.value!, queryDone < box.done!, OmniEngine.handOvers - before)
    }

    func testTextFlushHandsOverAndStaysBitIdentical() async throws {
        let engine = try await nanoEngine()
        let window = OmniEngine.indexGateWindow
        OmniEngine.indexGateWindow = Int.max   // the whole flush is ONE hold, so only a hand-over lets the query in
        defer { OmniEngine.indexGateWindow = window }
        let words = "the quarterly report shows revenue growth across every region while costs held steady".split(separator: " ")
        let batches: [[String]] = (0 ..< 24).map { b in
            (0 ..< 8).map { i in (0 ..< 300).map { words[($0 * 7 + i * 3 + b) % words.count] }.joined(separator: " ") }
        }
        engine.endInteractive()
        let reference = engine.embedTextBatches(batches, as: .passage)
        engine.endInteractive()
        nonisolated(unsafe) let e = engine
        let (interrupted, queryFirst, handOvers) = interrupt({ e.embedTextBatches(batches, as: .passage) }) {
            _ = engine.embedQuery("receipts from the dentist")
        }
        XCTAssertGreaterThan(handOvers, 0, "the query never got the GPU mid-flush; the test proves nothing")
        XCTAssertTrue(queryFirst, "the query waited out the whole flush")
        XCTAssertEqual(interrupted, reference, "a hand-over changed the flush's vectors")
    }

    func testImageCallHandsOverAndStaysBitIdentical() async throws {
        let engine = try await nanoEngine()
        guard let url = Bundle.module.url(forResource: "test_image", withExtension: "png"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw XCTSkip("test_image.png missing") }
        // One image per tower chunk, so the call has a boundary between every image.
        setenv("OMNI_IMAGE_PATCH_BUDGET", "64", 1)
        defer { unsetenv("OMNI_IMAGE_PATCH_BUDGET") }
        let raws = (0 ..< 12).map { k -> OmniVisionPreprocess.RawPatches in
            let side = 160 + 32 * k
            let crop = image.cropping(to: CGRect(x: 0, y: 0, width: min(side, image.width), height: min(side, image.height))) ?? image
            return OmniVisionPreprocess.preprocessRaw(crop)
        }
        engine.endInteractive()
        let reference = try XCTUnwrap(engine.embedImages(raws))
        engine.endInteractive()
        nonisolated(unsafe) let e = engine
        let (interrupted, _, handOvers) = interrupt({ e.embedImages(raws) }) {
            _ = engine.embedQuery("photo of a red car")
        }
        XCTAssertGreaterThan(handOvers, 0, "the query never got the GPU mid-call; the test proves nothing")
        XCTAssertEqual(try XCTUnwrap(interrupted), reference, "a hand-over changed the images' vectors")
    }

    /// INSIDE ONE FORWARD, where there is no batch or chunk to wait for the end of (LayerPace): a text
    /// batch wide enough to take most of a second, and a batch of recordings, which had no place to give
    /// way at all. The same bits as uninterrupted.
    func testAQueryGetsInBetweenTheLayersOfOneForward() async throws {
        let engine = try await nanoEngine()
        let words = "harbor invoice lantern meeting budget orchard violin glacier tenant pipeline".split(separator: " ")
        let batch = (0 ..< 160).map { i in (0 ..< 330).map { k in String(words[(i * 3 + k * 7) % words.count]) }.joined(separator: " ") }
        _ = engine.embedTextBatches([batch], as: .passage)   // the rate is learned, the kernels are compiled
        engine.endInteractive()
        nonisolated(unsafe) let e = engine
        let alone = engine.embedTextBatches([batch], as: .passage)
        let (text, first, given) = interrupt({ e.embedTextBatches([batch], as: .passage) }) { _ = engine.embedQuery("inside one forward, text") }
        XCTAssertGreaterThan(given, 0, "no hand-over happened, so nothing was tested")
        XCTAssertTrue(first, "the query waited for the whole forward")
        XCTAssertEqual(text, alone)

        guard engine.supportsAudio else { throw XCTSkip("no audio tower") }
        let frames = 3_000, bins = 128
        let mels = (0 ..< 24).map { c in (0 ..< frames * bins).map { Float(sin(Double($0 &* (c + 3)) * 0.001)) } }
        engine.endInteractive()
        let quiet = try XCTUnwrap(engine.embedAudioMelBatch(mels, frames: mels.map { _ in frames }))
        engine.endInteractive()
        let (sound, soundFirst, soundGiven) = interrupt({ e.embedAudioMelBatch(mels, frames: mels.map { _ in frames }) }) { _ = engine.embedQuery("inside one forward, sound") }
        XCTAssertGreaterThan(soundGiven, 0, "no hand-over happened in the recordings")
        XCTAssertTrue(soundFirst, "the query waited for the whole batch of recordings")
        XCTAssertEqual(sound, quiet)
    }

    /// A video segment is one forward of many frames, and one picture at a time is what the indexer sends
    /// while somebody types and when it makes a picture's tags again: each has its place to give way too.
    func testAQueryGetsInsideAVideoSegmentAndASinglePicture() async throws {
        let engine = try await nanoEngine()
        guard let url = Bundle.module.url(forResource: "test_image", withExtension: "png"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw XCTSkip("test_image.png missing") }
        func drawn(_ w: Int, _ h: Int, _ shift: Int) -> CGImage {
            let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.draw(image, in: CGRect(x: -shift, y: 0, width: w + 64, height: h))
            return c.makeImage()!
        }
        let frames = (0 ..< 32).map { drawn(1280, 720, $0 * 2) }
        _ = engine.embedVideoFrames(frames)   // the rate is learned, the kernels are compiled
        engine.endInteractive()
        let alone = try XCTUnwrap(engine.embedVideoFrames(frames))
        engine.endInteractive()
        nonisolated(unsafe) let e = engine
        // The frames are prepared on the CPU first, for as long as the build is slow: asked until one is let in.
        let before = OmniEngine.handOvers, end = Date().addingTimeInterval(30)
        let (video, first, given) = interrupt({ e.embedVideoFrames(frames) }) {
            var k = 0
            while OmniEngine.handOvers == before, Date() < end { _ = engine.embedQuery("inside one video segment \(k)"); k += 1; Thread.sleep(forTimeInterval: 0.01) }
        }
        XCTAssertGreaterThan(given, 0, "no hand-over happened in the segment")
        XCTAssertTrue(first, "the query waited for the whole segment")
        XCTAssertEqual(video, alone)

        // While somebody types: a hold a picture, and a hand-over inside it.
        let raws = (0 ..< 16).map { OmniVisionPreprocess.preprocessRaw(drawn(1600, 1200, $0 * 4)) }
        engine.noteInteractive()
        let typed = try XCTUnwrap(engine.embedImages(raws))
        engine.noteInteractive()
        let (pictures, _, pictureGiven) = interrupt({ e.embedImages(raws) }) {
            for k in 0 ..< 6 { _ = engine.embedQuery("inside one picture \(k)") }
        }
        XCTAssertGreaterThan(pictureGiven, 0, "no hand-over happened inside a picture")
        XCTAssertEqual(try XCTUnwrap(pictures), typed)
    }

    /// The engine's query-vector cache (OmniEngine.cachedQueryVector): a repeat is the same vector
    /// without a forward, the LRU keeps a re-used query past 256 others, and a vector computed
    /// before an encoder swap is refused.
    func testQueryVectorsAreKeptAndShared() async throws {
        let engine = try await nanoEngine()
        let q = "receipts from the dentist"
        XCTAssertNil(engine.cachedQueryVector(q))
        let first = engine.embedQuery(q)
        XCTAssertEqual(engine.cachedQueryVector(q), first, "embedQuery did not keep its vector")
        XCTAssertEqual(engine.embedQuery(q), first)
        // LRU: touched before 256 others arrive, it survives; an untouched one does not.
        let gen = engine.encoderGeneration
        engine.rememberQueryVector("cold", [1, 0], since: gen)
        for i in 0 ..< 255 {
            if i == 100 { _ = engine.cachedQueryVector(q) }
            engine.rememberQueryVector("filler \(i)", [Float(i), 1], since: gen)
        }
        XCTAssertNotNil(engine.cachedQueryVector(q), "a re-used query was evicted")
        XCTAssertNil(engine.cachedQueryVector("cold"), "the cache grew past its cap")
        engine.rememberQueryVector("stale", [0, 1], since: gen - 1)
        XCTAssertNil(engine.cachedQueryVector("stale"), "a vector from an older encoder was kept")
    }
}
