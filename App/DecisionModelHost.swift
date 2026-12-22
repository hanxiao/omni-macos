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
