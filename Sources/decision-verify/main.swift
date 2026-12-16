import Foundation
import MLX
import OmniKit

// Numeric gate and benchmark for the Swift port of jina-decision-v1 (docs/DECISION.md).
//
//   decision-verify ref <build dir> <requests.jsonl> <ref.jsonl>
//       Token ids and scores against the official checkpoint's (Tools/decision/ref_dump.py).
//   decision-verify bench <build dir> <prepared.jsonl> [--out scores.jsonl] [--limit N]
//       Raw scores for prepared questions (Tools/decision/prepare_bench.py): speed, and a file that
//       grade.py compares with any other run.
//   decision-verify speed <build dir> [tokens...]
//       Load time, then prefill speed by length, and the cost of a question on a state already run.
//   decision-verify self <build dir> <requests.jsonl>
//       Questions asked together, again, and of a state that grew, against each asked alone and fresh.
//   decision-verify ask <build dir> <request.json>
//       One request, answered as the app serves it.

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
func lines(_ path: String) -> [[String: Any]] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return text.split(separator: "\n").map { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) ?? [:] }
}
func gb(_ n: Int) -> String { String(format: "%.2f GB", Double(n) / 1e9) }
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return Int(info.phys_footprint)
}
func spread(_ scores: [Double], _ t: Double) -> [Double] {
    let top = scores.max() ?? 0, e = scores.map { exp(($0 - top) / t) }, sum = e.reduce(0, +)
    return e.map { $0 / sum }
}
let temperature = ["choice": 0.86, "noul": 0.174, "score": 0.603]
let offset = ["choice": 0, "score": 255, "noul": 265]

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fail("usage: decision-verify ref|bench|speed|self|ask <build dir> ...") }
let t0 = now()
let model = try await DecisionModel(modelDir: URL(fileURLWithPath: args[1]))
let t1 = now()
try model.warmUp()
print(String(format: "load %.2f s, warm-up %.2f s, weights ", t1 - t0, now() - t1) + gb(model.weightBytes) + ", footprint " + gb(footprint()))

switch args[0] {
case "ref":
    var requests: [DecisionRequest] = []
    for line in try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n") {
        let j = try DecisionJSON(parsing: String(line))
        requests.append(try DecisionRequest(.object([("state", j["state"]!), ("questions", j["questions"]!)])))
    }
    var idsWrong = 0, flips = 0, n = 0, worst = 0.0, worstTV = 0.0
    for r in lines(args[3]) {
        let request = requests[r["row"] as! Int]
        guard let q = request.questions.first(where: { $0.id == r["q"] as? String }) else { fail("no question \(r["q"] ?? "")") }
        let want = (r["ids"] as! [Int]).map(Int32.init)
        let (head, prompts) = try model.prompts(DecisionRequest(state: request.state, questions: [q]))
        let ids = prompts[0]
        let t = now()
        let row = try model.scores([want], head: head)[0]
        let ms = (now() - t) * 1000
        let theirs = (r["scores"] as! [Any]).map { ($0 as! NSNumber).doubleValue }
        let at = offset[q.kind.rawValue]!
        let ours = row[at ..< at + theirs.count].map(Double.init)
        let p = spread(theirs, temperature[q.kind.rawValue]!), o = spread(ours, temperature[q.kind.rawValue]!)
        let tv = zip(p, o).reduce(0) { $0 + abs($1.0 - $1.1) } / 2
        let d = zip(theirs, ours).map { abs($0 - $1) }.max()!
        let flip = p.indices.max { p[$0] < p[$1] } != o.indices.max { o[$0] < o[$1] }
        n += 1; if ids != want { idsWrong += 1 }; if flip { flips += 1 }
        worst = max(worst, d); worstTV = max(worstTV, tv)
        print(String(format: "%-10@ %-9@ %6d tokens  ids %@  max score diff %.3f  TV %.4f%@  %.0f ms", r["id"] as! NSString, q.id as NSString,
                     want.count, (ids == want ? "same" : "DIFFER") as NSString, d, tv, (flip ? "  FLIP" : "") as NSString, ms))
    }
    print("\(n) questions: ids differ in \(idsWrong), best option differs in \(flips), worst score diff \(String(format: "%.3f", worst)), worst TV \(String(format: "%.4f", worstTV))")

case "bench":
    var rows = lines(args[2])
    if let i = args.firstIndex(of: "--limit") { rows = Array(rows.prefix(Int(args[i + 1])!)) }
    var out = ""
    let opening = try model.encode(DecisionModel.openingText)
    let t = now()
    var tokens = 0
    for (i, r) in rows.enumerated() {
        let ids = (r["ids"] as! [Int]).map(Int32.init)
        let row = try model.scores([ids], head: opening)[0]
        let at = r["offset"] as! Int, count = (r["options"] as! [Any]).count
        out += "{\"i\":\(i),\"scores\":\(row[at ..< at + count].map { "\($0)" }.joined(separator: ",").wrapped)}\n"
        tokens += ids.count - opening.count
    }
    let dt = now() - t
    print(String(format: "%d questions in %.1f s: %.1f ms each, %.0f tok/s, MLX peak ", rows.count, dt, dt * 1000 / Double(rows.count), Double(tokens) / dt) + gb(GPU.peakMemory))
    if let i = args.firstIndex(of: "--out") { try out.write(toFile: args[i + 1], atomically: true, encoding: .utf8) }

