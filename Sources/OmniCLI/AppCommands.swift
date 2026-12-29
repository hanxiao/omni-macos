import Foundation

// `omni benchmark` and `omni upgrade`: the two things to be done to the app itself, for a Mac that is worked on from
// another one (`ssh studio omni upgrade`). Not tools: no agent is offered them (App/Serving/AppControl.swift). The app
// does the work; the command asks, says on stderr how it goes, and ends when it is done. Interrupted, it leaves the
// app at it, and the same command again follows on.

func note(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

struct AppCommand {
    let name: String
    let summary: String
    let options: [(flag: String, help: String)]
    let examples: [String]

    var help: String {
        let width = options.map(\.flag.count).max() ?? 0
        return "usage: omni \(name) [options]\n\n\(summary)\n\nExamples:\n" + examples.map { "  " + $0 }.joined(separator: "\n") + "\n\nOptions:\n"
            + options.map { "  " + $0.flag.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + $0.help }.joined(separator: "\n") + "\n"
    }

    /// The options given, each one of the command's own.
    func parse(_ words: [String]) throws -> Set<String> {
        var given = Set<String>()
        for w in words {
            guard options.contains(where: { $0.flag == w }) else {
                let hint = suggestion(w, options.map(\.flag)).map { "Did you mean \($0)? " } ?? ""
                throw Failure(message: "omni \(name): unknown option \(w). \(hint)Options: \(options.map(\.flag).joined(separator: ", ")). See: omni \(name) --help")
            }
            given.insert(w)
        }
        return given
    }

    static let benchmark = AppCommand(
        name: "benchmark",
        summary: "Benchmark this Mac with the model Omni has loaded, 15 to 30 minutes on most, and print the table. Search and\nindexing wait until it is done. A run that was interrupted goes on where it stopped.",
        options: [("--share", "send this report to hanxiao.io/omni: chip, memory, macOS version, running conditions, timings"),
                  ("--fresh", "from the beginning, not from where an earlier run stopped"),
                  ("--detach", "start it and return"),
                  ("--status", "how far it is, or how the last one ended"),
                  ("--cancel", "stop it; the tests that are done are kept"),
                  ("--report", "print the last finished report in full"),
                  ("--send", "send the last finished report")],
        examples: ["omni benchmark --share", "omni benchmark --status --json"])

    static let upgrade = AppCommand(
        name: "upgrade",
        summary: "Install the latest Omni and start it again.",
        options: [("--check", "only say whether there is one")],
        examples: ["omni upgrade", "omni upgrade --check"])

    static let all = [benchmark, upgrade]
}

@MainActor func onThisMacOnly(_ name: String) throws {
    guard remoteURL == nil else {
        throw Failure(message: "omni \(name): works on the Mac it is run on, not over --url. For another Mac: ssh <mac> \(commandPath) \(name)")
    }
}

/// One message to the app wherever it is, tried while it is away: a benchmark that took the app with it goes on once
/// Omni is back, and an update takes it away on purpose. `start`: open Omni when it is not running, as other commands do.
@MainActor func ask(_ method: String, _ params: [String: Any], start: Bool = true) throws -> [String: Any] {
    if start, socketOverride == nil { return try rpc(method, params) }
    requestID += 1
    let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": requestID, "method": method, "params": params])
    let (_, data) = try unixExchange(socketOverride ?? defaultSocketPath(), body: body)
    let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    if let why = (obj?["error"] as? [String: Any])?["message"] as? String { throw Failure(message: "omni: " + why, code: Exit.unavailable) }
    guard let result = obj?["result"] as? [String: Any] else { throw Failure(message: "omni: Omni gave no answer.", code: Exit.unavailable) }
    return result
}

/// `ask`, for as long as `seconds` while nothing answers.
@MainActor func askPatiently(_ method: String, _ params: [String: Any], seconds: Double) throws -> [String: Any] {
    let end = Date().addingTimeInterval(seconds)
    while true {
        do { return try ask(method, params) } catch {
            // What the app itself answered stands. Nothing there, or gone in the middle of it, is waited out.
            if let f = error as? Failure, f.code != Exit.unavailable || Date() >= end { throw f }
            if Date() >= end { throw Failure(message: "omni: Omni is not answering.", code: Exit.unavailable) }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}

@MainActor func runBenchmark(_ words: [String]) throws {
    let given = try AppCommand.benchmark.parse(words)
    try onThisMacOnly("benchmark")
    let method = "omni/benchmark"
    func finish(_ s: [String: Any]) { if jsonOutput { printJSON(s) } else { print(benchmarkLine(s)) } }

    if given.contains("--report") {
        let r = try ask(method, ["action": "report"])
        if jsonOutput { printJSON(r) } else { print(r["text"] as? String ?? "", terminator: "") }
        return
    }
    for (flag, action) in [("--status", "status"), ("--cancel", "cancel"), ("--send", "send")] where given.contains(flag) {
        return finish(try ask(method, ["action": action]))
    }

    let share = given.contains("--share")
    var s = try ask(method, ["action": "start", "fresh": given.contains("--fresh"), "share": share])
    if given.contains("--detach") { return finish(s) }
    // Counted by the process that runs it: another one's count says nothing of this run.
    var ended = s["ended"] as? Int ?? 0, instance = s["instance"] as? Int ?? 0, said = "", restarts = 0
    // Already over when the first answer came: it could not begin.
    if s["running"] as? Bool != true, s["failure"] != nil { ended -= 1 }
    while true {
        if s["running"] as? Bool == true {
            let step = s["step"] as? String ?? ""
            if step != said, !step.isEmpty { note(step); said = step }
        } else if s["instance"] as? Int == instance, s["ended"] as? Int != ended {
            break
        } else {
            // Omni went away and came back: what was measured is kept, and the run goes on. A test that takes Omni
            // with it twice is passed over by the run itself, so this ends.
            restarts += 1
            guard restarts <= 40 else { throw Failure(message: "omni benchmark: Omni quit \(restarts) times.", code: Exit.unavailable) }
            note("Going on where it stopped")
            s = try askPatiently(method, ["action": "start", "share": share], seconds: 180)
            ended = s["ended"] as? Int ?? 0; instance = s["instance"] as? Int ?? 0
            continue
        }
        Thread.sleep(forTimeInterval: 1)
        do { s = try ask(method, ["action": "status"], start: false) } catch {
            note("Omni is not answering; waiting for it")
            s = try askPatiently(method, ["action": "status"], seconds: 180)
        }
    }
    if let why = s["failure"] as? String {
        throw Failure(message: "omni benchmark: " + (why == "cancelled" ? "cancelled. " + benchmarkLine(s) : why), code: Exit.unavailable)
    }
    if share {
        // A minute for it to arrive; Omni goes on trying after that.
        let end = Date().addingTimeInterval(60)
        while (s["last"] as? [String: Any])?["sent"] as? String == "waiting", Date() < end {
            Thread.sleep(forTimeInterval: 1)
            s = try ask(method, ["action": "status"])
        }
    }
    if jsonOutput { return printJSON(s) }
    print(try ask(method, ["action": "report"])["table"] as? String ?? "")
    note(benchmarkLine(s))
}

/// Where it stands, in a line, and a line for each test that did not finish.
func benchmarkLine(_ s: [String: Any]) -> String {
    if s["running"] as? Bool == true {
        let percent = (s["fraction"] as? Double).map { String(format: " (%.0f%%)", $0 * 100) } ?? ""
        return "Running: " + (s["step"] as? String ?? "") + percent
    }
    var lines: [String] = []
    if let k = s["kept"] as? [String: Any] { lines.append("Stopped with \(k["done"] ?? 0) of \(k["of"] ?? 0) done. omni benchmark goes on from there.") }
    if let l = s["last"] as? [String: Any] {
        let sent = ["yes": "Sent.", "waiting": "Not sent yet: Omni keeps trying.", "no": "Not sent."][l["sent"] as? String ?? ""]
            ?? "Not accepted: \(l["refused"] ?? "")."
        lines.append("Last run: \(l["tests_ok"] ?? 0) of \(l["tests"] ?? 0) tests in \(l["minutes"] ?? 0) min, Omni \(l["version"] ?? "?"), \(l["model"] ?? "?"). \(sent)")
        lines += (l["not_finished"] as? [String] ?? []).map { "  " + $0 }
    }
    return lines.isEmpty ? "No benchmark has been run on this Mac." : lines.joined(separator: "\n")
}

@MainActor func runUpgrade(_ words: [String]) throws {
    let given = try AppCommand.upgrade.parse(words)
    try onThisMacOnly("upgrade")
    let method = "omni/upgrade"
    var s = try ask(method, ["action": given.contains("--check") ? "check" : "start"])
    let from = s["version"] as? String ?? "?", to = s["latest"] as? String ?? "?"
    if given.contains("--check") || s["available"] as? Bool != true {
        if jsonOutput { return printJSON(s) }
        return print(s["available"] as? Bool == true ? "Omni \(to) is available; this Mac has \(from)." : "Omni \(from) is the latest version.")
    }
    note("Omni \(from) to \(to)")
    var said = -1
    while true {
        let stage = s["stage"] as? String ?? ""
        if stage == "failed" { throw Failure(message: "omni upgrade: \((s["reason"] as? String ?? "it failed").trimmingCharacters(in: [".", " "])). Omni \(from) is still installed.", code: Exit.unavailable) }
        if stage == "relaunching" { break }
        if stage == "downloading", let f = s["fraction"] as? Double, Int(f * 4) > said { said = Int(f * 4); note("Downloading \(said * 25)%") }
        if stage == "installing", said < 5 { said = 5; note("Installing") }
        Thread.sleep(forTimeInterval: 0.5)
        // Gone between two looks, or while it was answering: it is being replaced.
        do { s = try ask(method, ["action": "status"], start: false) } catch { break }
    }
    note("Starting Omni \(to)")
    // Looked for and never started from here: the app is being replaced on the disk, and opening it would open half of it.
    let end = Date().addingTimeInterval(300)
    while Date() < end {
        Thread.sleep(forTimeInterval: 1)
        guard let now = try? ask(method, ["action": "status"], start: false), let v = now["version"] as? String else { continue }
        if v == from, now["stage"] as? String == "relaunching" { continue }   // not gone yet
        guard v == to else { throw Failure(message: "omni upgrade: Omni \(v) came back, not \(to). There may be no room on the disk, or no right to replace the app.", code: Exit.unavailable) }
        if jsonOutput { printJSON(["version": v, "from": from]) } else { print("Omni \(v) is running.") }
        return
    }
    throw Failure(message: "omni upgrade: Omni \(to) did not answer within 5 minutes. Open it once by hand to see what it needs.", code: Exit.unavailable)
}
