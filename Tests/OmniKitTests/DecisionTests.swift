import CryptoKit
import MLX
import Network
import XCTest
@testable import OmniKit

/// The decision model without its weights: the prompt and the answers held to what the checkpoint's
/// own code gives (Tools/decision/fixture.py), what a malformed request is told, and the download.
/// The model itself is checked by `decision-verify ref` (docs/DECISION.md).
final class DecisionTests: XCTestCase {
    private struct Case { let request: DecisionRequest; let questions: [[String: Any]] }

    private func cases() throws -> [Case] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "decision_fixtures", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try XCTUnwrap(root["cases"] as? [[String: Any]]).map { c in
            Case(request: try DecisionRequest(DecisionJSON(parsing: try XCTUnwrap(c["body"] as? String))),
                 questions: try XCTUnwrap(c["questions"] as? [[String: Any]]))
        }
    }

    func testThePromptIsTheOfficialText() throws {
        for c in try cases() {
            XCTAssertEqual(c.request.questions.map(\.id), c.questions.map { $0["id"] as? String })
            for (q, want) in zip(c.request.questions, c.questions) {
                let text = DecisionPrompt.head(c.request.state) + DecisionPrompt.tail(q)
                // Scalars: String equality would take two spellings of one character for the same.
                XCTAssertTrue(text.unicodeScalars.elementsEqual(try XCTUnwrap(want["prompt"] as? String).unicodeScalars), "\(q.id)")
            }
        }
    }

    func testTheAnswersAreTheOfficialOnes() throws {
        for c in try cases() {
            for (q, want) in zip(c.request.questions, c.questions) {
                let scores = try XCTUnwrap(want["scores"] as? [NSNumber]).map(\.floatValue)
                let ours = DecisionAnswer(q, scores: scores, temperature: try XCTUnwrap(want["temperature"] as? Double)).json
                let official = try XCTUnwrap(want["answer"] as? [String: Any])
                let got = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ours.dump().utf8)) as? [String: Any])
                XCTAssertEqual(Set(got.keys).subtracting(["margin"]), Set(official.keys), q.id)
                for (key, value) in official {
                    if let want = value as? Double { XCTAssertEqual(try XCTUnwrap(got[key] as? Double), want, accuracy: 2e-6, "\(q.id).\(key)") }
                    if let want = value as? String { XCTAssertEqual(got[key] as? String, want) }
                }
                if let want = official["probabilities"] as? [String: Double] {
                    let p = try XCTUnwrap(got["probabilities"] as? [String: Double])
                    XCTAssertEqual(Set(p.keys), Set(want.keys))
                    for (k, v) in want { XCTAssertEqual(try XCTUnwrap(p[k]), v, accuracy: 2e-6) }
                }
            }
        }
    }

    func testJSONKeepsOrderAndWritesNumbersAsPython() throws {
        let text = #"{"z":1,"a":[1.50,-0,1e5,1E+16,1e-5,0.0001,-2.5e-7,12345678901234567890],"z":"\u00e9\ud83d\ude00\n"}"#
        XCTAssertEqual(try DecisionJSON(parsing: text).dump(),
                       #"{"z":"é😀\n","a":[1.5,0,100000.0,1e+16,1e-05,0.0001,-2.5e-07,12345678901234567890]}"#)
        for bad in ["", "{", "[1,]", "{\"a\" 1}", "01", "1.", "\"a", "\"\\x\"", "nul", "{} {}", "[1e999]", String(repeating: "[", count: 5000)] {
            XCTAssertThrowsError(try DecisionJSON(parsing: bad), bad)
        }
    }

    func testAMalformedRequestSaysWhatToChange() throws {
        for (body, says) in [
            (#"[]"#, "JSON object"), (#"{"questions":{"q":{"type":"noul"}}}"#, "`state` is missing"),
            (#"{"state":1,"questions":{"q":{"type":"noul"}}}"#, "`state` is a string"),
            (#"{"state":"s"}"#, "`questions`"), (#"{"state":"s","questions":{}}"#, "at least one"),
            (#"{"state":"s","questions":{"q":{"type":"yes"}}}"#, "choice, noul or score"),
            (#"{"state":"s","questions":{"q":{"type":"choice"}}}"#, "criteria"),
            (#"{"state":"s","questions":{"q":{"type":"choice","criteria":["a"]}}}"#, "an object of option"),
            (#"{"state":"s","questions":{"q":{"type":"score","criteria":["a"]}}}"#, "2 to 10"),
            (#"{"state":"s","questions":{"q":{"type":"noul","criteria":{"yes":"a"}}}}"#, "not \"yes\""),
            (#"{"state":"s","questions":{"q":{"type":"noul","instruction":"a"}}}"#, "unknown field `instruction`"),
            (#"{"state":"s","assets":{},"questions":{"q":{"type":"noul"}}}"#, "unknown field `assets`"),
        ] {
            XCTAssertThrowsError(try DecisionRequest(DecisionJSON(parsing: body)), body) {
                XCTAssertTrue(($0 as? DecisionRequest.Invalid)?.message.contains(says) ?? false, "\(body): \($0)")
            }
        }
        let many = DecisionJSON.object((0 ..< 129).map { ("q\($0)", .object([("type", .string("noul"))])) })
        XCTAssertThrowsError(try DecisionRequest(.object([("state", .string("s")), ("questions", many)])))
    }

    /// A kept state stands for another one's beginning only while its sliding layers still hold the
    /// whole window before the place it is cut at.
    func testAKeptStateIsReusedAsFarAsItsWindowReaches() {
        func prefix(_ count: Int, holding held: Int) -> DecisionModel.Prefix {
            let a = MLXArray.zeros([1, 1, held, 1])
            return DecisionModel.Prefix(ids: (0 ..< Int32(count)).map { $0 }, kv: [DecisionModel.KV(keys: a, values: a)])
        }
        func other(sharing n: Int) -> [Int32] { (0 ..< Int32(n)).map { $0 } + [-1, -2, -3] }
        let long = prefix(3000, holding: DecisionModel.window - 1 + DecisionModel.Prefix.slack)
        XCTAssertEqual(long.reach((0 ..< 5000).map { Int32($0) }), 3000)
        XCTAssertEqual(long.reach(other(sharing: 3000 - DecisionModel.Prefix.slack)), 3000 - DecisionModel.Prefix.slack)
        XCTAssertEqual(long.reach(other(sharing: 3000 - DecisionModel.Prefix.slack - 1)), 0)
        XCTAssertEqual(prefix(900, holding: 900).reach(other(sharing: 10)), 10)
        let cut = long.cut(to: 2950)
        XCTAssertEqual(cut.ids.count, 2950)
        XCTAssertEqual(cut.kv[0].keys.dim(2), DecisionModel.window - 1 + DecisionModel.Prefix.slack - 50)
        XCTAssertTrue(long.cut(to: 0).kv.isEmpty)
    }

    // MARK: - The download

    func testTheDownloadChecksResumesAndReplaces() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omni-decision-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let shards = ["model-00001.safetensors": Data(repeating: 1, count: 5000), "model-00002.safetensors": Data(repeating: 2, count: 3000)]
        func manifest(_ shards: [String: Data]) -> Data {
            let files = shards.sorted { $0.key < $1.key }.map { name, d in
                #"{"name":"\#(name)","bytes":\#(d.count),"sha256":"\#(SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined())"}"#
            }
            return Data(#"{"format":"omni-decision-1","bytes":8000,"temperatures":{"choice":1},"files":[\#(files.joined(separator: ","))]}"#.utf8)
        }
        func run() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DecisionStub.self]
            try await DecisionModelDownloader(configuration: config).download(to: dir) { _ in }
        }
        // The second shard arrives damaged: refused, not installed, and the first one kept.
        DecisionStub.serve([DecisionModelCatalog.manifestFile: manifest(shards), "model-00001.safetensors": shards["model-00001.safetensors"]!,
                            "model-00002.safetensors": Data(repeating: 9, count: 3000)])
        do { try await run(); XCTFail("a damaged shard was accepted") } catch { XCTAssertTrue("\(error)".contains("damaged"), "\(error)") }
        XCTAssertFalse(DecisionModelCatalog.isInstalled(at: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model-00002.safetensors").path))
        // Again, whole: only what is missing is fetched.
        DecisionStub.serve(shards.merging([DecisionModelCatalog.manifestFile: manifest(shards)]) { a, _ in a })
        try await run()
        XCTAssertTrue(DecisionModelCatalog.isInstalled(at: dir))
        XCTAssertEqual(DecisionStub.asked, [DecisionModelCatalog.manifestFile, "model-00002.safetensors"])
        // Cut short on disk: not an install.
        try Data(repeating: 1, count: 4999).write(to: dir.appendingPathComponent("model-00001.safetensors"))
        XCTAssertFalse(DecisionModelCatalog.isInstalled(at: dir))
        // A missing asset is an error, not a page saved as weights.
        DecisionStub.serve([DecisionModelCatalog.manifestFile: manifest(shards)])
        do { try await run(); XCTFail("a 404 was accepted") } catch { XCTAssertEqual(error.localizedDescription, "HTTP 404") }
    }

    /// A connection that drops within a file goes on where it stopped.
    func testADroppedConnectionGoesOn() async throws {
        let body = Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        let server = try DroppingServer(body, drops: 2)
        defer { server.stop() }
        let file = try await ReleaseDownloader(configuration: .ephemeral).downloadOne(server.url)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try Data(contentsOf: file), body)
        XCTAssertEqual(server.starts.count, 3)
        XCTAssertEqual(server.starts.first, 0)
        XCTAssertTrue(server.starts.dropFirst().allSatisfy { $0 > 0 }, "\(server.starts)")
    }

    func testTheAssetsAreNamedForTheRelease() {
        XCTAssertEqual(DecisionModelCatalog.assetURL("omni-decision.json")?.absoluteString,
                       "https://github.com/hanxiao/omni-macos/releases/download/decision-weights-v1/jina-decision-v1-q4-mlx-omni-decision.json")
    }
}

/// The release, in memory.
private final class DecisionStub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var files: [String: Data] = [:]
    nonisolated(unsafe) private static var requests: [String] = []
    static var asked: [String] { lock.withLock { requests } }
    static func serve(_ f: [String: Data]) { lock.withLock { files = f; requests = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let asset = request.url!.lastPathComponent
        let name = String(asset.dropFirst("jina-decision-v1-q4-mlx-".count))
        let body = Self.lock.withLock { Self.requests.append(name); return Self.files[name] }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data("not found".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// A file over HTTP on this Mac, whose first `drops` answers break off a third of the way on.
private final class DroppingServer: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var asked: [Int] = []
    var starts: [Int] { lock.withLock { asked } }
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/file")! }

    init(_ body: Data, drops: Int) throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                guard let self, let data else { return }
                let head = String(decoding: data, as: UTF8.self).lowercased()
                let from = head.range(of: "range: bytes=").flatMap { Int(head[$0.upperBound...].prefix { $0.isNumber }) } ?? 0
                let nth = self.lock.withLock { self.asked.append(from); return self.asked.count }
                var out = Data("""
                    HTTP/1.1 \(from > 0 ? "206 Partial Content" : "200 OK")\r
                    Content-Length: \(body.count - from)\r
                    Accept-Ranges: bytes\r
                    ETag: "one"\r
                    \(from > 0 ? "Content-Range: bytes \(from)-\(body.count - 1)/\(body.count)\r\n" : "")Connection: close\r
                    \r

                    """.utf8)
                out += nth <= drops ? body[from ..< min(body.count, from + body.count / 3)] : body[from...]
                c.send(content: out, completion: .contentProcessed { _ in
                    // The client reads what was sent before the end of the connection reaches it.
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { c.cancel() }
                })
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    func stop() { listener.cancel() }
}
