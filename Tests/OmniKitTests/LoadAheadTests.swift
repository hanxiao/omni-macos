import XCTest
@testable import OmniKit

/// A load begun ahead of the app's asking for it (OmniEngine.loadAhead): the next load takes it
/// once, only when it asks for the same, and answers as a load of its own.
final class LoadAheadTests: XCTestCase {
    private func nano() throws -> URL {
        guard let dir = ProcessInfo.processInfo.environment["OMNI_NANO_MODEL_DIR"], FileManager.default.fileExists(atPath: dir) else {
            throw XCTSkip("OMNI_NANO_MODEL_DIR not set")
        }
        return URL(fileURLWithPath: dir)
    }

    private func textOnly(_ dir: URL) async throws -> OmniEngine {
        try await OmniEngine.loadValidated(modelDir: dir, keepVision: false, keepAudio: false)
    }

    func testALoadTakesTheLoadBegunForItOnce() async throws {
        let dir = try nano()
        OmniEngine.discardLoadAhead()
        let own = try await textOnly(dir)
        let before = OmniEngine.loadsAheadTaken
        OmniEngine.loadAhead { .init(modelDir: dir, keepVision: false, keepAudio: false) }
        // The same directory written another way is the same request.
        let early = try await textOnly(dir.appendingPathComponent("../\(dir.lastPathComponent)"))
        XCTAssertEqual(OmniEngine.loadsAheadTaken, before + 1, "the load did not take the one begun for it")
        let next = try await textOnly(dir)
        XCTAssertEqual(OmniEngine.loadsAheadTaken, before + 1, "a load begun ahead is handed over once")
        XCTAssertFalse(next === early)
        for text in ["tax checklist", "Rechnung INV-2014 für den Messeauftritt", "東京の旅程 3 日目"] {
            let a = own.embedText(text, as: .query), b = early.embedText(text, as: .query)
            XCTAssertEqual(a.count, b.count)
            XCTAssertGreaterThan(zip(a, b).map(*).reduce(0, +), 0.9999, "the same query, another vector")
        }
    }

    /// A load begun for other towers, for a directory that does not load, or for nothing is not
    /// what a load returns, and a discarded one is not taken.
    func testALoadBegunForSomethingElseIsNotTaken() async throws {
        let dir = try nano()
        OmniEngine.discardLoadAhead()
        let before = OmniEngine.loadsAheadTaken

        // Other towers: the engine begun ahead has no audio tower, the one asked for does.
        OmniEngine.loadAhead { .init(modelDir: dir, keepVision: false, keepAudio: false) }
        let audio = try await OmniEngine.loadValidated(modelDir: dir, keepVision: false, keepAudio: true)
        XCTAssertTrue(audio.supportsAudio, "the load returned the engine begun for other towers")
        XCTAssertFalse(audio.supportsImages)

        // The media self-test is part of the request: a load that skipped it is not one that ran it.
        OmniEngine.loadAhead { .init(modelDir: dir, keepVision: false, keepAudio: false, validateMedia: false) }
        _ = try await textOnly(dir)

        // A directory with no model: the load begun ahead fails, and the one asked for is its own.
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("omni-ahead-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        OmniEngine.loadAhead { .init(modelDir: empty, keepVision: false, keepAudio: false) }
        _ = try await textOnly(dir)
        OmniEngine.loadAhead { .init(modelDir: empty, keepVision: false, keepAudio: false) }
        do {
            _ = try await textOnly(empty)
            XCTFail("a directory with no model loaded")
        } catch {}

        // Nothing to load, and a load discarded before anyone asked.
        OmniEngine.loadAhead { nil }
        _ = try await textOnly(dir)
        OmniEngine.loadAhead { .init(modelDir: dir, keepVision: false, keepAudio: false) }
        OmniEngine.discardLoadAhead()
        _ = try await textOnly(dir)
        XCTAssertEqual(OmniEngine.loadsAheadTaken, before, "a load begun for something else, or discarded, was taken")

        // Options the load begun ahead does not carry: a cache cap, another number of attempts.
        OmniEngine.loadAhead { .init(modelDir: dir, keepVision: false, keepAudio: false) }
        _ = try await OmniEngine.loadValidated(modelDir: dir, keepVision: false, keepAudio: false, maxAttempts: 2)
        XCTAssertEqual(OmniEngine.loadsAheadTaken, before)
    }
}
