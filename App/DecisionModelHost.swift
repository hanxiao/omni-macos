import Foundation
import OmniKit

/// The one decision model in the process, for /v1/decisions and the `decide` tool.
///
/// Loaded by the first request and let go when none has come for a while: 15 GB that the GPU holds
/// only while somebody is asking. Loading maps the file (DecisionWeights), so a reload is under a
/// second once its pages are cached. One request at a time, first come first served: each is a
/// burst of full-width GPU work, and two at once finish no sooner.
actor DecisionModelHost {
    static let shared = DecisionModelHost()

    /// How long the weights stay after the last answer, so an agent deciding call by call loads once.
    static let linger: Duration = .seconds(120)

    private var model: DecisionModel?
    private var dropTask: Task<Void, Never>?
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Lifts MLX's memory cap while the weights are up (AppModel, as for the OCR model).
    private var resident: @Sendable (Bool) async -> Void = { _ in }

    func setResidentHook(_ hook: @escaping @Sendable (Bool) async -> Void) { resident = hook }

    /// The answers, and the tokens of all the prompts.
    func answer(_ request: DecisionRequest) async throws -> (answers: [DecisionAnswer], tokens: Int) {
        if busy { await withCheckedContinuation { waiting.append($0) } }
        busy = true
        dropTask?.cancel(); dropTask = nil
        defer {
            if waiting.isEmpty { busy = false; scheduleDrop() } else { waiting.removeFirst().resume() }
        }
        let model = try await loaded()
        return try await ServedWork.run {
            // Between steps the GPU is the search box's, as between an OCR run's.
            try model.answer(request, shouldContinue: { GPUInteractive.yieldWhileBusy(); return true })
        }
    }

    private func loaded() async throws -> DecisionModel {
        if let model { return model }
        guard let dir = DecisionModelCatalog.installDir else { throw OmniError.model("no Application Support folder") }
        await resident(true)
        do {
            let m = try await DecisionModel(modelDir: dir)
            model = m
            return m
        } catch {
            await resident(false)
            throw error
        }
    }

    private func scheduleDrop() {
        guard model != nil else { return }
        dropTask = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            await self?.dropIfIdle()
        }
    }

    private func dropIfIdle() async {
        guard !busy, model != nil else { return }
        model = nil
        await resident(false)
    }
}

/// The decision model's download, for its row in Settings. Never started but by its button.
@MainActor @Observable
final class DecisionInstall {
    static let shared = DecisionInstall()

    private(set) var installed = false
    private(set) var downloading = false
    private(set) var fraction: Double = 0
    private(set) var label = ""
    private(set) var speed = ""
    private(set) var failure = ""
    @ObservationIgnored private var downloader: DecisionModelDownloader?
    @ObservationIgnored private var mark: (at: Date, bytes: Int64)?
    @ObservationIgnored private var rate: Double = 0

    func refresh() {
        Task.detached {
            let there = DecisionModelCatalog.isInstalled()
            DecisionServing.available = there && DecisionModelCatalog.runsHere
            await MainActor.run { if self.installed != there { self.installed = there } }
        }
    }

    func download() {
        guard !downloading, let dest = DecisionModelCatalog.installDir else { return }
        downloading = true
        fraction = 0; label = "Preparing\u{2026}"; speed = ""; failure = ""
        mark = nil; rate = 0
        let dl = DecisionModelDownloader(); downloader = dl
        Task {
            var failed = ""
            do {
                try await dl.download(to: dest) { p in Task { @MainActor in self.note(p) } }
            } catch {
                if (error as? URLError)?.code != .cancelled { failed = "Download failed: \(error.localizedDescription)" }
            }
            downloading = false
            label = ""; speed = ""; failure = failed
            downloader = nil
            refresh()
        }
    }

    func cancel() { downloader?.cancel() }

    private func note(_ p: ReleaseDownloader.Progress) {
        guard downloading, p.documentTotal > 0 else { return }
        fraction = min(1, Double(p.documentReceived) / Double(p.documentTotal))
        label = String(format: "%.2f / %.2f GB", Double(p.documentReceived) / 1e9, Double(p.documentTotal) / 1e9)
        let now = Date()
        guard let m = mark, p.documentReceived >= m.bytes else { mark = (now, p.documentReceived); return }
        let elapsed = now.timeIntervalSince(m.at)
        guard elapsed >= 0.5 else { return }
        let r = Double(p.documentReceived - m.bytes) / elapsed
        rate = rate == 0 ? r : rate * 0.6 + r * 0.4
        speed = String(format: "%.1f MB/s", rate / 1e6)
        mark = (now, p.documentReceived)
    }
}