case "speed":
    let words = "the harbour pilot logged a routine transit while the tide turned and the crane waited for the next barge of gravel near the old customs quay ".split(separator: " ")
    let lengths = args.count > 2 ? args[2...].compactMap { Int($0) } : [64, 128, 256, 512, 1024, 2048, 4096, 8192]
    for n in lengths {
        var best = Double.infinity, again = Double.infinity
        for round in 0 ..< 4 {
            let state = DecisionJSON.string("\(round) \(n) " + (0 ..< n).map { String(words[($0 * 7 + round) % words.count]) }.joined(separator: " "))
            func ask(_ text: String) throws -> Double {
                let r = try DecisionRequest(state: state, questions: [.init(id: "q", kind: .noul, instructions: .string(text))])
                let t = now(); _ = try model.answer(r); return now() - t
            }
            best = min(best, try ask("Is a ship mentioned?"))
            again = min(again, try ask("Is a crane mentioned?"))         // another one: the same is remembered
        }
        print(String(format: "state of ~%5d tokens: first question %7.1f ms (%.0f tok/s), next question %6.1f ms", n, best * 1000, Double(n) / best, again * 1000))
    }
    print("MLX peak \(gb(GPU.peakMemory)), active \(gb(GPU.activeMemory)), footprint \(gb(footprint()))")

case "self":
    // The engine against itself: what is kept and what shares a step must not change an answer.
    var requests: [DecisionRequest] = []
    for line in try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n") {
        let j = try DecisionJSON(parsing: String(line))
        requests.append(try DecisionRequest(.object([("state", j["state"]!), ("questions", j["questions"]!)])))
    }
    let extra = try (0 ..< 12).map { try DecisionRequest.Question(id: "x\($0)", kind: .noul, instructions: .string("Does the state mention the number \($0)?")) }
    /// Distances between the answers, as probabilities: half the sum of what each option moved.
    var moved: [String: [Double]] = [:], flips = 0, alone = 0.0, together = 0.0
    func compare(_ name: String, _ r: DecisionRequest, _ a: [[Float]], _ b: [[Float]]) {
        for (q, (x, y)) in zip(r.questions, zip(a, b)) {
            let at = offset[q.kind.rawValue]!, t = temperature[q.kind.rawValue]!
            let p = spread(x[at ..< at + q.options.count].map(Double.init), t), o = spread(y[at ..< at + q.options.count].map(Double.init), t)
            moved[name, default: []].append(zip(p, o).reduce(0) { $0 + abs($1.0 - $1.1) } / 2)
            if p.indices.max(by: { p[$0] < p[$1] }) != o.indices.max(by: { o[$0] < o[$1] }) { flips += 1 }
        }
    }
    for r in requests {
        let all = try DecisionRequest(state: r.state, questions: r.questions + extra)
        let (head, prompts) = try model.prompts(all)
        model.forget()
        var t = now()
        let one = try prompts.map { try model.scores([$0], head: head)[0] }
        alone += now() - t
        model.forget(); t = now()
        let many = try model.scores(prompts, head: head)
        together += now() - t
        let again = try model.scores(prompts, head: head)
        compare("together", all, one, many)
        compare("again", all, many, again)
        if case .string(let text) = r.state, text.count > 200 {
            // Asked first about a beginning of the state, then about all of it.
            model.forget()
            _ = try model.answer(DecisionRequest(state: .string(String(text.prefix(text.count * 3 / 4))), questions: [extra[0]]))
            let grown = try model.scores(prompts, head: head)
            compare("grown", all, one, grown)
        }
    }
    print(String(format: "%d requests, 12 questions added to each: one by one %.2f s, together %.2f s", requests.count, alone, together))
    for (name, d) in moved.sorted(by: { $0.key < $1.key }) {
        let s = d.sorted()
        print(String(format: "%-9@ %4d answers, probability moved: median %.4f, mean %.4f, p95 %.4f, worst %.4f", name as NSString, s.count, s[s.count / 2], s.reduce(0, +) / Double(s.count), s[s.count * 95 / 100], s.last!))
    }
    print("best option changed \(flips) times in \(moved.values.reduce(0) { $0 + $1.count })")
    let state = DecisionJSON.string("Build failed after the API key rotation. Customers cannot publish.")
    for n in [1, 2, 4, 8, 12] {
        var best = Double.infinity
        for _ in 0 ..< 5 { model.forget(); let t = now(); _ = try model.answer(DecisionRequest(state: state, questions: Array(extra.prefix(n)))); best = min(best, now() - t) }
        print(String(format: "a short state with %2d questions: %.0f ms", n, best * 1000))
    }

case "ask":
    let t = now()
    let (answers, tokens) = try model.answer(DecisionRequest(DecisionJSON(parsing: Data(contentsOf: URL(fileURLWithPath: args[2])))))
    for a in answers { print(a.json.dump()) }
    print(String(format: "%d tokens, %.0f ms", tokens, (now() - t) * 1000))

default: fail("unknown command \(args[0])")
}

extension String { var wrapped: String { "[" + self + "]" } }
