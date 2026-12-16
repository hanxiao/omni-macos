import CryptoKit
import Foundation
import MLX
import MLXFast
import Tokenizers

/// jina-decision-v1 on this Mac: one state, up to 128 named questions, a probability for every option.
///
/// The model is Gemma 4 26B-A4B (30 layers; every layer runs a dense MLP beside a mixture of 128
/// experts, 8 a token) with a marker head in place of the vocabulary's. It never generates: an answer
/// is the marker head read at the prompt's last token. So this engine is a prefill and nothing else,
/// and what makes it fast is what a prefill can do that a decode cannot:
///
///   - the experts' rows are sorted by expert, so MLX runs each expert once over all its tokens;
///   - the questions about one state run together, side by side in one step, each seeing the state and
///     itself (`Step`); the last layer runs its feed-forward for one token a question;
///   - the prompt's opening (the same in every request) and the last states asked about keep their keys
///     and values, and a state that begins as a kept one did goes on from there;
///   - the word table is read on the CPU from the mapped file and never reaches the GPU.
///
/// Calls are serial: the caller holds the GPU turn (DecisionModelHost in the app).
public final class DecisionModel: @unchecked Sendable {
    static let layers = 30, hidden = 2816, heads = 16, experts = 128, chosen = 8
    static let vocabulary = 262_144, window = 1024
    static let eps: Float = 1e-6
    /// The longest prompt answered. The checkpoint serves 32K (jina.ai, the model's post).
    public static let maxTokens = 32_768

    struct Layer {
        let full: Bool
        let inputNorm, postAttentionNorm, preFFNorm, postFFNorm, postFFNorm1, postFFNorm2, preFFNorm2: MLXArray
        let qNorm, kNorm: MLXArray
        let q, k, o, gate, up, down, router, expertGateUp, expertDown: DecisionWeights.Matrix
        let v: DecisionWeights.Matrix?
        let routerScale, expertScale, scalar: MLXArray
    }

    /// One layer's keys and values, (1, heads, tokens, width), already rotated.
    struct KV { var keys: MLXArray; var values: MLXArray }

    /// Everything before some point of a prompt, run. A sliding layer keeps what the next token looks
    /// back on (window - 1 tokens) and `slack` more, so a prefix can be cut that much shorter and go on.
    struct Prefix {
        var ids: [Int32]
        var kv: [KV]
        var bytes: Int { kv.reduce(0) { $0 + $1.keys.nbytes + $1.values.nbytes } }
        static let slack = 64

        /// How much of `other` this prefix can stand for: their common beginning, when the sliding
        /// layers (the first is one) still hold the window before it.
        func reach(_ other: [Int32]) -> Int {
            guard let held = kv.first?.keys.dim(2) else { return 0 }
            var n = 0
            let most = min(ids.count, other.count)
            while n < most, ids[n] == other[n] { n += 1 }
            return held == ids.count || held - (ids.count - n) >= DecisionModel.window - 1 ? n : 0
        }

        func cut(to n: Int) -> Prefix {
            let drop = ids.count - n
            guard drop > 0 else { return self }
            guard n > 0 else { return Prefix(ids: [], kv: []) }
            return Prefix(ids: Array(ids[..<n]), kv: kv.map {
                let keep = $0.keys.dim(2) - drop
                return KV(keys: $0.keys[0..., 0..., ..<keep], values: $0.values[0..., 0..., ..<keep])
            })
        }
    }

    /// What one step runs: tokens that go on from a prefix, then whole questions, each going on from
    /// those tokens and blind to the other questions.
    struct Step {
        var trunk: [Int32]
        var branches: [[Int32]] = []
        var count: Int { trunk.count + branches.reduce(0) { $0 + $1.count } }
    }

    let tokenizer: Tokenizer
    let weights: DecisionWeights
    let stack: [Layer]
    let norm, head, marks: MLXArray
    let fullFreqs: MLXArray
    let temperatures: [DecisionRequest.Kind: Double]
    private var opening: Prefix?
    /// The last states asked about, newest first.
    private var states: [Prefix] = []
    private let keptStates = 2
    /// Most the kept states may hold: 0.9 GB is a 32K one.
    private let keptBytes: Int

