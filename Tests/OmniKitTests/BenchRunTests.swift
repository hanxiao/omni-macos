import XCTest
@testable import OmniKit

/// The benchmark ends with every case measured on any Mac: what fails is tried again, what was interrupted goes on,
/// what takes the app with it is passed over, and what is slow measures fewer samples and says so.
final class BenchRunTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bench-run-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: - The pieces

    func testABoxThatIsOverStillTakesItsLeast() {
        let log = PaperBoxLog()
        let box = PaperTimeBox(end: .distantPast, cancelled: { false }, log: log)
        var n = 0
        while box.more(n, of: 100, atLeast: 30, "queries") { n += 1 }
        XCTAssertEqual(n, 30)
        XCTAssertEqual(log.facts().map { "\($0.key)=\($0.value)" }, ["time_box.queries=30 of 100"])
        let open = PaperTimeBox(end: .distantFuture, cancelled: { false }, log: PaperBoxLog())
        n = 0
        while open.more(n, of: 100, atLeast: 30, "queries") { n += 1 }
        XCTAssertEqual(n, 100)
        XCTAssertFalse(PaperTimeBox(end: .distantFuture, cancelled: { true }, log: log).more(0, of: 9, atLeast: 9, "x"))
    }

    private func identity(_ version: String = "1") -> PaperAppIdentity {
        PaperAppIdentity(version: version, build: "1", mlxVersion: "0", embeddingVersion: "e", modelVariant: "nano",
                         modelDirName: "m", modelCheckpointBytes: 1, modelDim: 768, visionTowerResident: true)
    }

    func testACheckpointIsReadBackWithWhateverWasMeasured() {
        let file = PaperCheckpointFile(directory: dir.appendingPathComponent("a/b"))   // made when it is needed
        XCTAssertNil(file.load())
        let key = PaperCheckpoint.Key(app: identity(), scale: 1)
        var c = PaperCheckpoint(key: key, runId: "r", startedAt: Date(), updatedAt: Date(), sessions: 1, activeSeconds: 2,
                                begin: SystemProbe.snapshot(), clockBest: 0.5, cases: [], caseCount: 3, current: nil)
        // A ratio over nothing must not cost the file.
        c.cases = [PaperCaseResult(id: "canary", title: "t", deliverable: "d", status: .ok,
                                   metrics: [PaperMetric("x", runs: [.nan, .infinity, 1], unit: .milliseconds, aggregate: .median)])]
        file.save(c)
        let back = file.load(key)
        XCTAssertEqual(back?.cases.first?.metrics.first?.runs.last, 1)
        XCTAssertEqual(back?.cases.first?.metrics.first?.runs.first?.isNaN, true)
        XCTAssertNil(file.load(PaperCheckpoint.Key(app: identity("2"), scale: 1)), "another build's run is not gone on with")
        XCTAssertNil(file.load(PaperCheckpoint.Key(app: identity(), scale: 0.05)))
        c.updatedAt = Date(timeIntervalSinceNow: -8 * 86_400)
        file.save(c)
        XCTAssertNil(file.load(key))
        file.remove()
        XCTAssertNil(file.load())
    }

    func testNoPathLeavesTheMac() {
        let s = PaperLineBuffer.sanitizeValue
        XCTAssertEqual(s("open failed: /Users/ada/Library/Application Support/x.sqlite (14)"), "open failed: <path>")
        XCTAssertEqual(s("no file at file:///Users/ada/a b/c"), "no file at <path>")
        XCTAssertEqual(s("sqlite /var/folders/20/pc_n/T/omni-paper-run-1/stores/a.sqlite: disk full"), "sqlite <scratch> disk full")
        XCTAssertEqual(s("/Volumes/Ada Disk/m"), "<path>")
        XCTAssertEqual(s("24 of 48, 3 MB/s and/or n/a"), "24 of 48, 3 MB/s and/or n/a")
    }

    /// A killed run's stores go with the next one, not hours later; a run still going keeps its own.
    func testAKilledRunLeavesNoStoresBehind() throws {
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run(); dead.waitUntilExit()
        let killed = try PaperFS(runId: "test-killed-" + UUID().uuidString, corpusVersion: "test", protectedIndexURLs: [])
        let going = try PaperFS(runId: "test-going-" + UUID().uuidString, corpusVersion: "test", protectedIndexURLs: [])
        defer { killed.cleanup(); going.cleanup() }
        try String(dead.processIdentifier).write(to: killed.runDir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
        PaperFS.sweepAbandonedRuns()
        XCTAssertFalse(FileManager.default.fileExists(atPath: killed.runDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: going.runDir.path))
    }

    // MARK: - The runner, on bodies of the test's own

    private final class Bodies: PaperCaseBodies, @unchecked Sendable {
        let lock = NSLock()
        var calls: [PaperCaseID: Int] = [:]
        /// What a case does on its n-th call, or nil to measure.
        let act: @Sendable (PaperCaseID, Int) throws -> Void
        init(_ act: @escaping @Sendable (PaperCaseID, Int) throws -> Void) { self.act = act }
        func body(for id: PaperCaseID) -> PaperCaseBody? {
            { [self] ctx in
                let n = lock.withLock { calls[id, default: 0] += 1; return calls[id]! }
                try act(id, n)
                try ctx.checkCancel()
                var out = PaperCaseOutput()
                out.metrics = [PaperMetric(ctx.spec.driftMetricKey ?? "x", runs: [Double(n)], unit: .milliseconds, aggregate: .single)]
                return out
            }
        }
    }

    nonisolated(unsafe) private static var engine: OmniEngine?
    private func engine() async throws -> OmniEngine {
        if let e = Self.engine { return e }
        guard let path = ProcessInfo.processInfo.environment["OMNI_NANO_MODEL_DIR"] else { throw XCTSkip("no model") }
        let e = try await OmniEngine(modelDir: URL(fileURLWithPath: path))
        Self.engine = e
        return e
    }
    override class func tearDown() { engine = nil }

    private func run(_ engine: OmniEngine, _ bodies: Bodies, _ file: PaperCheckpointFile?,
                     cancelled: @escaping @Sendable () -> Bool = { false }) throws -> PaperSuiteResult {
        let id = UUID().uuidString
        let fs = try PaperFS(runId: id, corpusVersion: "test", protectedIndexURLs: [])
        defer { fs.cleanup() }
        return PaperSuite.run(config: PaperRunConfig(runId: id, checkpoint: file, pinHeadroomBytes: nil), engine: engine, fs: fs,
                              bodies: bodies, isCancelled: cancelled)
    }

    /// The engine keeps the vectors of the queries it has seen; the benchmark's dozen came round again and were timed without
    /// the model.
    func testATimedQueryIsEncodedEachTime() async throws {
        let engine = try await engine()
        _ = engine.embedQuery("budget")
        XCTAssertNotNil(engine.cachedQueryVector("budget"))
        let v = BenchCases.encoded("invoice", engine)
        XCTAssertNil(engine.cachedQueryVector("budget"))
        XCTAssertEqual(v, BenchCases.encoded("invoice", engine))
    }

    func testWhatFailsOnceIsMeasuredAgainAndWhatFailsTwiceIsSaid() async throws {
        let e = try await engine()
        let bodies = Bodies { id, n in
            if id == .queries, n == 1 { throw PaperCaseError("a passing trouble") }
            if id == .prune_fold { throw PaperCaseError("no luck") }
        }
        let r = try run(e, bodies, nil)
        XCTAssertEqual(r.status, .partial)
        let queries = try XCTUnwrap(r.cases.first { $0.id == "queries" }), prune = try XCTUnwrap(r.cases.first { $0.id == "prune_fold" })
        XCTAssertEqual(queries.status, .ok); XCTAssertEqual(queries.attempts, 2)
        XCTAssertTrue(queries.facts.contains { $0.key == "measured_again" && $0.value.contains("a passing trouble") })
        XCTAssertEqual(prune.status, .failed); XCTAssertEqual(prune.attempts, 2); XCTAssertEqual(bodies.calls[.prune_fold], 2)
        XCTAssertEqual(r.casesOK, r.casesTotal - 1, "one case that fails costs no other")
    }

    func testACancelledRunGoesOnWhereItStopped() async throws {
        let e = try await engine()
        let file = PaperCheckpointFile(directory: dir)
        final class Flag: @unchecked Sendable { var on = false }
        let flag = Flag()
        let first = Bodies { id, _ in if id == .queries { flag.on = true } }   // Cancel, in the middle of the queries
        let a = try run(e, first, file, cancelled: { flag.on })
        XCTAssertEqual(a.status, .cancelled)
        let kept = try XCTUnwrap(file.load())
        let order = PaperCaseCatalog.specs(memoryBytes: 16 << 30).map(\.id)
        let before = try XCTUnwrap(order.firstIndex(of: .queries)) - 1
        XCTAssertEqual(kept.cases.last?.id, order[before].rawValue)
        XCTAssertNil(kept.current, "a cancel is not held against the case")

        let second = Bodies { _, _ in }
        let b = try run(e, second, file)
        XCTAssertEqual(b.status, .complete)
        XCTAssertEqual(b.sessions, 2)
        XCTAssertEqual(b.runId, a.runId, "one run, in two sessions")
        XCTAssertNil(second.calls[.index_text], "measured before, not again")
        XCTAssertEqual(second.calls[.queries], 1)
        XCTAssertEqual(second.calls[.canary], 1, "the closing canary, and not the opening one")
        XCTAssertEqual(b.casesTotal, a.casesTotal)
        XCTAssertNotNil(file.load(), "the caller removes it, once the report is written")
    }

    func testACaseThatTakesTheAppWithItIsPassedOver() async throws {
        let e = try await engine()
        let file = PaperCheckpointFile(directory: dir)
        // As a kill in the middle of a case leaves it: begun, no result. Twice.
        final class Flag: @unchecked Sendable { var on = false }
        let flag = Flag()
        _ = try run(e, Bodies { id, _ in if id == .store_build { flag.on = true } }, file, cancelled: { flag.on })
        var c = try XCTUnwrap(file.load())
        c.current = .init(id: "store_build", starts: 1)
        file.save(c)
        let again = Bodies { _, _ in }
        let once = try run(e, again, file)
        XCTAssertEqual(once.status, .complete, "once may be anything: it is tried again")
        c.current = .init(id: "store_build", starts: 2)
        file.save(c)
        let r = try run(e, Bodies { id, _ in if id == .store_build { XCTFail("run a third time") } }, file)
        let build = try XCTUnwrap(r.cases.first { $0.id == "store_build" })
        XCTAssertEqual(build.status, .failed)
        XCTAssertEqual(build.note, "Omni quit 2 times while this case ran")
        XCTAssertEqual(r.casesOK, r.casesTotal - 1)
    }

    /// The paper's plots are drawn from the text a run sends: every sample is in it, whole.
    func testEverySampleIsInTheText() async throws {
        let e = try await engine()
        var r = try run(e, Bodies { _, _ in }, nil)
        let samples = (0 ..< 600).map { Double($0) + 0.25 }
        r.cases[1].metrics.append(contentsOf: PaperMetric.distribution("wait", samples: samples, unit: .milliseconds))
        let text = PaperReport(result: r, statics: SystemProbe.statics(), app: PaperAppIdentity.collect(engine: e), corpus: nil).renderText()
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("wait.p50_ms.runs=") })
        XCTAssertEqual(line.split(separator: "=")[1].split(separator: ",").compactMap { Double($0) }, samples)
    }

    func testTheUploadIsTheReport() async throws {
        let e = try await engine()
        let r = try run(e, Bodies { id, _ in if id == .prune_fold { throw PaperCaseError("at \(NSHomeDirectory())/x") } }, nil)
        let report = PaperReport(result: r, statics: SystemProbe.statics(), app: PaperAppIdentity.collect(engine: e), corpus: nil)
        XCTAssertEqual(report.app.modelVariant, "nano")
        let text = report.renderText()
        let up = BenchUpload(report: report, text: text, appVersion: "1", model: "nano")
        let json = try JSONEncoder().encode(up)
        XCTAssertEqual(up.status, "partial")
        XCTAssertEqual(up.report, text)
        XCTAssertTrue(text.contains("\nexport.suite=bench-v12\n") && text.contains("\nrun.id=\(r.runId)\n"), "what the collector checks")
        XCTAssertLessThan(json.count, 768 * 1024)
        XCTAssertFalse(text.contains(NSUserName()), "no name of the Mac's owner")
        // And back from the disk, for Show Results after a relaunch.
        let saved = try report.write(into: dir)
        XCTAssertEqual(PaperReport.read(saved.json)?.renderText(), text)
    }
}
