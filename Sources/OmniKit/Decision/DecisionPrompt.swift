import Foundation

/// One request to the decision model: a state, and named questions about it.
public struct DecisionRequest: Sendable {
    public enum Kind: String, Sendable { case choice, noul, score }

    public struct Question: Sendable {
        public let id: String
        public let kind: Kind
        public let instructions: DecisionJSON
        /// What the answer is keyed by: the choice's keys, "0"... for a scale, "true" and "false".
        public let options: [String]
        public let descriptions: [DecisionJSON]

        /// Throws `Invalid`.
        public init(id: String, kind: Kind, instructions: DecisionJSON = .null, criteria: DecisionJSON? = nil) throws {
            self.id = id
            self.kind = kind
            self.instructions = instructions
            switch kind {
            case .choice:
                guard case .object(let pairs)? = criteria, !pairs.isEmpty else {
                    throw Invalid("question '\(id)': a choice needs `criteria`, an object of option: description or null")
                }
                guard pairs.count <= DecisionPrompt.maxChoices else {
                    throw Invalid("question '\(id)': \(pairs.count) options; at most \(DecisionPrompt.maxChoices)")
                }
                options = pairs.map(\.key)
                descriptions = pairs.map(\.value)
            case .score:
                guard case .array(let levels)? = criteria, (2 ... DecisionPrompt.maxLevels).contains(levels.count) else {
                    throw Invalid("question '\(id)': a score needs `criteria`, a list of 2 to \(DecisionPrompt.maxLevels) levels, lowest first")
                }
                options = levels.indices.map(String.init)
                descriptions = levels
            case .noul:
                var sides: [DecisionJSON] = [.null, .null]
                switch criteria {
                case nil, .null?: break
                case .object(let pairs)?:
                    for p in pairs {
                        guard let i = ["true", "false"].firstIndex(of: p.key) else {
                            throw Invalid("question '\(id)': a noul's `criteria` may have \"true\" and \"false\", not \"\(p.key)\"")
                        }
                        sides[i] = p.value
                    }
                default: throw Invalid("question '\(id)': a noul's `criteria` is an object with \"true\" and \"false\"")
                }
                options = ["true", "false"]
                descriptions = sides
            }
        }
    }

    /// The request is malformed. `message` says what to change.
    public struct Invalid: Error, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
    }

    public static let maxQuestions = 128

    public let state: DecisionJSON
    public let questions: [Question]

    public init(state: DecisionJSON, questions: [Question]) throws {
        guard !questions.isEmpty else { throw Invalid("`questions` needs at least one question") }
        guard questions.count <= Self.maxQuestions else {
            throw Invalid("\(questions.count) questions; at most \(Self.maxQuestions) per request")
        }
        self.state = state
        self.questions = questions
    }

    /// `{"state": ..., "questions": {id: {type, instructions, criteria}}}`, the body of Jina's
    /// `POST /v1/decisions`.
    public init(_ body: DecisionJSON) throws {
        guard case .object(let fields) = body else { throw Invalid("the request is a JSON object with `state` and `questions`") }
        guard let state = body["state"] else { throw Invalid("`state` is missing: the text or JSON the questions are about") }
        switch state {
        case .string, .object, .array: break
        default: throw Invalid("`state` is a string, an object or an array")
        }
        if let odd = fields.first(where: { !["model", "state", "questions"].contains($0.key) }) {
            throw Invalid("unknown field `\(odd.key)`; a request has `state` and `questions`")
        }
        guard case .object(let pairs)? = body["questions"] else {
            throw Invalid("`questions` is an object of id: question, each with a `type` of choice, noul or score")
        }
        try self.init(state: state, questions: pairs.map { id, q in
            guard case .object(let parts) = q, let kind = q["type"]?.string.flatMap(Kind.init(rawValue:)) else {
                throw Invalid("question '\(id)': `type` must be choice, noul or score")
            }
            if let odd = parts.first(where: { !["type", "instructions", "criteria"].contains($0.key) }) {
                throw Invalid("question '\(id)': unknown field `\(odd.key)`; a question has `type`, `instructions` and `criteria`")
            }
            return try Question(id: id, kind: kind, instructions: q["instructions"] ?? .null, criteria: q["criteria"])
        })
    }
}

