import Foundation
import SwiftUI
import AppKit
import OmniKit

/// The benchmark's upload: a POST of the table and the whole report (BenchUpload). Sent for every finished run with the
/// Benchmark section's "Share results" on, or for one run with the result sheet's Send. Hardware, running
/// conditions and timings - no file contents, paths, or identity.
///
/// WHAT IS TO BE SENT IS A FILE FIRST. Through 0.25.1 an upload was tried once and forgotten, so a Mac that was offline,
/// or quit, when its run ended had measured for nobody. Now it waits in `Benchmark/outbox` until the collector has
/// answered, across launches.
@MainActor
@Observable
final class ProfilingService {
    static let shared = ProfilingService()

    /// OPT-IN (Han, 2026-12-02): false until the switch is turned on, and no dialog asks. A key of
    /// its own: the pair it replaces was written by a one-time alert whose default button shared,
    /// so an answer given there is not carried over, and `retireOldConsent` removes it.
    private static let shareKey = "omni.benchmark.shareResults"

    /// Whether a finished run's results are sent: the saved switch.
    static var uploadsEnabled: Bool { UserDefaults.standard.bool(forKey: shareKey) }

    static func setShareEnabled(_ on: Bool) { OmniPrefs.set(on, forKey: shareKey) }

    /// The consent alert's two keys, from before sharing was a plain switch that starts off.
    static func retireOldConsent() {
        OmniPrefs.remove("omni.profiling.consentGiven")
        OmniPrefs.remove("omni.profiling.uploadEnabled")
    }

    /// Where reports go, or nil for nowhere: an isolated test run sends only where its own launch argument says.
    private static let destination: URL? = {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let own = args["omni.benchmark.uploadURL"] as? String { return URL(string: own) }
        return AppModel.isolatedByLaunchArgument ? nil : URL(string: "https://hanxiao.io/omni/profiling")
    }()

    nonisolated static let directory = AppModel.benchmarkDirectory
    private nonisolated static let outbox = directory.appendingPathComponent("outbox", isDirectory: true)
    private nonisolated static let sentLog = directory.appendingPathComponent("sent.txt")

    enum Delivery: Equatable { case notSent, waiting, sent, refused(String) }
    /// Of the runs this process has asked about, by run id.
    private(set) var deliveries: [String: Delivery] = [:]
    @ObservationIgnored private var sending: Task<Void, Never>?

    func delivery(_ runId: String) -> Delivery { deliveries[runId] ?? .notSent }

    /// What became of a run from an earlier launch.
    func refresh(_ runId: String) {
        guard deliveries[runId] == nil else { return }
        if FileManager.default.fileExists(atPath: Self.file(runId).path) { deliveries[runId] = .waiting }
        else if let sent = try? String(contentsOf: Self.sentLog, encoding: .utf8), sent.split(separator: "\n").contains(Substring(runId)) {
            deliveries[runId] = .sent
        }
    }

    private nonisolated static func file(_ runId: String) -> URL { outbox.appendingPathComponent(runId + ".json") }

    /// Keep it to be sent, and send it.
    func send(_ upload: BenchUpload) {
        do {
            try FileManager.default.createDirectory(at: Self.outbox, withIntermediateDirectories: true)
            try JSONEncoder().encode(upload).write(to: Self.file(upload.runId), options: .atomic)
        } catch {
            deliveries[upload.runId] = .refused(error.localizedDescription)
            return
        }
        deliveries[upload.runId] = .waiting
        sending?.cancel(); sending = nil   // a wait between two tries ends here
        flush()
    }

    /// Send what waits, and go on trying while Omni runs: a minute later, then less and less often, at most hourly.
    func flush() {
        guard sending == nil, let url = Self.destination else { return }
        sending = Task { [weak self] in
            var pause = 60.0
            while !Task.isCancelled {
                let waiting = await Task.detached(priority: .utility) {
                    ((try? FileManager.default.contentsOfDirectory(at: Self.outbox, includingPropertiesForKeys: nil)) ?? [])
                        .filter { $0.pathExtension == "json" }
                }.value
                if waiting.isEmpty { break }
                var left = false
                for f in waiting where !Task.isCancelled {
                    let id = f.deletingPathExtension().lastPathComponent
                    let answer = await Self.post(f, to: url)
                    if Task.isCancelled { return }
                    if omniPerfEnabled { omniPerfLog("bench-upload \(id) \(answer)") }
                    self?.deliveries[id] = answer
                    if answer == .waiting { left = true }
                }
                if !left { break }
                try? await Task.sleep(for: .seconds(pause))
                pause = min(3600, pause * 3)
            }
            if !Task.isCancelled { self?.sending = nil }
        }
    }

