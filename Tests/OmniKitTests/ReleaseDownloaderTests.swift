import CryptoKit
import Network
import XCTest
@testable import OmniKit

/// The transport under the three models' downloads: a file goes on where it stopped, whatever stopped
/// it, and never from bytes that are not its own.
final class ReleaseDownloaderTests: XCTestCase {
    private var dir: URL!
    private let body = Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("omni-release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func downloader() -> ReleaseDownloader { ReleaseDownloader(configuration: .ephemeral) }
    private func whole(_ name: String = "file") throws -> Data { try Data(contentsOf: dir.appendingPathComponent(name)) }
    private var left: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".partial") } }

    /// Stops `d` once `bytes` have come.
    private func cancel(_ d: ReleaseDownloader, after bytes: Int64) throws {
        try d.expect(Int64(body.count), at: dir) { [weak d] p in if p.received >= bytes { d?.cancel() } }
    }

    func testADroppedConnectionGoesOn() async throws {
        let server = try RangeServer(["/file": body], drops: 2)
        defer { server.stop() }
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), body)
        XCTAssertEqual(server.starts.count, 3)
        XCTAssertEqual(server.starts.first, 0)
        XCTAssertTrue(server.starts.dropFirst().allSatisfy { $0 > 0 }, "\(server.starts)")
        XCTAssertEqual(left, [])
    }

    /// Cancel, and another downloader later - the app quit and opened again.
    func testACancelledDownloadGoesOnInAnotherRun() async throws {
        let server = try RangeServer(["/file": body], pace: 100_000)
        defer { server.stop() }
        let first = downloader()
        try cancel(first, after: 500_000)
        do { try await first.fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false }); XCTFail("not cancelled") }
        catch { XCTAssertEqual((error as? URLError)?.code, .cancelled) }
        let kept = ReleaseDownloader.bytesThere("file", in: dir)
        XCTAssertGreaterThanOrEqual(kept, 500_000)
        XCTAssertLessThan(kept, Int64(body.count))

        let second = downloader()
        nonisolated(unsafe) var shown: [Int64] = []
        try second.expect(Int64(body.count), at: dir) { shown.append($0.received) }
        try await second.fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), body)
        XCTAssertEqual(server.starts, [0, Int(kept)])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(shown.first), kept, "the bar started from empty")
        XCTAssertEqual(shown.last, Int64(body.count))
        XCTAssertEqual(left, [])
    }

    /// The asset was published again in between: its first bytes are not kept under the new one's.
    func testAnAssetPublishedAgainStartsOver() async throws {
        let server = try RangeServer(["/file": body], pace: 100_000)
        defer { server.stop() }
        let first = downloader()
        try cancel(first, after: 500_000)
        try? await first.fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        let next = Data(body.reversed())
        server.publish(["/file": next], tag: "\"two\"")
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), next)
    }

    /// A server with no ranges sends the whole of it again, and it is written from the start.
    func testAServerWithoutRangesSendsItWhole() async throws {
        let server = try RangeServer(["/file": body], drops: 1, ranges: false)
        defer { server.stop() }
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), body)
    }

    /// A file in parts goes on inside the part it stopped in, and knows another source's bytes from its own.
    func testAFileInPartsGoesOnInsideAPart() async throws {
        let size = 1_200_000
        let parts = ["/p1": body[0 ..< size], "/p2": body[size ..< 2 * size], "/p3": body[(2 * size)...]].mapValues { Data($0) }
        let server = try RangeServer(parts.merging(["/other": Data(body.reversed())]) { a, _ in a }, pace: 100_000)
        defer { server.stop() }
        let urls = ["/p1", "/p2", "/p3"].map { server.url($0) }
        func fetch(_ d: ReleaseDownloader) async throws {
            try await d.fetch("file", from: urls, partBytes: Int64(size), bytes: Int64(body.count), into: dir, complete: { _ in false })
        }
        let first = downloader()
        try cancel(first, after: Int64(size) + 300_000)
        try? await fetch(first)
        let kept = Int(ReleaseDownloader.bytesThere("file", in: dir))
        XCTAssertGreaterThan(kept, size)
        XCTAssertLessThan(kept, 2 * size)
        try await fetch(downloader())
        XCTAssertEqual(try whole(), body)
        XCTAssertEqual(server.asked.suffix(2).map { "\($0.path) \($0.from)" }, ["/p2 \(kept - size)", "/p3 0"])

        // The other copy's first half is there: none of it is taken for this one's.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("file"))
        let other = downloader()
        try cancel(other, after: Int64(size) + 300_000)
        try? await other.fetch("file", from: [server.url("/other")], into: dir, complete: { _ in false })
        XCTAssertGreaterThan(ReleaseDownloader.bytesThere("file", in: dir), Int64(size))
        try await fetch(downloader())
        XCTAssertEqual(try whole(), body)
    }

    /// Killed after the last byte and before the file took its place.
    func testAFileThatIsAllThereIsNotFetchedAgain() async throws {
        let server = try RangeServer(["/file": body])
        defer { server.stop() }
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        let partial = dir.appendingPathComponent("file.partial")
        // The state as it was then: the bytes, under the origin a transfer leaves on them.
        let first = downloader()
        try FileManager.default.removeItem(at: dir.appendingPathComponent("file"))
        do {
            try await first.fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false }, check: { url in
                try FileManager.default.copyItem(at: url, to: url.appendingPathExtension("copy"))
            })
        }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("file"))
        try FileManager.default.moveItem(at: partial.appendingPathExtension("copy"), to: partial)
        let asked = server.sent
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), body)
        XCTAssertEqual(server.sent, asked, "sent again")
    }

    func testABusyServerIsAskedAgainAndAMissingFileIsNot() async throws {
        let server = try RangeServer(["/file": body], busy: 2)
        defer { server.stop() }
        try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false })
        XCTAssertEqual(try whole(), body)
        let before = server.asked.count
        do { try await downloader().fetch("gone", from: [server.url("/gone")], into: dir, complete: { _ in false }); XCTFail("a 404 was accepted") }
        catch { XCTAssertEqual(error.localizedDescription, "HTTP 404") }
        XCTAssertEqual(server.asked.count, before + 1)
        XCTAssertEqual(left, [], "an empty partial file was left")
    }

    /// Damaged bytes are refused, and not gone on from.
    func testADamagedFileIsRefusedAndDropped() async throws {
        let server = try RangeServer(["/file": body])
        defer { server.stop() }
        do {
            try await downloader().fetch("file", from: [server.url("/file")], into: dir, complete: { _ in false },
                                         check: { _ in throw OmniError.model("damaged") })
            XCTFail("accepted")
        } catch { XCTAssertTrue("\(error)".contains("damaged")) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testADiskThatCannotHoldItIsSaidBeforeItStarts() {
        XCTAssertThrowsError(try downloader().expect(1 << 60, missing: 1 << 60, at: dir) { _ in }) {
            XCTAssertTrue("\($0)".contains("free on this disk"), "\($0)")
        }
    }
}

/// Files over HTTP on this Mac, with ranges, as a release's storage serves them.
private final class RangeServer: @unchecked Sendable {
    struct Request { let path: String; let from: Int }
    private let listener: NWListener
    private let lock = NSLock()
    private var files: [String: Data], tag = "\"one\""
    private var requests: [Request] = [], bodyBytes = 0
    /// The first `drops` answers break off a third of the way on, the first `busy` are a 503; `pace`:
    /// bytes a send, a hundredth of a second apart.
    private var drops: Int, busy: Int
    private let ranges: Bool, pace: Int?
    var asked: [Request] { lock.withLock { requests } }
    var starts: [Int] { asked.map(\.from) }
    var sent: Int { lock.withLock { bodyBytes } }
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }
    func publish(_ f: [String: Data], tag t: String) { lock.withLock { files = f; tag = t } }

    init(_ files: [String: Data], drops: Int = 0, busy: Int = 0, ranges: Bool = true, pace: Int? = nil) throws {
        self.files = files; self.drops = drops; self.busy = busy; self.ranges = ranges; self.pace = pace
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                if let self, let data { self.answer(c, String(decoding: data, as: UTF8.self)) }
            }
        }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    func stop() { listener.cancel() }

    private func answer(_ c: NWConnection, _ request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let path = lines[0].split(separator: " ")[1]
        func header(_ name: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        let asked = header("range").flatMap { Int($0.dropFirst("bytes=".count).prefix { $0.isNumber }) } ?? 0
        let (body, tag, drop, isBusy) = lock.withLock { () -> (Data?, String, Bool, Bool) in
            requests.append(Request(path: String(path), from: asked))
            let b = busy > 0, d = !b && drops > 0
            if b { busy -= 1 } else if d { drops -= 1 }
            return (files[String(path)], self.tag, d, b)
        }
        func send(_ status: String, _ headers: [String], _ out: Data) {
            let head = Data(("HTTP/1.1 \(status)\r\n" + headers.map { $0 + "\r\n" }.joined() + "Connection: close\r\n\r\n").utf8)
            lock.withLock { bodyBytes += out.count }
            @Sendable func finish() { DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { c.cancel() } }
            guard let pace, out.count > pace else {
                c.send(content: head + out, completion: .contentProcessed { _ in finish() })
                return
            }
            c.send(content: head, completion: .idempotent)
            @Sendable func next(_ at: Int) {
                guard at < out.count else { return finish() }
                c.send(content: out[(out.startIndex + at) ..< (out.startIndex + min(out.count, at + pace))], completion: .contentProcessed { error in
                    guard error == nil else { return c.cancel() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { next(at + pace) }
                })
            }
            next(0)
        }
        if isBusy { return send("503 Service Unavailable", ["Content-Length: 0"], Data()) }
        guard let body else { return send("404 Not Found", ["Content-Length: 9"], Data("not found".utf8)) }
        let from = ranges && header("if-range").map { $0 == tag } ?? true ? asked : 0
        if from > 0, from >= body.count { return send("416 Range Not Satisfiable", ["Content-Range: bytes */\(body.count)", "Content-Length: 0"], Data()) }
        let rest = ranges ? body.dropFirst(from) : body[...]
        send(ranges && from > 0 ? "206 Partial Content" : "200 OK",
             ["Content-Length: \(rest.count)", "Accept-Ranges: \(ranges ? "bytes" : "none")", "ETag: \(tag)"]
                + (ranges && from > 0 ? ["Content-Range: bytes \(from)-\(body.count - 1)/\(body.count)"] : []),
             Data(drop ? rest.prefix(rest.count / 3) : rest))
    }
}
