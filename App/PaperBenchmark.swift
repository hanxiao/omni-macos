import Foundation
import SwiftUI
import AppKit
import OmniKit

// The benchmark's run: Settings > Performance > Benchmark, a section shown in developer mode only
// (AppModel.developerMode).
//
// Mirrors runProfiling()'s structure (AppModel.swift) - guard, pause, defer-restore, detached work,
// publish progress - and adds what a run of a quarter of an hour needs that a 30-second one does not:
//
//  1. No refusal for what the Mac is doing. A busy, hot, low-memory or battery-powered Mac is one
//     Omni runs on, so the run measures there and records those conditions with every case; only
//     what makes the run impossible (no scratch disk) stops it, and says so.
//  2. Live per-case progress. The suite publishes which case, how far through the budget weight,
//     and the machine's condition; the sheet must never look hung.
//  3. Nothing measured is lost. Every finished case is on the disk before the next one starts
//     (PaperCheckpoint), so after a cancel, a quit or a crash the next run goes on where this one
//     stopped. The finished report is kept beside it, and one that is shared waits in an outbox until
//     it has arrived (ProfilingService).
//
// The user's real index is untouched on every path: no store is opened here, every file the run
// writes goes through PaperFS (whose preconditions reject any path outside its run directory and
// any path touching the protected index URLs), and no UserDefaults key is written anywhere in this
// file - the memory cap moves in memory only and is restored in the suite's own defer.
@MainActor
extension AppModel {

    /// Corpus identity for the run directory's naming and the stale sweep. Owned by the generator:
    /// the tag encodes the spec, so a scaled corpus gets its own directory instead of silently
    /// reusing the full corpus's bytes under a hash that describes a different tree.
    static var paperCorpusVersion: String { PaperCorpusSpec().directoryTag }

    nonisolated static var benchmarkCheckpoint: PaperCheckpointFile { PaperCheckpointFile(directory: benchmarkDirectory) }

    /// What is on the disk from before: the last report, and a run to go on with. Read when Settings shows the section.
    func refreshBenchmarkState() async {
        guard !isPaperRunning else { return }
        let engine = paperEngine, known = lastPaperReport != nil
        let (begun, report, text) = await Task.detached(priority: .userInitiated) { () -> (BenchmarkBegun?, PaperReport?, String) in
            // Of this build and this model, or it could not go on.
            let c = engine.flatMap { Self.benchmarkCheckpoint.load(.init(app: PaperAppIdentity.collect(engine: $0, computeUnit: "gpu"), scale: 1)) }
            let begun = c.map { BenchmarkBegun(done: $0.cases.count, of: $0.caseCount) }
            guard !known else { return (begun, nil, "") }
            let txt = Self.benchmarkDirectory.appendingPathComponent("report.txt")
            return (begun, PaperReport.read(Self.benchmarkDirectory.appendingPathComponent("report.json")),
                    (try? String(contentsOf: txt, encoding: .utf8)) ?? "")
        }.value
        guard !isPaperRunning else { return }
        let going = begun.flatMap { $0.done > 0 ? $0 : nil }
        if benchmarkBegun != going { benchmarkBegun = going }
        if lastPaperReport == nil, let report, !text.isEmpty {
            lastPaperReport = report; lastPaperReportText = text
            lastPaperReportURL = Self.benchmarkDirectory.appendingPathComponent("report.txt")
            ProfilingService.shared.refresh(report.result.runId)
        }
    }