    /// One try. The file goes when the collector has it, and when it says it will never take it; what it
    /// could not say (no network, an error of its own, too many at once) is tried again.
    private nonisolated static func post(_ file: URL, to url: URL) async -> Delivery {
        guard let body = try? Data(contentsOf: file) else { return .notSent }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let code = (response as? HTTPURLResponse)?.statusCode else { return .waiting }
        switch code {
        case 204:
            let id = file.deletingPathExtension().lastPathComponent
            let before = (try? String(contentsOf: sentLog, encoding: .utf8)) ?? ""
            try? (before + id + "\n").write(to: sentLog, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: file)
            return .sent
        case 400:
            try? FileManager.default.removeItem(at: file)
            let why = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return .refused(why ?? "error 400")
        default: return .waiting
        }
    }

    /// "Share results" turned off: what had not gone yet does not go.
    func dropWaiting() {
        sending?.cancel(); sending = nil
        for f in (try? FileManager.default.contentsOfDirectory(at: Self.outbox, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: f)
            deliveries[f.deletingPathExtension().lastPathComponent] = .notSent
        }
    }
}

/// Native progress sheet for a profiling run - slides down from the main window (vs a stray
/// free-floating window). Determinate during indexing, indeterminate for download/unzip/upload.
/// Presented while AppModel.activeSheet is .progress and dismissed when the run clears it.
/// Cross-actor cancellation token: written by the sheet's Cancel button on the main actor, read
/// from the benchmark's progress callbacks on background threads. Lock-guarded so the cross-
/// thread reads are well-defined under the Swift memory model.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var on: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// What the run shows is read from the model, never passed in, so a sheet that outlives a run cannot show stale fields.
struct ProfilingSheet: View {
    @Environment(AppModel.self) private var model: AppModel

    private var phase: String { model.paperPhase }
    private var detail: String { model.paperDetail }
    private var fraction: Double? { model.paperFraction }
    private var startedAt: Date? { model.paperStartedAt }
    private var cancelled: Bool { model.paperCancel?.on ?? true }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "speedometer")
                    .font(.system(size: 18))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Benchmark").font(.headline)
                    // Once there is timed work to report, show a live elapsed clock (ticking every
                    // second) instead of a static label. A quarter-hour sheet whose text never
                    // changes reads as hung, and that is what makes people force-quit mid-run.
                    if model.profilingShowsTiming, let start = startedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            // No ETA: case durations vary too much across machines for a
                            // budget-derived estimate to be anything but a lie.
                            Text(Self.timingLine(elapsed: ctx.date.timeIntervalSince(start),
                                                 suffix: model.paperCaseLine))
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
                    } else {
                        Text(phase.isEmpty ? String(localized: "Working\u{2026}", comment: "Benchmark progress sheet (developer mode): status before the first step is named") : phase)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            if let f = fraction {
                ProgressView(value: f)
            } else {
                ProgressView().progressViewStyle(.linear)   // indeterminate barber-pole
            }
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Machine condition, paper run only, and only when it is worth seeing: a thermal state
            // above nominal or swap that actually grew both mean the numbers are drifting.
            if !model.paperEnvLine.isEmpty {
                Text(model.paperEnvLine)
                    .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                // Every finished case is kept: Settings has Continue for the rest.
                Button("Cancel") { model.cancelPaperRun() }
                    .disabled(cancelled)
                    .help("Finished tests are kept. Continue in Settings.")
            }
        }
        .padding(20)
        .frame(maxWidth: 400)
        .interactiveDismissDisabled()   // closes itself when done or cancelled; Cancel is the way out
    }

    /// "1:05 elapsed  ·  ~48s left" - ETA from the linear progress fraction, suppressed until there's
    /// enough progress (>2%) for a stable estimate. `eta: nil` drops it entirely; `suffix` carries
    /// the paper run's case counter.
    private static func timingLine(elapsed: Double, suffix: String) -> String {
        var line = String(localized: "\(fmtDur(elapsed)) elapsed", comment: "Benchmark progress sheet (developer mode): time since the run began. %@ is a duration (\"48s\", \"1:05\")")
        if !suffix.isEmpty { line += "  \u{00B7}  " + suffix }
        return line
    }
    private static func fmtDur(_ s: Double) -> String {
        let t = max(0, Int(s.rounded()))
        return t < 60 ? "\(t)s" : String(format: "%d:%02d", t / 60, t % 60)
    }
}