    /// Scores already worked out, by prompt. The same prompt run beside other questions, or on a state
    /// kept from an earlier one, takes other kernels and rounds differently in bf16 (docs/DECISION.md,
    /// "The same question twice"); asked again it gets the same numbers, and at once.
    private var answered: [SHA256Digest: [Float]] = [:]
    private static let answeredMost = 4096

    /// What the weights occupy on the GPU.
    public var weightBytes: Int { weights.gpuBytes }

    public init(modelDir: URL) async throws {
        let dir = modelDir.resolvingSymlinksInPath()
        let manifest = try DecisionModelCatalog.manifest(at: dir)
        tokenizer = try await AutoTokenizer.from(directory: dir)
        let w = try DecisionWeights(dir: dir)
        weights = w
        temperatures = try Dictionary(uniqueKeysWithValues: [DecisionRequest.Kind.choice, .noul, .score].map {
            guard let t = manifest.temperatures[$0.rawValue], t > 0 else { throw OmniError.model("no temperature for \($0.rawValue)") }
            return ($0, t)
        })
        keptBytes = ProcessInfo.processInfo.physicalMemory >= 48 << 30 ? 2 << 30 : 512 << 20
        let scalars = try w.array("scalars")
        stack = try (0 ..< Self.layers).map { i in
            func a(_ n: String) throws -> MLXArray { try w.array("layers.\(i).\(n)") }
            func m(_ n: String) throws -> DecisionWeights.Matrix { try w.matrix("layers.\(i).\(n)") }
            let full = i % 6 == 5
            return Layer(
                full: full,
                inputNorm: try a("input_layernorm"), postAttentionNorm: try a("post_attention_layernorm"),
                preFFNorm: try a("pre_feedforward_layernorm"), postFFNorm: try a("post_feedforward_layernorm"),
                postFFNorm1: try a("post_feedforward_layernorm_1"), postFFNorm2: try a("post_feedforward_layernorm_2"),
                preFFNorm2: try a("pre_feedforward_layernorm_2"),
                qNorm: try a("q_norm"), kNorm: try a("k_norm"),
                q: try m("q"), k: try m("k"), o: try m("o"), gate: try m("gate"), up: try m("up"), down: try m("down"),
                router: try m("router"), expertGateUp: try m("egu"), expertDown: try m("edown"),
                v: full ? nil : try m("v"),
                routerScale: try a("rscale") * MLXArray(Float(1) / Float(Self.hidden).squareRoot()).asType(.bfloat16),
                expertScale: try a("pes"), scalar: scalars[i ..< i + 1])
        }
        norm = try w.array("norm").asType(.float32)
        head = try w.array("head").asType(.float32)
        marks = try w.array("marks")
        // Full-attention layers turn a quarter of each head's width; the rest keeps frequency zero.
        let turned = (0 ..< 64).map { powf(1_000_000, Float(2 * $0) / 512) }
        fullFreqs = MLXArray(turned + [Float](repeating: .infinity, count: 192))
        eval([norm, head, fullFreqs] + stack.flatMap { [$0.routerScale, $0.scalar] })
    }

    // MARK: - Answering

    /// Answers in the order of `request.questions`, and the tokens of all the prompts. `shouldContinue`
    /// is asked between layers, a few milliseconds apart; false ends the call with CancellationError.
    public func answer(_ request: DecisionRequest, shouldContinue: () -> Bool = { true }) throws -> (answers: [DecisionAnswer], tokens: Int) {
        let (head, prompts) = try prompts(request)
        for (q, ids) in zip(request.questions, prompts) where ids.count > Self.maxTokens {
            throw DecisionRequest.Invalid("question '\(q.id)' with its state is \(ids.count) tokens; at most \(Self.maxTokens)")
        }
        let keys = prompts.map { ids in ids.withUnsafeBytes { SHA256.hash(data: $0) } }
        let new = prompts.indices.filter { answered[keys[$0]] == nil }
        if !new.isEmpty {
            let rows = try scores(new.map { prompts[$0] }, head: head, shouldContinue: shouldContinue)
            if answered.count > Self.answeredMost { answered = answered.filter { keys.contains($0.key) } }
            for (i, row) in zip(new, rows) { answered[keys[i]] = row }
        }
        let answers = zip(request.questions, keys).map { q, key in
            let row = answered[key]!, at = DecisionPrompt.offset(q.kind)
            return DecisionAnswer(q, scores: Array(row[at ..< at + q.options.count]), temperature: temperatures[q.kind]!)
        }
        return (answers, prompts.reduce(0) { $0 + $1.count })
    }