    /// The engine the suite runs on: the app's own, whatever its settings left out of it. One without the vision or audio tower
    /// (their kinds are off in Settings), or on the Neural Engine, is loaded again whole and on the GPU, in place of the one there
    /// (`benchmarkHoldsEngine`), and `giveEngineBack` puts it as it was. Never a second engine beside the first: a run begun
    /// seconds after a launch, before the image labels were attached, had one, and read 830 MB at rest for 600.
    /// Whatever cannot be had (no network for the part that hears) leaves its row out and nothing else.
    private func benchmarkEngine(cancel: CancelFlag) async -> OmniEngine? {
        guard let dir = paperEngine?.modelDir else { return nil }
        let variant = modelVariant
        if let engine = paperEngine, !engine.supportsAudio, engine.lacksAudioPart, !ModelDownloader.hasAudio(in: dir) {
            paperPhase = "Downloading the part of the model for sound\u{2026}"
            let d = ModelDownloader()
            let watch = Task { while !Task.isCancelled { if cancel.on { d.cancel(); return }; try? await Task.sleep(for: .milliseconds(200)) } }
            // Tried for a while and not for good: offline is no reason to have no benchmark.
            let limit = Task { try? await Task.sleep(for: .seconds(600)); if !Task.isCancelled { d.cancel() } }
            do {
                try await d.downloadAudio(variant: variant, to: dir) { p in
                    Task { @MainActor [weak self] in
                        guard let self, isPaperRunning, !cancel.on, p.total > 0 else { return }
                        if p.waiting { d.cancel(); return }
                        paperFraction = min(1, Double(p.received) / Double(p.total))
                    }
                }
            } catch { omniPerfLog("bench: no audio part, \(error.localizedDescription)") }
            watch.cancel(); limit.cancel()
            d.close()
            paperFraction = nil
        }
        if cancel.on { return paperEngine }
        let heard = ModelDownloader.hasAudio(in: dir)
        if paperEngine.map({ $0.neuralEngineActive || !$0.supportsImages || heard && !$0.supportsAudio }) ?? true {
            paperPhase = "Loading the model\u{2026}"
            benchmarkHoldsEngine = true
            guard await reloadEngine() else { omniPerfLog("bench: the engine could not be loaded whole"); return nil }
        }
        // Nothing here has held on to the engine that was there: it went when the new one came.
        guard let engine = paperEngine else { return nil }
        if engine.tagger == nil { await ensureTagger() }   // seconds after a launch the app's are still on their way
        if engine.tagger == nil, let cacheDir = try? Self.indexURL().deletingLastPathComponent() {
            benchmarkHoldsEngine = true
            await Task.detached(priority: .userInitiated) {
                guard let url = await Self.ensureTagCache(engine: engine, cacheDir: cacheDir),
                      let tagger = OmniTagger(cacheURL: url, dim: engine.dim), engine.seedTaggerPrior(tagger) else { return }
                engine.tagger = tagger
            }.value
        }
        await Task.detached(priority: .userInitiated) { engine.warmText() }.value   // or the reload's own would run beside the first case
        return engine
    }

    /// The engine as the settings have it again, as their switches would make it.
    private func giveEngineBack() {
        guard benchmarkHoldsEngine else { return }
        benchmarkHoldsEngine = false
        if !imageTagsEnabled { paperEngine?.tagger = nil }
        if computeUnit == .neuralEngine { applyComputeUnit() }
        Task { await reconcileTowers() }
    }

