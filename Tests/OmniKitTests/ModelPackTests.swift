import MLX
import XCTest
@testable import OmniKit

/// A model comes out of its pack bit for bit, in two parts that are the one, and a damaged one not at all.
final class ModelPackTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private func at(_ n: String) -> URL { dir.appendingPathComponent(n) }

    /// 16-bit numbers as weights are: a narrow spread, so the high byte repeats itself.
    private func weights(_ n: Int, _ seed: UInt64) -> Data {
        var s = seed
        return Data((0 ..< n).flatMap { _ -> [UInt8] in
            s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return [UInt8(truncatingIfNeeded: s >> 40), 0x3C + UInt8(truncatingIfNeeded: (s >> 60) & 3)]
        })
    }

    func testEveryByteComesBack() throws {
        let cases: [(String, Data, Int)] = [
            ("weights", weights(5_000_001, 3), 2), ("a block to the byte", weights(2 << 20, 5), 2), ("odd", weights(70_000, 7) + [9], 2),
            ("text", Data(String(repeating: "{\"id\": 12, \"content\": \"the\"},", count: 9_000).utf8), 1), ("nothing", Data(), 2), ("a byte", Data([1]), 2)]
        for (what, body, lanes) in cases {
            try body.write(to: at("f"))
            try ModelPack.pack(at("f"), to: at("p"), lanes: lanes)
            try ModelPack.unpack(at("p"), to: at("back"))
            XCTAssertEqual(try Data(contentsOf: at("back")), body, what)
        }
        try weights(1_000_000, 11).write(to: at("f"))
        try ModelPack.pack(at("f"), to: at("p"))
        XCTAssertLessThan(try Data(contentsOf: at("p")).count, 1_500_000, "weights did not get shorter")
    }

    func testADamagedPackLeavesNothing() throws {
        let body = weights(3_000_000, 1)
        try body.write(to: at("f"))
        try ModelPack.pack(at("f"), to: at("p"))
        let whole = try Data(contentsOf: at("p"))
        var bent = whole; bent[whole.count / 2] ^= 0x10
        func headed(_ json: String) -> Data { Data("OMNIPCK1".utf8) + withUnsafeBytes(of: UInt32(json.utf8.count).littleEndian) { Data($0) } + Data(json.utf8) }
        let lies = [#"{"bytes":8,"sha256":"","block":4194304,"lanes":2,"sizes":[-40,40]}"#, #"{"bytes":-1,"sha256":"","block":4,"lanes":2,"sizes":[]}"#,
                    #"{"bytes":9223372036854775807,"sha256":"","block":4,"lanes":2,"sizes":[]}"#, #"{"bytes":8,"sha256":"","block":0,"lanes":0,"sizes":[]}"#]
        for (what, d) in [("a bit", bent), ("cut short", whole.dropLast(100)), ("another file", body), ("empty", Data())] + lies.map { ($0, headed($0)) } {
            try d.write(to: at("p"))
            XCTAssertThrowsError(try ModelPack.unpack(at("p"), to: at("back")), what)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["f", "p"], what)
        }
    }

    private func model() throws -> [String: MLXArray] {
        let w: [String: MLXArray] = [
            "language_model.embed_tokens.weight": MLXArray(0 ..< 6_400, [100, 64]).asType(.bfloat16), "language_model.norm.weight": MLXArray(0 ..< 7).asType(.bfloat16),
            "vision_tower.blocks.0.weight": MLXArray(0 ..< 99, [9, 11]).asType(.float16),
            "audio_tower.conv1.weight": MLXArray(0 ..< 4_096, [64, 64]).asType(.bfloat16), "audio_projector.weight": MLXArray(0 ..< 21, [3, 7]).asType(.bfloat16)]
        try save(arrays: w, metadata: ["format": "mlx", "omni": "retrieval-lora-merged"], url: at("one.safetensors"))
        return w
    }

    func testTheTwoPartsAreTheOne() throws {
        let w = try model()
        try ModelParts.split(at("one.safetensors"), into: dir)
        let (a, meta) = try loadArraysAndMetadata(url: at(ModelParts.model)), b = try loadArrays(url: at(ModelParts.audio))
        XCTAssertEqual(meta["omni"], "retrieval-lora-merged")
        XCTAssertEqual(Set(b.keys), ["audio_tower.conv1.weight", "audio_projector.weight"])
        XCTAssertEqual(a.count + b.count, w.count)
        for (k, v) in a.merging(b, uniquingKeysWith: { x, _ in x }) {
            XCTAssertEqual(v.dtype, w[k]!.dtype, k); XCTAssertEqual(v.shape, w[k]!.shape, k)
            XCTAssertTrue(arrayEqual(v, w[k]!).item(Bool.self), k)
        }
        // Mapped where they lie, both files.
        for (f, k) in [(ModelParts.model, "language_model.embed_tokens.weight"), (ModelParts.audio, "audio_tower.conv1.weight")] {
            let there = try XCTUnwrap(ModelFile(at(f))?.array(k, .bfloat16), k)
            XCTAssertTrue(arrayEqual(there, w[k]!).item(Bool.self), k)
        }
    }

    /// A new install's download, a file short of sound, then the sound; either cut off and gone on with.
    func testTheDownloadComesInTwoParts() async throws {
        _ = try model()
        let made = dir.appendingPathComponent("release", isDirectory: true), dest = dir.appendingPathComponent("installed", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        try ModelParts.split(at("one.safetensors"), into: made)
        try Data(String(repeating: "{\"a\": 1} ", count: 5_000).utf8).write(to: made.appendingPathComponent("tokenizer.json"))
        var files: [String: Data] = ["/nano-config.json": Data("{}".utf8), "/nano-tokenizer_config.json": Data("{}".utf8)], packs: [String: Int64] = [:]
        for (f, lanes) in [(ModelParts.model, 2), (ModelParts.audio, 2), ("tokenizer.json", 1)] {
            try ModelPack.pack(made.appendingPathComponent(f), to: at("p"), lanes: lanes)
            files["/nano-\(f).pack"] = try Data(contentsOf: at("p"))
            packs[f] = Int64(files["/nano-\(f).pack"]!.count)
        }
        files["/nano-omni-model.json"] = try JSONEncoder().encode(ModelDownloader.Manifest(packs: packs))
        let server = try RangeServer(files, drops: 3)
        defer { server.stop() }
        let was = ModelDownloader.releaseBase
        ModelDownloader.releaseBase = String(server.url("").absoluteString)
        defer { ModelDownloader.releaseBase = was }

        nonisolated(unsafe) var last: ReleaseDownloader.Progress?
        try await ModelDownloader(configuration: .ephemeral).download(variant: .nano, to: dest) { last = $0 }
        XCTAssertEqual(last?.received, packs["model.safetensors"]! + packs["tokenizer.json"]!)
        XCTAssertEqual(last?.total, last?.received)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted(),
                       ["config.json", "model.safetensors", "omni-model.json", "tokenizer.json", "tokenizer_config.json"])
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: dest.path + "/model.safetensors", andPath: made.path + "/model.safetensors"))
        XCTAssertFalse(server.asked.contains { $0.path.contains("audio") }, "the part for sound came unasked")
        XCTAssertTrue(try WeightStore(modelDir: dest, mapsTokens: false).weights.keys.allSatisfy { !$0.hasPrefix("audio") })

        try await ModelDownloader(configuration: .ephemeral).downloadAudio(variant: .nano, to: dest) { last = $0 }
        XCTAssertEqual(last?.total, packs["audio.safetensors"])
        XCTAssertEqual(try WeightStore(modelDir: dest, mapsTokens: false).weights.count, 5)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dest.path).contains { $0.hasSuffix(".pack") || $0.hasSuffix(".partial") })
    }
}