    /// The tokens of each question's prompt, and of what they all begin with.
    public func prompts(_ request: DecisionRequest) throws -> (head: [Int32], prompts: [[Int32]]) {
        let text = DecisionPrompt.head(request.state)
        let head = try encode(text)
        // The state is tokenized once. A token boundary that stands in the whole text stands when the
        // text is cut there (merges on one side never see the other), and the state's closing tag
        // starts at one: so a question is read from that tag on, after the state's own tokens.
        let anchor = try encode(DecisionPrompt.anchor)
        let shared = head.count - anchor.count
        let split = shared > 0 && head[shared...].elementsEqual(anchor)
        return (head, try request.questions.map { q in
            let tail = DecisionPrompt.tail(q)
            if split {
                let ids = try encode(DecisionPrompt.anchor + tail)
                if ids.starts(with: anchor.dropLast()) { return head[..<shared] + ids }
            }
            return try encode(text + tail)
        })
    }

    public static var openingText: String { DecisionPrompt.opening }

    public func encode(_ text: String) throws -> [Int32] {
        try tokenizer.encode(text: text, addSpecialTokens: false).map(Int32.init)
    }

    /// All 267 marker scores at the last token of each prompt. `head`: the tokens the prompts begin with.
    public func scores(_ prompts: [[Int32]], head: [Int32], shouldContinue: () -> Bool = { true }) throws -> [[Float]] {
        // The newline before a question can join the question's first token, so what is shared stops one
        // token short of the head.
        let trunk = Array(head.dropLast())
        guard prompts.allSatisfy({ $0.count > trunk.count && $0.starts(with: trunk) }) else {
            // Not how any text has been seen to tokenize. Alone, on the opening; at worst from nothing.
            guard prompts.count > 1 else {
                let opening = try openingPrefix().ids
                return try scores(prompts, head: trunk.count > opening.count ? opening + [0] : [0], shouldContinue: shouldContinue)
            }
            return try prompts.map { try scores([$0], head: head, shouldContinue: shouldContinue)[0] }
        }
        var prefix = try longestPrefix(of: trunk)
        var rows = [[Float]](repeating: [], count: prompts.count)
        var rest = trunk[prefix.ids.count...]
        // Longest first, so the questions too long to share a step are run alone and first.
        var waiting = prompts.indices.sorted { prompts[$0].count > prompts[$1].count }[...]
        var kept = rest.isEmpty
        func finishTrunk(leaving: Int) throws {
            while !rest.isEmpty, rest.count + leaving > Self.most {
                let n = rest.count <= Self.most ? rest.count : Self.step
                prefix = try run(Step(trunk: Array(rest.prefix(n))), after: prefix, shouldContinue).prefix
                rest = rest.dropFirst(n)
            }
        }
        while let first = waiting.first {
            let length = prompts[first].count - trunk.count
            if length > Self.most {
                try finishTrunk(leaving: Self.most)
                if !kept { keep(prefix); kept = true }
                var own = prefix, tail = prompts[first][trunk.count...]
                while tail.count > Self.most {
                    own = try run(Step(trunk: Array(tail.prefix(Self.step))), after: own, shouldContinue).prefix
                    tail = tail.dropFirst(Self.step)
                }
                rows[first] = try run(Step(trunk: [], branches: [Array(tail)]), after: own, shouldContinue).rows[0]
                waiting = waiting.dropFirst()
                continue
            }
            try finishTrunk(leaving: length)
            var step = Step(trunk: Array(rest)), asked: [Int] = []
            while let i = waiting.first(where: { step.count + prompts[$0].count - trunk.count <= Self.most }) {
                step.branches.append(Array(prompts[i][trunk.count...]))
                asked.append(i)
                waiting.removeAll { $0 == i }
            }
            let out = try run(step, after: prefix, shouldContinue)
            for (i, row) in zip(asked, out.rows) { rows[i] = row }
            prefix = out.prefix
            rest = []
            if !kept { keep(prefix); kept = true }
        }
        return rows
    }