    /// Entry point for the section's button. Never throws and never leaves the app in a paused state.
    /// `fresh`: from the beginning, whatever an earlier run left. `share`: this run's report is sent, whatever the switch
    /// says. `attended`: somebody clicked and is there to read an alert and the results; `omni benchmark` is not.
    func runPaperBenchmark(fresh: Bool = false, share: Bool = false, attended: Bool = true) async {
        // Not startable twice: the flag is read and set with no suspension point between them, so
        // two clicks in the same runloop pass cannot both get through. The button is also disabled
        // while running and the progress sheet is modal - three independent locks, because the
        // second run would race the first one's levers on process-wide statics.
        guard !isPaperRunning, phase == .ready, !neuralEngineBuilding, paperEngine != nil else { return }
        // Captured on the main actor, before the detached work: the live family measures the user's
        // own corpus, and reaching for the store from the detached task would touch actor-isolated
        // state. nil when no index is open, which the live cases report rather than measure around.
        // Claimed BEFORE the preflight, not after: the battery confirmation runs a nested modal run
        // loop, which drains the main queue - so a second click's queued Task ran there and passed
        // the guard above while the first was still asking. Both runs then raced the same statics.
        isPaperRunning = true
        var failure: String? = "cancelled"
        defer { benchmarkEnded = (benchmarkEnded.count + 1, failure) }
        if let (what, why, said) = paperPreflightRefusal() {
            failure = said
            if attended { paperAlert(what, why) }
            isPaperRunning = false
            // The window was short but not empty: an Update/Reindex arriving while the modal was up
            // was deferred by the guards, and nothing else would drain it.
            resumeAfterPaperRun(wasIndexing: false)
            return
        }

        let cancel = CancelFlag()
        paperCancel = cancel
        paperPhase = "Preparing\u{2026}"; paperDetail = ""; paperEnvLine = ""; paperCaseLine = ""
        paperFraction = nil; paperStartedAt = nil
        profilingShowsTiming = false
        activeSheet = .progress
        if fresh { Self.benchmarkCheckpoint.remove() }

        // Only the VISIBLE full pass is resumed by hand afterwards; every other producer resumes
        // through the deferred-work drain. Read before anything is paused.
        let wasIndexing = (indexState == .indexing)

        // Installed BEFORE the quiesce, so the refusal below - and any later return - restores the
        // app rather than leaving it paused with its watcher down.
        defer {
            isPaperRunning = false      // before the resume, which refuses while it is set
            paperCancel = nil
            paperPhase = ""; paperDetail = ""; paperEnvLine = ""; paperCaseLine = ""; paperTitle = ""
            paperFraction = nil; paperStartedAt = nil
            profilingShowsTiming = false
            serving.pausedForBenchmark = false
            link.responder.holdForBenchmark(false)
            giveEngineBack()
            restartWatcherForPaperRun()
            // Resume where it left off (incremental) AND drain everything the run's guards deferred:
            // buffered FS events, added-folder catch-ups, folder removals, the tag backfill.
            resumeAfterPaperRun(wasIndexing: wasIndexing)
            // Only the progress route: by this point a completed run has already swapped in the
            // result sheet, and clearing it here would throw the report away as it appeared.
            if activeSheet == .progress { activeSheet = nil }
        }

        // Serving off for the run and back on after: a client that embeds or searches mid-run would
        // share the engine with every case. Held, not switched: the saved setting is untouched, so
        // a run that dies part-way still serves at the next launch.
        serving.pausedForBenchmark = true
        link.responder.holdForBenchmark(true)

        // Awake and at full speed for the whole run. Without this, the display's idle sleep (10
        // minutes by default) slowed every later case about 5x on an M3 Ultra and an M4 Pro, with
        // thermal state nominal and nothing else running (bench-v8, canary -46% and -48%): a run is
        // unattended by design, so the idle timers always fire part-way. The runner's clock probe
        // still checks every case, in case something else slows the machine.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "Benchmark this Mac")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let display = DisplayAwake()
        defer { withExtendedLifetime(display) {} }

        // UNTIL IT STOPS, however long that is. Through 0.25.1 thirty seconds were allowed and then the run
        // refused, which on a small Mac in the middle of a long video was every time.
        //
        // Quiesce the other half of the "no work in flight" contract the suite documents: every
        // embed pipeline paused AND awaited, the watcher stopped.
        //
        // isIndexWorkInFlight, not indexState: a watcher reconcile and a tag-backfill batch (armed
        // 3 s after any search) never set indexState, so waiting on it alone left one of them
        // writing the user's store for the whole run.
        // A removed folder's delete and its VACUUM hold no such flag; bulkDeleteInFlight covers them.
        if isIndexWorkInFlight || bulkDeleteInFlight {
            paperPhase = "Pausing indexing\u{2026}"
            pauseIndexing()
            while isIndexWorkInFlight || bulkDeleteInFlight, !cancel.on {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        stopWatcherForPaperRun()

        // Cancelled while indexing drained: nothing has been measured and nothing has been pinned.
        if cancel.on { return }
        // ON THE GPU, whatever the app is set to: a table is one configuration, and the case that measures the Neural
        // Engine turns it on for itself. Through v11 a Mac in that mode ran every row on it, under the same names.
        let offGPU = OmniCompute.offGPU
        await setStoreOffGPU(false)?.value
        defer { setStoreOffGPU(offGPU) }
        let runEngine = await benchmarkEngine(cancel: cancel)
        if cancel.on { return }
        guard let runEngine else {
            failure = "the model could not be loaded"
            if attended {
                paperAlert(String(localized: "The benchmark could not start", comment: "Alert title (developer mode): the benchmark did not begin; the reason follows"),
                           String(localized: "The model could not be loaded. Try again.", comment: "Alert text under \"The benchmark could not start\""))
            }
            return
        }

        let runId = UUID().uuidString
        PaperFS.sweepStale(currentCorpusVersion: Self.paperCorpusVersion)
        let fs: PaperFS
        do {
            fs = try PaperFS(runId: runId, corpusVersion: Self.paperCorpusVersion,
                             protectedIndexURLs: paperProtectedIndexURLs)
        } catch {
            failure = "Its scratch directory could not be created: \(error.localizedDescription)"
            if attended {
                paperAlert(String(localized: "The benchmark could not start", comment: "Alert title (developer mode): the benchmark did not begin; the reason follows"),
                           String(localized: "Its scratch directory could not be created: \(error.localizedDescription)", comment: "Alert text under \"The benchmark could not start\": the folder for the run's temporary files. %@ is the system's own reason"))
            }
            return
        }

        // The cap is pinned as a CLASS (3 GB below 16 GB of RAM, 6 GB at or above), never a fixed
        // 6 GB: OmniKit derives patch packing, batch sizes, the scan page group and the quant-base
        // policy from the cap rather than from physical RAM, and pinning 6 GB on an 8 GB machine is
        // precisely how you wedge it. Restore is the user's own setting, captured here because only
        // the app can tell "Unlimited" from "capped at exactly physical RAM" on the way back.
        let capClass = PaperCapClass.forMachine(memoryBytes: Int(ProcessInfo.processInfo.physicalMemory))
        let checkpoint = Self.benchmarkCheckpoint
        let config = PaperRunConfig(runId: runId, checkpoint: checkpoint,
                                    pinHeadroomBytes: capClass.headroomBytes,
                                    restoreMemoryCap: { [weak self] in
                                        // The user's headroom against what is resident now.
                                        Task { @MainActor in self?.reapplyMemorySetting() }
                                    })

        paperPhase = "Running\u{2026}"
        paperFraction = 0
        paperStartedAt = Date()
        profilingShowsTiming = true

        // Detached and synchronous inside: the suite blocks on MLX, sleeps its fixed inter-case
        // gaps and holds no actor, so the main actor stays free to draw the sheet and take a Cancel.
        // Built on the main actor and Sendable, so the detached task can hand corpus-generation
        // lines to the sheet without the closure itself capturing this actor-isolated model.
        let publishDetail: @Sendable (String) -> Void = { [weak self] line in
            Task { @MainActor in self?.paperDetail = line }
        }
        let outcome = await Task.detached(priority: .userInitiated) { [weak self] () -> PaperRunOutcome? in
            // Generated before the run, never inside a case: generation is not a measurement and has
            // no business inside a case's budget. Cached across runs by content hash, so the second
            // run on a machine re-hashes rather than rewriting 4,616 files. A nil corpus (generation
            // failed or was cancelled) makes the export print corpus.status=absent and warn - it
            // never stands in for a corpus that was actually indexed.
            let corpus = try? PaperCorpus.ensure(
                in: fs, spec: PaperCorpusSpec(),
                progress: { publishDetail($0) },
                cancelled: { cancel.on })
            let result = PaperSuite.run(config: config, engine: runEngine, fs: fs,
                                        bodies: paperCaseBodies(),
                                        isCancelled: { cancel.on },
                                        onProgress: { p in
                                            Task { @MainActor in self?.applyPaperProgress(p) }
                                        })
            if result.status == .cancelled { fs.cleanup(); return nil }   // the checkpoint has what was measured
            let outcome = renderPaperOutcome(result: result, engine: runEngine, fs: fs, corpus: corpus?.stamp,
                                             keep: Self.benchmarkDirectory)
            // Only now, with the report on the disk.
            if outcome.savedTxtURL != nil { checkpoint.remove() }
            return outcome
        }.value

        guard let outcome else {
            let c = await Task.detached { checkpoint.load() }.value
            benchmarkBegun = c.flatMap { $0.cases.isEmpty ? nil : BenchmarkBegun(done: $0.cases.count, of: $0.caseCount) }
            if omniPerfEnabled { omniPerfLog("bench-cancelled kept=\(benchmarkBegun?.done ?? 0)") }
            return
        }
        benchmarkBegun = nil
        failure = nil
        lastPaperReport = outcome.report
        lastPaperReportText = outcome.text
        lastPaperReportURL = outcome.savedTxtURL
        if omniPerfEnabled {
            omniPerfLog("bench-done status=\(outcome.report.result.status) share=\(shareProfilingResults) sessions=\(outcome.report.result.sessions)")
        }
        // Sent by itself only with "Share results" on, which starts off and which nothing asks about, or when the
        // command that started the run said so (`omni benchmark --share`).
        if share || shareProfilingResults { sendBenchmarkReport() }
        guard attended else { return }   // no sheet for nobody: Settings has Show Results

        // Hand the sheet over rather than swapping the route in one tick: dismissing and presenting
        // in the same runloop pass drops the incoming sheet often enough to be a bug, and the thing
        // being dropped here is the only view of a run that took a quarter of an hour.
        activeSheet = nil
        try? await Task.sleep(nanoseconds: 300_000_000)
        activeSheet = .paperResult(outcome.report.result.runId)
    }

    /// The last report, to the collector: the section's switch does it for every run, the result sheet's Send for one.
    func sendBenchmarkReport() {
        guard let report = lastPaperReport else { return }
        ProfilingService.shared.send(BenchUpload(report: report, text: lastPaperReportText, appVersion: report.app.version,
                                                 model: report.app.modelVariant))
    }

    /// Publish one progress sample. Called on the main actor from the suite's relay; assigns only,
    /// so a fast case cannot back the UI up behind formatting work.
    func applyPaperProgress(_ p: PaperProgress) {
        guard isPaperRunning, !(paperCancel?.on ?? false) else { return }   // keep "Cancelling..." on screen
        paperCaseLine = "case \(p.caseIndex) of \(p.caseCount)"
        paperTitle = p.caseTitle
        paperDetail = p.detail.isEmpty ? "\(p.caseId) \(p.caseTitle)"
                                       : "\(p.caseId) \(p.caseTitle)  \u{00B7}  \(p.detail)"
        paperFraction = p.fraction
        var env: [String] = []
        if p.thermal != "nominal" {
            env.append(String(localized: "thermal: \(p.thermal)", comment: "Benchmark progress sheet (developer mode): the Mac is running hot. %@ is the system's thermal state, in English (\"fair\", \"serious\", \"critical\")"))
        }
        if p.swapDeltaMB > 0 { env.append(String(format: "swap +%.0f MB", p.swapDeltaMB)) }
        paperEnvLine = env.joined(separator: "  \u{00B7}  ")
    }

    // MARK: - Preflight

    /// What makes a run impossible, checked BEFORE anything is paused, pinned or created: a title and
    /// the reason as an alert says them, and the reason in English for `omni benchmark`, or nil.
    private func paperPreflightRefusal() -> (String, String, String)? {
        // The paper's reference checkpoint is Nano (Table 1). A mixed-variant table is worthless,
        // and Nano is also the only variant that leaves headroom at 8 GB. Never switched here:
        // switchVariant reloads the engine and can mark the real index obsolete.

        // NO REFUSAL FOR WHAT THE MAC IS DOING (Han, 2026-10-16). A busy, hot, low-memory or
        // battery-powered Mac is a Mac Omni runs on, so the run starts and records those conditions
        // with every case (PaperSuite). Only what makes the run impossible stops it here.
        // The run writes several stores plus a VACUUM transient into $TMPDIR.
        let freeBytes = SystemProbe.statics().diskFreeBytes ?? Int.max
        // 6.5 GB at the most, measured over a whole run in the app (2026-12-27).
        guard freeBytes >= 8_000_000_000 else {
            let free = String(format: "%.1f GB", Double(freeBytes) / 1_000_000_000)
            return (String(localized: "Not enough free disk", comment: "Alert title (developer mode): the benchmark cannot begin for lack of disk space"),
                    String(localized: "The run needs about 7 GB of scratch space and there is \(free) free.", comment: "Alert text under \"Not enough free disk\". %@ is the free space (\"3.2 GB\")"),
                    "The run needs about 7 GB of scratch space and there is \(free) free.")
        }
        return nil
    }

    private func paperAlert(_ message: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = message
        a.informativeText = detail
        a.addButton(withTitle: String(localized: "OK", comment: "Alert button"))
        a.runModal()
    }
}

// MARK: - Off the main actor

/// What the detached run hands back. Rendering and writing a whole run's report has no business on
/// the UI thread, so it happens where the run happened and arrives finished.
private struct PaperRunOutcome: Sendable {
    let report: PaperReport
    let text: String
    /// Where it was auto-saved, before any dialog appears: a crash, a Done, or a closed laptop must
    /// not be what loses the run. nil means the write itself failed.
    let savedTxtURL: URL?
}

/// The measurement bodies. `PaperAllCaseBodies` is the only type that knows both body files exist;
/// a case with no body in this build still records `skipped:unimplemented`, never a measured zero.
private func paperCaseBodies() -> PaperCaseBodies { PaperAllCaseBodies() }

/// Assemble, render and auto-save the report on the run's own thread.
private func renderPaperOutcome(result: PaperSuiteResult, engine: OmniEngine, fs: PaperFS,
                                corpus: PaperCorpusStamp?, keep: URL) -> PaperRunOutcome {
    let report = PaperReport(result: result,
                             statics: SystemProbe.statics(),
                             app: PaperAppIdentity.collect(engine: engine),
                             // nil when generation failed: the export prints corpus.status=absent
                             // and warns rather than implying a merge is safe.
                             corpus: corpus)
    let text = report.renderText()
    let saved = try? report.write(into: keep)
    fs.cleanup()
    return PaperRunOutcome(report: report, text: text, savedTxtURL: saved?.txt)
}

/// How long a full run takes; shown in Settings and in the battery prompt. bench-v12 measured 14.5 minutes on the M3
/// Ultra (2026-12-27), and about half of that is time a Mac of any speed takes: the pause before each search, the power
/// readings, the other app's frames.
enum BenchmarkDuration {
    static let minutesLabel = String(localized: "15 min or more", comment: "Settings > Performance > Benchmark (developer mode), beside \"Benchmark this Mac\": how long a run takes")
}
