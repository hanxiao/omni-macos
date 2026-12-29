import Foundation
import IOKit.pwr_mgt
import OmniKit

/// What `omni upgrade` and `omni benchmark` ask of the app (docs/CLI.md, "The app itself").
///
/// NOT MCP TOOLS. A tool is there for every agent that lists the tools, and none of them has a reason to restart
/// Omni or to take the Mac for half an hour. These are methods of the command line's own socket, which only
/// this user on this Mac can open, answered before anything else there: a benchmark holds every other request
/// off, and has to say how far it is.
enum AppControl {
    /// The answer to `omni/upgrade` or `omni/benchmark`, or nil for a message that is neither.
    static func answer(_ req: HTTPRequest) async -> HTTPResponse? {
        guard req.method == "POST", req.routePath == "/mcp", req.headers["user-agent"] == "omni-cli", req.body.count < 4_096,
              let message = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let method = message["method"] as? String, method.hasPrefix("omni/") else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        let action = params["action"] as? String ?? "status"
        let fresh = params["fresh"] as? Bool ?? false, share = params["share"] as? Bool ?? false
        let id = message["id"] as? Int ?? 0
        let answer: Answer
        switch method {
        case "omni/upgrade": answer = await upgrade(action)
        case "omni/benchmark": answer = await benchmark(action, fresh: fresh, share: share)
        default: answer = .no("no method \(method)")
        }
        switch answer {
        case .yes(let result): return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "result": result])
        case .no(let why): return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": why]])
        }
    }

    enum Answer: @unchecked Sendable {   // built here from strings and numbers, read once
        case yes([String: Any]), no(String)
    }

    // MARK: - Upgrade

    @MainActor private static func upgrade(_ action: String) async -> Answer {
        var out: [String: Any] = ["version": Updater.currentVersion]
        switch action {
        case "check", "start":
            let latest: Updater.Manifest
            do { latest = try await Updater.latest() } catch { return .no("the latest version could not be read: \(error.localizedDescription)") }
            let newer = Updater.isNewer(latest.version, than: Updater.currentVersion)
            out["latest"] = latest.version
            out["available"] = newer
            if action == "start", newer {
                if let why = Updater.reasonNotNow { return .no(why) }
                Updater.upgradeUnattended(to: latest)
            }
        case "status": break
        default: return .no("no action '\(action)'")
        }
        switch Updater.stage {
        case .idle: out["stage"] = "idle"
        case .downloading(let f): out["stage"] = "downloading"; out["fraction"] = f
        case .installing: out["stage"] = "installing"
        case .relaunching: out["stage"] = "relaunching"
        case .failed(let why): out["stage"] = "failed"; out["reason"] = why
        }
        return .yes(out)
    }

    // MARK: - Benchmark

    @MainActor private static func benchmark(_ action: String, fresh: Bool, share: Bool) async -> Answer {
        guard let model = AppModel.shared else { return .no("Omni is still starting") }
        await model.refreshBenchmarkState()
        switch action {
        case "start":
            // Asked for twice is asked for once: the second command follows the run that is going.
            if !model.isPaperRunning {
                guard model.phase == .ready, model.paperEngine != nil else { return .no("the model is not loaded yet; try again in a minute") }
                guard !model.neuralEngineBuilding else { return .no("the Neural Engine is still being set up; try again when it is done") }
                let before = model.benchmarkEnded.count
                Task { await model.runPaperBenchmark(fresh: fresh, share: share, attended: false) }
                // Answered when it has begun, or has said why not: "not running" would read as over.
                let limit = Date().addingTimeInterval(10)
                while !model.isPaperRunning, model.benchmarkEnded.count == before {
                    guard Date() < limit else { return .no("the benchmark did not begin; try again in a minute") }
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        case "cancel":
            guard model.isPaperRunning else { return .no("no benchmark is running") }
            model.cancelPaperRun()
        case "report":
            guard let r = model.lastPaperReport else { return .no("this Mac has no finished benchmark") }
            return .yes(["run_id": r.result.runId, "text": model.lastPaperReportText, "table": BenchTable.renderText(r.table)])
        case "send":
            guard model.lastPaperReport != nil else { return .no("this Mac has no finished benchmark") }
            model.sendBenchmarkReport()
        case "status": break
        default: return .no("no action '\(action)'")
        }
        var out: [String: Any] = ["version": AppModel.appVersion, "model": model.modelVariant.rawValue, "running": model.isPaperRunning,
                                  "ended": model.benchmarkEnded.count, "instance": Int(getpid())]
        if model.isPaperRunning {
            out["step"] = [model.paperCaseLine.isEmpty ? model.paperPhase : model.paperCaseLine, model.paperTitle].filter { !$0.isEmpty }.joined(separator: ": ")
            out["detail"] = model.paperDetail
            if let f = model.paperFraction { out["fraction"] = f }
        }
        if let why = model.benchmarkEnded.failure { out["failure"] = why }
        if let b = model.benchmarkBegun { out["kept"] = ["done": b.done, "of": b.of] }
        if let r = model.lastPaperReport {
            var last: [String: Any] = ["run_id": r.result.runId, "version": r.app.version, "model": r.app.modelVariant,
                                       "status": r.result.status.rawValue, "tests_ok": r.result.casesOK, "tests": r.result.casesTotal,
                                       "minutes": (r.result.wallSeconds / 6).rounded() / 10, "sessions": r.result.sessions]
            last["not_finished"] = PaperResultSheet.warnings(r.result)
            ProfilingService.shared.refresh(r.result.runId)
            switch ProfilingService.shared.delivery(r.result.runId) {
            case .notSent: last["sent"] = "no"
            case .waiting: last["sent"] = "waiting"
            case .sent: last["sent"] = "yes"
            case .refused(let why): last["sent"] = "refused"; last["refused"] = why
            }
            out["last"] = last
        }
        return .yes(out)
    }
}

/// The display on for as long as this lives. A run started from another Mac finds it off, and with the display
/// off everything runs about 5x slower (bench-v8). Holding off its sleep, which the run does, does not wake it.
final class DisplayAwake {
    private let task: Task<Void, Never>
    init() {
        task = Task.detached {
            var id = IOPMAssertionID(0)
            while !Task.isCancelled {
                IOPMAssertionDeclareUserActivity("Benchmark this Mac" as CFString, kIOPMUserActiveLocal, &id)
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }
    deinit { task.cancel() }
}