    private func openingPrefix() throws -> Prefix {
        if let opening { return opening }
        // Less its last token, which the state's first characters can join.
        let ids = Array(try encode(DecisionPrompt.opening).dropLast())
        let p = settled(try run(Step(trunk: ids), after: Prefix(ids: [], kv: []), { true }).prefix)
        opening = p
        return p
    }

    private func longestPrefix(of trunk: [Int32]) throws -> Prefix {
        let opening = try openingPrefix(), plain = opening.reach(trunk)
        guard let i = states.indices.max(by: { states[$0].reach(trunk) < states[$1].reach(trunk) }),
              case let reach = states[i].reach(trunk), reach > plain else { return opening.cut(to: plain) }
        states.insert(states.remove(at: i), at: 0)
        return states[0].cut(to: reach)
    }

    private func keep(_ p: Prefix) {
        guard p.bytes <= keptBytes, !states.contains(where: { $0.ids == p.ids }) else { return }
        // One that the new state begins with is of no more use.
        states.removeAll { $0.reach(p.ids) >= $0.ids.count - Prefix.slack }
        states.insert(settled(p), at: 0)
        while states.count > keptStates || states.reduce(0, { $0 + $1.bytes }) > keptBytes { states.removeLast() }
    }

    /// The keys and values in buffers of their own: a slice holds on to all it was cut from.
    private func settled(_ p: Prefix) -> Prefix {
        let q = Prefix(ids: p.ids, kv: p.kv.map { KV(keys: contiguous($0.keys), values: contiguous($0.values)) })
        eval(q.kv.flatMap { [$0.keys, $0.values] })
        return q
    }

    /// Load everything a first answer needs: the kernels compiled, the pages on the GPU, the opening kept.
    public func warmUp() throws { _ = try openingPrefix() }

    /// Forget what was asked.
    public func forget() { states = []; answered = [:] }

    // MARK: - The forward pass

    /// Tokens a step, and the most the last step of a prompt takes rather than leave a few for another.
    /// Measured on an M3 Ultra (docs/DECISION.md): 512 runs 6% slower, 2,048 no faster.
    static let step = 1024, most = 1280

    /// Run `step` after `prefix`: the marker scores at the last token of each question, and the prefix
    /// the trunk makes.
    private func run(_ step: Step, after prefix: Prefix, _ shouldContinue: () -> Bool) throws -> (rows: [[Float]], prefix: Prefix) {
        guard shouldContinue() else { throw CancellationError() }
        let place = Placement(step, after: prefix.ids.count)
        var h = try embed(step.trunk + step.branches.flatMap { $0 })
        var kv: [KV] = []
        kv.reserveCapacity(stack.count)
        var submitted: MLXArray?
        for (i, layer) in stack.enumerated() {
            let last = i == stack.count - 1
            let (attended, kept) = attention(layer, rmsNorm(h, layer.inputNorm), prefix.kv.isEmpty ? nil : prefix.kv[i], place, last: last)
            kv.append(kept)
            guard let attended else { break }           // the last layer of a step that asks nothing
            if last { h = h[place.ends] }
            h = h + rmsNorm(attended, layer.postAttentionNorm)
            let f = rmsNorm(h, layer.preFFNorm)
            let dense = layer.down(Self.geglu(layer.gate(f), layer.up(f)))
            let both = rmsNorm(dense, layer.postFFNorm1) + rmsNorm(mixture(layer, h), layer.postFFNorm2)
            h = (h + rmsNorm(both, layer.postFFNorm)) * layer.scalar
            guard !last else { break }
            // A layer at a time, one running and one waiting: the GPU never stands idle, and whoever
            // else wants it waits for two layers and not for the step.
            asyncEval(h, kept.keys, kept.values)
            if let submitted { eval(submitted) }
            submitted = h
            guard shouldContinue() else { throw CancellationError() }
        }
        let grown = Prefix(ids: prefix.ids + step.trunk, kv: kv)
        guard !step.branches.isEmpty else {
            eval(kv[kv.count - 1].keys, kv[kv.count - 1].values)
            return ([], grown)
        }
        // In fp32: bf16 has a grid of 1/16 at the size these scores have, and a noul's temperature
        // turns one step of it into a third of a logit.
        let scores = matmul(MLXFast.rmsNorm(h.asType(.float32), weight: norm, eps: Self.eps), head.T)
        let flat = scores.asArray(Float.self), width = head.dim(0)
        return (step.branches.indices.map { Array(flat[$0 * width ..< ($0 + 1) * width]) }, grown)
    }