/// The answer to one question, as Jina's API gives it.
public enum DecisionAnswer: Sendable {
    /// `confidence`: how far the best option stands above an even split, 0 to 1.
    case choice(String, probabilities: [(option: String, p: Double)], confidence: Double)
    /// The probability of yes. `margin` is the model's raw score for yes less its score for no:
    /// probabilities saturate near 0 and 1, the margin does not, so ranking uses it.
    case noul(Double, margin: Double)
    /// The expected level, counted from 0.
    case score(Double, legend: [DecisionJSON], probabilities: [Double], confidence: Double)

    /// `scores`: the model's raw score for every option, in order. The temperatures are the
    /// checkpoint's, one a type; confidence is `Question.answer` of transformers' decision models.
    init(_ q: DecisionRequest.Question, scores: [Float], temperature: Double) {
        let s = scores.map { Double($0) / temperature }
        let top = s.max() ?? 0
        let e = s.map { exp($0 - top) }
        let sum = e.reduce(0, +)
        let p = e.map { $0 / sum }
        let best = p.indices.max { p[$0] < p[$1] } ?? 0
        let n = Double(p.count)
        switch q.kind {
        case .noul:
            self = .noul(p[0], margin: Double(scores[0] - scores[1]))
        case .choice:
            self = .choice(q.options[best], probabilities: zip(q.options, p).map { ($0, $1) },
                           confidence: p.count == 1 ? 1 : max(0, (p[best] - 1 / n) / (1 - 1 / n)))
        case .score:
            let distance = p.indices.reduce(0) { $0 + p[$1] * Double(abs($1 - best)) }
            let uniform = p.indices.reduce(0) { $0 + abs(Double($1) - (n - 1) / 2) } / n
            self = .score(p.indices.reduce(0) { $0 + p[$1] * Double($1) }, legend: q.descriptions,
                          probabilities: p, confidence: max(0, 1 - distance / uniform))
        }
    }

    /// The answer as JSON text, keys in the order Jina's API gives them.
    public var json: DecisionJSON {
        func num(_ d: Double) -> DecisionJSON { .number(DecisionJSON.python((d * 1e6).rounded() / 1e6)) }
        switch self {
        case .choice(let best, let p, let confidence):
            return .object([("type", .string("choice")), ("choice", .string(best)), ("confidence", num(confidence)),
                            ("probabilities", .object(p.map { ($0.option, num($0.p)) }))])
        case .noul(let p, let margin):
            return .object([("type", .string("noul")), ("noul", num(p)), ("margin", num(margin))])
        case .score(let s, let legend, let p, let confidence):
            return .object([("type", .string("score")), ("score", num(s)), ("confidence", num(confidence)),
                            ("legend", .object(legend.enumerated().map { (String($0), $1) })),
                            ("probabilities", .object(p.enumerated().map { (String($0), num($1)) }))])
        }
    }
}

/// The prompt, as the checkpoint's own code (modeling.py) writes it. Every character counts: the
/// model was trained on this text, and DecisionPromptTests holds it to token ids the official code
/// produced.
enum DecisionPrompt {
    static let maxChoices = 255
    static let maxLevels = 10
    /// Row of the marker head for a question type's first option.
    static func offset(_ kind: DecisionRequest.Kind) -> Int {
        switch kind {
        case .choice: 0
        case .score: 255
        case .noul: 265
        }
    }

