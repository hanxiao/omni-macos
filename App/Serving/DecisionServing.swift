import Foundation
import OmniKit
import os

/// jina-decision-v1 over HTTP and MCP: `POST /v1/decisions` with the body and the answer of Jina's
/// own endpoint (https://api.jina.ai/openapi.json), and the MCP tool `decide` over the same core.
enum DecisionServing {
    struct Failure: Error {
        let status: Int
        let code: String
        let message: String
    }

    static let notInstalled = Failure(status: 503, code: "SERVICE_UNAVAILABLE",
                                      message: "the decision model is not installed; download it in Omni's Settings > Storage")
    static let tooSmall = Failure(status: 503, code: "SERVICE_UNAVAILABLE",
                                  message: "the decision model needs a Mac with \(DecisionModelCatalog.minimumMemoryGB) GB of memory or more")

    /// Installed on a Mac that can run it: whether the tool is listed. Kept rather than looked up,
    /// since every tool call reads the tool list; `AppModel.refreshDecisionInstalled` sets it at launch, after a
    /// download and when the model folder changes.
    static var available: Bool {
        get { flag.withLock { $0 } }
        set { flag.withLock { $0 = newValue } }
    }
    private static let flag = OSAllocatedUnfairLock(initialState: false)

    static func answer(_ body: DecisionJSON) async -> Result<(request: DecisionRequest, answers: [DecisionAnswer], tokens: Int), Failure> {
        do {
            let request = try DecisionRequest(body)
            guard DecisionModelCatalog.runsHere else { return .failure(tooSmall) }
            guard DecisionModelCatalog.isInstalled() else { return .failure(notInstalled) }
            let (answers, tokens) = try await DecisionModelHost.shared.answer(request)
            return .success((request, answers, tokens))
        } catch let e as DecisionRequest.Invalid {
            return .failure(Failure(status: 422, code: "INPUT_INVALID", message: e.message))
        } catch {
            return .failure(Failure(status: 500, code: "INTERNAL_ERROR", message: "\(error)"))
        }
    }

    static func answersJSON(_ request: DecisionRequest, _ answers: [DecisionAnswer]) -> DecisionJSON {
        .object(zip(request.questions, answers).map { ($0.id, $1.json) })
    }

    // MARK: - REST

    static func handle(_ req: HTTPRequest) async -> HTTPResponse {
        func refuse(_ f: Failure) -> HTTPResponse {
            HTTPResponse.json(["detail": f.message, "code": f.code], status: f.status)
        }
        let body: DecisionJSON
        do { body = try DecisionJSON(parsing: req.body) } catch {
            return refuse(Failure(status: 400, code: "INPUT_INVALID", message: (error as? DecisionJSON.ParseError)?.message ?? "invalid JSON body"))
        }
        if let model = body["model"], model.string != DecisionModelCatalog.modelID {
            return refuse(Failure(status: 400, code: "INPUT_MODEL_NOT_FOUND", message: "no model \(model.dump()); this endpoint serves \(DecisionModelCatalog.modelID)"))
        }
        switch await answer(body) {
        case .failure(let f): return refuse(f)
        case .success(let (request, answers, tokens)):
            let out = DecisionJSON.object([
                ("model", .string(DecisionModelCatalog.modelID)),
                ("usage", .object([("input_tokens", .number("\(tokens)")), ("output_tokens", .number("0")), ("total_tokens", .number("\(tokens)"))])),
                ("answers", answersJSON(request, answers)),
            ])
            return HTTPResponse(status: 200, headers: ["Content-Type": "application/json"], body: Data(out.dump().utf8))
        }
    }

    // MARK: - MCP

    /// One line an answer, for a reader: the verdict first, then what it was chosen over.
    static func lines(_ request: DecisionRequest, _ answers: [DecisionAnswer]) -> String {
        func pct(_ p: Double) -> String { String(format: p >= 0.0995 || p == 0 ? "%.0f%%" : "%.1f%%", p * 100) }
        return zip(request.questions, answers).map { q, a in
            switch a {
            case .noul(let p, _):
                return "\(q.id): \(p >= 0.5 ? "yes" : "no") (yes \(pct(p)))"
            case .choice(let best, let probabilities, _):
                let ranked = probabilities.sorted { $0.p > $1.p }.prefix(5).map { "\($0.option) \(pct($0.p))" }
                let more = probabilities.count - ranked.count
                return "\(q.id): \(best) (\(ranked.joined(separator: ", "))\(more > 0 ? ", \(more) more" : ""))"
            case .score(let s, let legend, let probabilities, _):
                let best = probabilities.indices.max { probabilities[$0] < probabilities[$1] } ?? 0
                return "\(q.id): \(String(format: "%.2f", s)) of 0-\(legend.count - 1), likeliest level \(best) \(legend[best].string ?? legend[best].dump()) (\(pct(probabilities[best])))"
            }
        }.joined(separator: "\n")
    }
}