    /// Where a step's tokens stand: their positions, and which earlier ones each may look at.
    private struct Placement {
        let start: Int                          // tokens before the step
        let trunk: Int
        let count: Int
        let forked: Bool                        // more than one question: positions repeat
        let positions: MLXArray                 // (count)
        let branch: MLXArray                    // (count), -1 for the trunk
        let ends: MLXArray                      // each question's last token

        init(_ step: Step, after start: Int) {
            self.start = start
            let trunk = step.trunk.count
            self.trunk = trunk
            count = step.count
            forked = step.branches.count > 1
            var p = (0 ..< trunk).map { Int32(start + $0) }, b = [Int32](repeating: -1, count: trunk), e: [Int32] = []
            for (i, branch) in step.branches.enumerated() {
                p += branch.indices.map { Int32(start + trunk + $0) }
                b += [Int32](repeating: Int32(i), count: branch.count)
                e.append(Int32(p.count - 1))
            }
            positions = MLXArray(p); branch = MLXArray(b); ends = MLXArray(e)
        }

        /// `past`: how many tokens before the step the layer holds.
        func mask(past: Int, window: Int?, rows: MLXArray?) -> MLXFast.ScaledDotProductAttentionMaskMode {
            if !forked, window == nil || past + count <= window! { return rows == nil ? .causal : .none }
            let at = concatenated([MLXArray(Int32(start - past) ..< Int32(start)), positions]).expandedDimensions(axis: 0)
            let of = concatenated([MLXArray.full([past], values: MLXArray(Int32(-1))), branch]).expandedDimensions(axis: 0)
            let row = (rows.map { positions[$0] } ?? positions).expandedDimensions(axis: 1)
            let mine = (rows.map { branch[$0] } ?? branch).expandedDimensions(axis: 1)
            var seen = (at .<= row) .&& ((of .== Int32(-1)) .|| (of .== mine))
            if let window { seen = seen .&& (at .> row - Int32(window)) }
            return .array(seen)
        }
    }

    private func embed(_ ids: [Int32]) throws -> MLXArray {
        let words = try weights.words(ids, hidden: Self.hidden, scale: Float(Self.hidden).squareRoot())
        let own = ids.indices.filter { ids[$0] >= Self.vocabulary }
        guard !own.isEmpty else { return words }
        let rows = marks[MLXArray(own.map { ids[$0] - Int32(Self.vocabulary) })].asType(.float32) * Float(Self.hidden).squareRoot()
        words[MLXArray(own.map(Int32.init))] = rows.asType(.bfloat16)
        return words
    }

    private func rmsNorm(_ x: MLXArray, _ w: MLXArray) -> MLXArray { MLXFast.rmsNorm(x, weight: w, eps: Self.eps) }