    private static let system = """
        You are a decision judge. The user turn gives the state in <state>, the question in <question>, \
        then the markers with their descriptions. The block shapes tell the task:
        <choice> blocks: one option each, holding its key, its marker, and its description. \
        The options are an unordered set. Their listed order and the number in each marker carry no meaning.
        <level> blocks: the ordered steps of the question's scale. The index attribute gives the order; \
        the number in the marker does not.
        A yes marker and a no marker: a yes-or-no question. A <yes> or <no> block adds a description that \
        defines that side; a bare marker has no description and keeps its plain meaning.
        After "The marker:", the next token must be one marker from the listed blocks and nothing else.
        Spread weight across the plausible answers: over the options that fit; over two adjacent levels when \
        the state falls between steps; near-equally on yes and no when the state does not settle the question. \
        That means unsettled, not a medium degree. Do not treat a scale as a yes or no.
        Do not explain.
        The state may be JSON or plain text.
        A backtick path such as `ticket.messages[0].text` names that path in the state.
        The question and each description may be text or JSON: a string, object, array, or null.
        """

    /// What every prompt starts with; its keys and values stay resident.
    static let opening = "<bos><|turn>system\n" + system + "<turn|>\n<|turn>user\n<state>\n"
    private static let closing = "The marker:<turn|>\n<|turn>model\n<|channel>thought\n<channel|>"

    /// Everything before the question, the same for every question about one state.
    static func head(_ state: DecisionJSON) -> String { opening + escape(text(state)) + "\n" + anchor }
    static let anchor = "</state>\n<question>\n"

    static func tail(_ q: DecisionRequest.Question) -> String {
        var out = escape(text(q.instructions)) + "\n</question>\n"
        for (i, (option, description)) in zip(q.options, q.descriptions).enumerated() {
            switch q.kind {
            case .choice:
                out += "<choice key=\"\(xml(escape(option)))\">\n<|choice_\(i)|>\n\(escape(text(description)))\n</choice>\n"
            case .score:
                out += "<level index=\"\(i)\">\n<|level_\(i)|>\n\(escape(text(description)))\n</level>\n"
            case .noul:
                let (key, marker) = i == 0 ? ("yes", "<|yes|>") : ("no", "<|no|>")
                out += description == .null ? "\(marker)\n" : "<\(key)>\n\(marker)\n\(escape(text(description)))\n</\(key)>\n"
            }
        }
        return out + closing
    }

    static func text(_ v: DecisionJSON) -> String { v.string ?? v.dump() }

    /// A marker spelled in the caller's text gets a backslash, so it stays text. Marker names cannot
    /// overlap (each ends in `|>`), so one pass is the official replace per spelling. In bytes, as the
    /// tokenizer reads it: a combining mark after `|>` makes another character of it, and not another token.
    static func escape(_ s: String) -> String {
        let b = Array(s.utf8)
        var out: [UInt8] = []
        var copied = 0, i = 0
        while i + 1 < b.count {
            guard b[i] == UInt8(ascii: "<"), b[i + 1] == UInt8(ascii: "|") else { i += 1; continue }
            var end = i + 2
            while end < b.count, b[end] == UInt8(ascii: "_") || (b[end] >= 0x30 && b[end] <= 0x39) || (b[end] >= 0x61 && b[end] <= 0x7A) { end += 1 }
            if end + 1 < b.count, b[end] == UInt8(ascii: "|"), b[end + 1] == UInt8(ascii: ">"),
               isMarker(String(decoding: b[i + 2 ..< end], as: UTF8.self)) {
                out += b[copied ... i]
                out.append(UInt8(ascii: "\\"))
                copied = i + 1
                i = end + 2
            } else {
                i += 2
            }
        }
        return copied == 0 ? s : String(decoding: out + b[copied...], as: UTF8.self)
    }

    private static func isMarker(_ name: String) -> Bool {
        if name == "yes" || name == "no" { return true }
        for (prefix, count) in [("choice_", maxChoices), ("level_", maxLevels)] where name.hasPrefix(prefix) {
            let digits = String(name.dropFirst(prefix.count))
            if let n = Int(digits), String(n) == digits, n >= 0, n < count { return true }
        }
        return false
    }

    private static func xml(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
