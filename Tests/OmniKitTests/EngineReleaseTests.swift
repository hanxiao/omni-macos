import CoreGraphics
import MLX
import XCTest
@testable import OmniKit

/// An engine that is let go lets go of its weights. A model that is loaded again (a part of it fetched, a tower on or off, the
/// other size) otherwise stays beside the new one, all of its file mapped. What is mapped is asked of the kernel: the bytes under
/// arrays (`omniMappedModelBytes`) fell to nothing while the files stayed.
final class EngineReleaseTests: XCTestCase {
    /// How much of the files under `dir` this process has mapped.
    private func mapped(under dir: String) -> Int {
        var at: UInt64 = 0, total = 0
        var info = proc_regionwithpathinfo()
        while proc_pidinfo(getpid(), PROC_PIDREGIONPATHINFO, at, &info, Int32(MemoryLayout<proc_regionwithpathinfo>.size)) > 0 {
            let path = withUnsafeBytes(of: &info.prp_vip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if path.hasPrefix(dir) { total += Int(info.prp_prinfo.pri_size) }
            at = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
        }
        return total
    }

    private func left(validated: Bool = false, _ use: (OmniEngine) throws -> Void) async throws -> Int {
        guard let dir = ProcessInfo.processInfo.environment["OMNI_MAPPED_MODEL_DIR"] else { throw XCTSkip("OMNI_MAPPED_MODEL_DIR: a v5.1 model, whose weights are mapped") }
        guard let real = realpath(dir, nil) else { throw XCTSkip("no \(dir)") }
        defer { free(real) }
        let files = String(cString: real)
        let before = omniMappedModelBytes(), were = mapped(under: files)
        let url = URL(fileURLWithPath: dir)
        var engine: OmniEngine? = validated ? try await OmniEngine.loadValidated(modelDir: url) : try await OmniEngine(modelDir: url)
        XCTAssertGreaterThan(omniMappedModelBytes(), before + 100_000_000, "the weights are mapped, or this proves nothing")
        XCTAssertGreaterThan(mapped(under: files), were + 100_000_000, "and the kernel says so")
        try use(engine!)
        engine = nil
        MLX.Memory.clearCache()
        XCTAssertEqual(omniMappedModelBytes(), before)
        return (mapped(under: files) - were) / 1_000_000
    }

    func testAFileIsUnmappedWithTheLastArrayOverIt() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("engine-release-\(UUID().uuidString).safetensors")
        defer { try? FileManager.default.removeItem(at: url) }
        var header = Data(#"{"a":{"dtype":"F16","shape":[4,8],"data_offsets":[0,64]}}"#.utf8)
        while (header.count + 8) % 64 != 0 { header.append(0x20) }
        var file = withUnsafeBytes(of: UInt64(header.count).littleEndian) { Data($0) } + header
        file.append(contentsOf: [UInt8](repeating: 0, count: 64))
        try file.write(to: url)
        weak var left: ModelFile?
        try autoreleasepool {
            guard let f = ModelFile(url) else { throw XCTSkip("the temporary folder is on a volume that is not mapped") }
            left = f
            var a = f.array("a", .float16)
            XCTAssertEqual(a?.sum().item(Float.self), 0)
            a = nil
        }
        // The command buffer that read it lets go of it on a thread of Metal's.
        for _ in 0 ..< 200 where left != nil { usleep(10_000) }
        XCTAssertNil(left)
    }

    /// Replaced while it is at work, as a setting does it: what is running ends on the old weights, its vectors the same.
    func testReplacedWhileOthersEmbed() async throws {
        guard let dir = ProcessInfo.processInfo.environment["OMNI_MAPPED_MODEL_DIR"] else { throw XCTSkip("OMNI_MAPPED_MODEL_DIR") }
        let url = URL(fileURLWithPath: dir), texts = (0 ..< 24).map { "harbour note \($0): " + String(repeating: "the boats come in at dusk. ", count: 1 + $0 % 7) }
        var engine: OmniEngine? = try await OmniEngine(modelDir: url)
        let want = engine!.embedTextBatches([texts], as: .passage)[0]
        for round in 0 ..< 8 {
            let work = (0 ..< 4).map { _ in Task.detached { [engine] in engine!.embedTextBatches([texts], as: .passage)[0] } }
            engine = try await OmniEngine(modelDir: url)   // the old one is now only what the work holds
            for w in work {
                let got = await w.value
                XCTAssertEqual(got.count, want.count)
                for (a, b) in zip(got, want) { XCTAssertGreaterThan(zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }, 0.9999, "round \(round)") }
            }
        }
        _ = engine
    }

    func testLoadedAlone() async throws { let n = try await left { _ in }; XCTAssertEqual(n, 0) }
    func testAfterText() async throws { let n = try await left { $0.warmText() }; XCTAssertEqual(n, 0) }
    func testAfterAQueryGraphNobodyEvaluated() async throws { let n = try await left { _ = $0.queryVectorGraph("a query") }; XCTAssertEqual(n, 0) }
    func testAfterTheLabels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-release-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let n = try await left { e in
            XCTAssertTrue(OmniTagger.buildCache(labels: ["harbour", "invoice", "cat"], embedder: e, to: dir, isCancelled: { false }))
            guard let t = OmniTagger(cacheURL: dir, dim: e.dim) else { return XCTFail("no tagger") }
            _ = e.seedTaggerPrior(t); e.tagger = t
        }
        XCTAssertEqual(n, 0)
    }
    func testAfterTheSelfTest() async throws { let n = try await left(validated: true) { _ in }; XCTAssertEqual(n, 0) }
}
