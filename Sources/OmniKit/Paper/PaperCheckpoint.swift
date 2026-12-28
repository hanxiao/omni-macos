import Foundation

/// A run as far as it has got, kept on the disk after every case.
///
/// A quarter of an hour on somebody's own Mac is interrupted: the app is quit, the battery ends, the
/// system takes the memory back. Through bench-v11 that was the whole run gone. Now the cases that are done
/// are done, and the next run goes on with the first one that is not. The case that was going is written
/// down before it starts, so one that takes the app with it is seen to: tried once more, and after that
/// passed over with its reason, or a Mac it always fails on would never finish.
public struct PaperCheckpoint: Sendable, Codable {
    /// What has to be the same for the rest of a run to belong with its beginning.
    public struct Key: Sendable, Codable, Equatable {
        public var suite: String
        public var schema: Int
        public var app: String
        public var model: String
        public var scale: Double
        public init(suite: String = PaperCaseCatalog.suiteId, schema: Int = PaperCaseCatalog.schema,
                    app: PaperAppIdentity, scale: Double) {
            self.suite = suite; self.schema = schema; self.scale = scale
            self.app = app.version + " " + app.build
            model = app.identityFNV1a64
        }
    }
    public struct Current: Sendable, Codable, Equatable {
        public var id: String
        /// How often it was begun without coming to an end.
        public var starts: Int
    }

    public var key: Key
    public var runId: String
    public var startedAt: Date
    public var updatedAt: Date
    /// Processes the run has been through: 1 is a run nothing interrupted.
    public var sessions: Int
    /// Time spent running, without what lay between two sessions.
    public var activeSeconds: Double
    public var begin: SystemSnapshot
    public var clockBest: Double?
    /// Finished cases, in run order. The canary's opening is one; its closing ends the run and is never here.
    public var cases: [PaperCaseResult]
    public var caseCount: Int
    public var current: Current?

    /// A Mac is another one after a week: other apps, another system.
    public static let shelfLife: TimeInterval = 7 * 86_400
}

/// The checkpoint's file. Written whole and moved into place, so a kill leaves the last one or the one before it.
public struct PaperCheckpointFile: Sendable {
    public let url: URL
    public init(directory: URL) { url = directory.appendingPathComponent("run.json") }

    /// What there is to go on with, or nil: nothing, something of another build or model, or too old.
    public func load(_ key: PaperCheckpoint.Key? = nil) -> PaperCheckpoint? {
        guard let data = try? Data(contentsOf: url),
              let c = try? PaperJSON.decoder().decode(PaperCheckpoint.self, from: data),
              -c.updatedAt.timeIntervalSinceNow < PaperCheckpoint.shelfLife,
              key == nil || key == c.key else { return nil }
        return c
    }

    public func save(_ c: PaperCheckpoint) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? PaperJSON.encoder().encode(c) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func remove() { try? FileManager.default.removeItem(at: url) }
}

/// JSON that takes what a measurement can come out as: one ratio over nothing would otherwise refuse the
/// whole file, and a run whose checkpoint is not written looks like one that has a checkpoint.
enum PaperJSON {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }
    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }
}

/// How long a loop of samples goes on. The target is what it is for; the box is where a slow or busy Mac may stop,
/// and never before `atLeast`, below which there would be no number. What stopped short is said with its count
/// (`time_box.<what>`): fewer samples of the same thing, not a failed case.
public struct PaperTimeBox: Sendable {
    let end: Date
    let cancelled: @Sendable () -> Bool
    let log: PaperBoxLog

    public func more(_ done: Int, of target: Int, atLeast least: Int, _ what: String) -> Bool {
        guard !cancelled(), done < target else { return false }
        if done < least || Date() < end { return true }
        log.add(what, done, target)
        return false
    }
}

final class PaperBoxLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    func add(_ what: String, _ done: Int, _ target: Int) { lock.withLock { entries[what] = "\(done) of \(target)" } }
    func facts() -> [PaperFact] { lock.withLock { entries.sorted { $0.key < $1.key }.map { PaperFact("time_box." + $0.key, $0.value) } } }
}

/// Seconds the Mac has slept since `init`: one clock runs through sleep and the other does not.
struct PaperSleepClock {
    private let through = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    var slept: Double {
        let a = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- through, b = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- awake
        return a > b ? Double(a - b) / 1e9 : 0
    }
}