    /// The output, and the keys and values of everything up to the end of the trunk. In the last layer
    /// only the questions' last tokens have an output, and there is none without a question.
    private func attention(_ l: Layer, _ x: MLXArray, _ past: KV?, _ place: Placement, last: Bool) -> (MLXArray?, KV) {
        let n = x.dim(0), width = l.full ? 512 : 256, groups = l.full ? 2 : 8
        /// (tokens, heads, width) -> (1, heads, tokens, width), turned by each token's position.
        func rope(_ t: MLXArray, rows: MLXArray?) -> MLXArray {
            let base: Float? = l.full ? nil : 10_000, freqs = l.full ? fullFreqs : nil
            guard place.forked || rows != nil else {
                return MLXFast.RoPE(t.expandedDimensions(axis: 0).transposed(0, 2, 1, 3), dimensions: width, traditional: false, base: base,
                                    scale: 1, offset: place.start, freqs: freqs)
            }
            let at = rows.map { place.positions[$0] } ?? place.positions
            return MLXFast.RoPE(t.expandedDimensions(axis: 2), dimensions: width, traditional: false, base: base, scale: 1, offset: at, freqs: freqs)
                .transposed(2, 1, 0, 3)
        }
        let k0 = l.k(x).reshaped([n, groups, width])
        let v0 = l.v?(x).reshaped([n, groups, width]) ?? k0          // full attention shares them
        var keys = rope(rmsNorm(k0, l.kNorm), rows: nil)
        var values = MLXFast.rmsNorm(v0, weight: MLXArray.mlxNone, eps: Self.eps).transposed(1, 0, 2).expandedDimensions(axis: 0)
        let held = past?.keys.dim(2) ?? 0
        if let past {
            keys = concatenated([past.keys, keys], axis: 2)
            values = concatenated([past.values, values], axis: 2)
        }
        func cut(_ from: Int, _ to: Int) -> KV {
            from == 0 && to == keys.dim(2) ? KV(keys: keys, values: values)
                : KV(keys: keys[0..., 0..., from ..< to], values: values[0..., 0..., from ..< to])
        }
        let end = held + place.trunk
        let kept = cut(l.full ? 0 : max(0, end - (Self.window - 1 + Prefix.slack)), end)
        if last, place.ends.size == 0 { return (nil, kept) }
        let rows = last ? place.ends : nil
        let q = rope(rmsNorm(l.q(rows.map { x[$0] } ?? x).reshaped([-1, Self.heads, width]), l.qNorm), rows: rows)
        // What lies before the window of the step's first token is left out: often no mask is needed then.
        let before = l.full ? held : min(held, Self.window - 1)
        let seen = cut(held - before, keys.dim(2))
        let y = MLXFast.scaledDotProductAttention(queries: q, keys: seen.keys, values: seen.values, scale: 1,
                                                  mask: place.mask(past: before, window: l.full ? nil : Self.window, rows: rows))
        return (l.o(y.transposed(0, 2, 1, 3).reshaped([-1, Self.heads * width])), kept)
    }

    /// Compiled, called by this engine alone and never inside another compiled function: the lock order
    /// that deadlocks (CLAUDE.md, "MLX-SWIFT COMPILED FUNCTIONS") cannot form.
    private static let geglu: @Sendable (MLXArray, MLXArray) -> MLXArray = {
        let f: @Sendable ([MLXArray]) -> [MLXArray] = compile(shapeless: true) { a in
            let g = a[0]
            return [0.5 * g * (1 + tanh(Float(0.7978845608028654) * (g + Float(0.044715) * g * g * g))) * a[1]]
        }
        return { f([$0, $1])[0] }
    }()

    /// The mixture of experts over rows (n, hidden). Every token picks 8 of 128; the n x 8 rows are
    /// put in the order of their expert, so the product runs each expert once over a block of rows.
    private func mixture(_ l: Layer, _ h: MLXArray) -> MLXArray {
        let n = h.dim(0), k = Self.chosen
        let s = l.router(rmsNorm(h, l.routerScale)).asType(.float32)
        let picked = argPartition(s, kth: -k, axis: -1)[0..., (Self.experts - k)...]
        let weight = softmax(takeAlong(s, picked, axis: -1), axis: -1) * l.expertScale[picked]
        let x = rmsNorm(h, l.preFFNorm2).expandedDimensions(axis: 1)
        let flat = picked.flattened()
        let order = argSort(flat)
        let rows = x[floorDivide(order, MLXArray(UInt32(k)))], experts = flat[order]
        let both = split(l.expertGateUp.gather(rows, experts, sorted: true), parts: 2, axis: -1)
        let y = l.expertDown.gather(Self.geglu(both[0], both[1]), experts, sorted: true)
        let back = y[argSort(order)].reshaped([n, k, Self.hidden])
        return (back * weight.expandedDimensions(axis: -1).asType(back.dtype)).sum(axis: 1)
    }
}
