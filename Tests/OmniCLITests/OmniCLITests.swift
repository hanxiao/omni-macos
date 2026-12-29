import XCTest
@testable import omni

/// The `omni` command turns any tool's input schema into a subcommand: these pin the mapping, the
/// help layers and the error wording, so a tool added to the app is usable from the command line
/// and the skill without code here.
final class OmniCLITests: XCTestCase {
    let search: [String: Any] = [
        "name": "search", "title": "Search", "description": "Find files. Longer explanation here.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "What to find."],
                "top_k": ["type": "integer", "description": "How many. At most 50."],
                "min_score": ["type": "number"],
                "group_duplicates": ["type": "boolean"],
                "kinds": ["type": "array", "items": ["type": "string", "enum": ["text", "image"]]],
                "modified_after": ["type": "string"],
            ] as [String: Any],
            "required": ["query"],
        ] as [String: Any],
        "_meta": [CLIProtocol.examplesKey: [["query": "red car", "kinds": ["image"], "top_k": 5],
                                            ["query": "notes", "group_duplicates": false]]],
    ]
    let status: [String: Any] = [
        "name": "file_status", "title": "Status",
        "inputSchema": ["type": "object",
                        "properties": ["paths": ["type": "array", "items": ["type": "string"]]],
                        "required": ["paths"]] as [String: Any],
    ]

    func testTheFirstRequiredParameterTakesTheBareWords() throws {
        let a = try arguments(for: search, ["red", "sports", "car", "--top-k", "5"])
        XCTAssertEqual(a["query"] as? String, "red sports car")
        XCTAssertEqual(a["top_k"] as? Int, 5)
        let s = try arguments(for: status, ["/a.pdf", "/b.png"])
        XCTAssertEqual(s["paths"] as? [String], ["/a.pdf", "/b.png"])
    }

    func testFlagsFollowTheSchemaTypes() throws {
        let a = try arguments(for: search, ["q", "--min-score=0.3", "--no-group-duplicates", "--kinds", "text",
                                            "--kinds", "image", "--modified-after", "2026-10-01"])
        XCTAssertEqual(a["min_score"] as? Double, 0.3)
        XCTAssertEqual(a["group_duplicates"] as? Bool, false)
        XCTAssertEqual(a["kinds"] as? [String], ["text", "image"])
        XCTAssertEqual(a["modified_after"] as? String, "2026-10-01")
        XCTAssertEqual(try arguments(for: search, ["q", "--group-duplicates"])["group_duplicates"] as? Bool, true)
        XCTAssertEqual(try arguments(for: search, ["q", "--top_k", "3"])["top_k"] as? Int, 3)   // the schema's spelling too
    }

    /// One bad command should cost one retry: every mistake names the fix.
    func testMistakesSayHowToFixThem() {
        func message(_ words: [String]) -> String {
            do { _ = try arguments(for: search, words); return "" } catch { return (error as? Failure)?.message ?? "" }
        }
        XCTAssertTrue(message(["q", "--topk", "3"]).contains("Did you mean --top-k?"))
        XCTAssertTrue(message(["q", "--top-k", "five"]).contains("whole number"))
        XCTAssertTrue(message(["q", "--kinds", "imgae"]).contains("Did you mean image?"))
        let missing = message(["--top-k", "3"])
        XCTAssertTrue(missing.contains("missing <query>") && missing.contains("Example: omni search"), missing)
        XCTAssertEqual(suggestion("serach", ["search", "search_inline", "ocr"]), "search")
        XCTAssertNil(suggestion("zzzzzz", ["search", "ocr"]))
    }

    func testTheAppsOwnCommands() throws {
        XCTAssertEqual(try AppCommand.benchmark.parse(["--share", "--fresh"]), ["--share", "--fresh"])
        XCTAssertThrowsError(try AppCommand.benchmark.parse(["--shar"])) {
            XCTAssertTrue(($0 as? Failure)?.message.contains("Did you mean --share?") ?? false)
        }
        XCTAssertTrue(AppCommand.upgrade.help.contains("--check"))
        XCTAssertEqual(benchmarkLine([:]), "No benchmark has been run on this Mac.")
        XCTAssertEqual(benchmarkLine(["running": true, "step": "case 7 of 17: Queries", "fraction": 0.31]), "Running: case 7 of 17: Queries (31%)")
        let last: [String: Any] = ["tests_ok": 15, "tests": 16, "minutes": 9.3, "version": "0.25.2", "model": "nano", "sent": "waiting",
                                   "not_finished": ["1 of 16 tests did not finish."]]
        XCTAssertEqual(benchmarkLine(["running": false, "last": last]),
                       "Last run: 15 of 16 tests in 9.3 min, Omni 0.25.2, nano. Not sent yet: Omni keeps trying.\n  1 of 16 tests did not finish.")
    }

    func testServerErrorsAreRewordedAsFlags() {
        let m = inCLITerms("search failed: 'modified_after' must be an ISO 8601 date; 'query' is required", tool: search)
        XCTAssertEqual(m, "omni search: --modified-after must be an ISO 8601 date; <query> is required")
    }

    /// `search` takes a query or a time range, so nothing is required and the tool names where the
    /// bare words go: they still lead the usage and the help, marked optional.
    func testAnOptionalBareWordIsShownOptionalAndFirst() throws {
        var tool = search
        var schema = tool["inputSchema"] as! [String: Any]
        schema["required"] = nil
        tool["inputSchema"] = schema
        tool["_meta"] = [CLIProtocol.bareWordsKey: "query"]
        let s = ToolSchema(tool)
        XCTAssertEqual(s.usage("search"), "search [<query>] [options]")
        XCTAssertEqual(s.params.first?.name, "query")
        XCTAssertEqual(try arguments(for: tool, ["red", "car"])["query"] as? String, "red car")
        let ranged = try arguments(for: tool, ["--modified-after", "2026-11-10T13:00:00+01:00"])
        XCTAssertNil(ranged["query"])
        XCTAssertEqual(ranged["modified_after"] as? String, "2026-11-10T13:00:00+01:00")
        XCTAssertEqual(ToolSchema(search).usage("search"), "search <query> [options]")
    }

    func testHelpComesInLayers() {
        let short = toolHelp(search, full: false), full = toolHelp(search, full: true)
        XCTAssertTrue(short.contains("Find files.") && !short.contains("Longer explanation"))
        XCTAssertTrue(short.contains("omni search 'red car' --kinds image --top-k 5"), short)
        XCTAssertTrue(short.contains("omni search notes --no-group-duplicates"), short)
        XCTAssertTrue(short.contains("How many.") && !short.contains("At most 50"))
        XCTAssertTrue(short.contains("--help-all"))
        XCTAssertTrue(full.contains("Longer explanation") && full.contains("At most 50"))
    }

    /// The skill names the commands and shows examples; options stay behind --help.
    func testTheSkillIsProgressive() {
        let md = AgentSkill.render(instructions: "Use it well.", tools: [search, status], command: "/X/omni")
        XCTAssertTrue(md.hasPrefix("---\nname: omni-local-search\n"))
        XCTAssertTrue(md.contains("Use it well."))
        XCTAssertTrue(md.contains("  search       Search") && md.contains("  file_status  Status"), md)
        XCTAssertTrue(md.contains("/X/omni search 'red car' --kinds image --top-k 5"))
        XCTAssertTrue(md.contains("--help-all") && md.contains("--json") && md.contains("Exit codes"))
        XCTAssertFalse(md.contains("--min-score"), "options are for --help, not the skill")
        // Unquoted YAML: a colon and a space in a value, and no agent can read the skill.
        let front = md.components(separatedBy: "\n---\n")[0].components(separatedBy: "\n").dropFirst()
        XCTAssertEqual(front.count, 2)
        for line in front { XCTAssertEqual(line.components(separatedBy: ": ").count, 2, line) }
    }

    /// `decide` offers the options of a choice in the order they were typed, and JSONSerialization
    /// would send them in another.
    func testAnObjectIsSentAsItWasTyped() throws {
        let decide: [String: Any] = [
            "name": "decide",
            "inputSchema": ["type": "object", "required": ["state", "questions"],
                            "properties": ["state": ["anyOf": [["type": "string"]]], "questions": ["type": "object"]] as [String: Any]] as [String: Any],
            "_meta": [CLIProtocol.examplesKey: [["state": "a b", "questions": ["q": ["type": "noul"]]] as [String: Any]]],
        ]
        let typed = #"{"q": {"type": "choice", "criteria": {"zebra": 1.50, "apple": "it's", "mango": null, "kiwi": null}}}"#
        let a = try arguments(for: decide, ["the state", "--questions", typed])
        let sent = RawJSON.splice(into: try JSONSerialization.data(withJSONObject: ["arguments": a]))
        XCTAssertTrue(String(decoding: sent, as: UTF8.self).contains(typed))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: sent) as? [String: [String: Any]])?["arguments"]?["state"] as? String, "the state")
        XCTAssertThrowsError(try arguments(for: decide, ["s", "--questions", "[1]"]))
        XCTAssertEqual(Examples.commands(for: decide, command: "omni"), [#"omni decide 'a b' --questions '{"q":{"type":"noul"}}'"#])
    }

    // MARK: omni mcp

    /// A line in is the app's request as it was sent, and its answer comes back as one line.
    func testStdioPassesAMessageThroughAndAnswersOnOneLine() throws {
        let line = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"search","arguments":{"query":"a\\nb"}}}"#.utf8)
        var sent: (Data, [String: String], Bool)?
        let reply = try XCTUnwrap(stdioReply(to: line) { sent = ($0, $1, $2); return (200, Data("{\n \"jsonrpc\": \"2.0\", \"id\": 7,\r\n \"result\": {\"text\": \"one\\ntwo\"}}".utf8)) })
        XCTAssertEqual(sent?.0, line)
        XCTAssertEqual(sent?.1, [:])          // an earlier revision's request needs no headers
        XCTAssertEqual(sent?.2, true)         // a tool call may change something: never sent twice
        XCTAssertFalse(reply.contains(0x0a) || reply.contains(0x0d))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        XCTAssertEqual((obj["result"] as? [String: Any])?["text"] as? String, "one\ntwo")
    }

    /// Every request gets an answer, or the client waits for ever; a notification never does.
    func testStdioAnswersWhatFailedAndNeverANotification() throws {
        func error(_ line: String, _ exchange: (Data, [String: String], Bool) throws -> (status: Int, body: Data)) throws -> (id: Any?, code: Int?) {
            let r = try XCTUnwrap(stdioReply(to: Data(line.utf8), exchange: exchange))
            let o = try XCTUnwrap(JSONSerialization.jsonObject(with: r) as? [String: Any])
            return (o["id"], (o["error"] as? [String: Any])?["code"] as? Int)
        }
        let down = try error(#"{"jsonrpc":"2.0","id":"x","method":"ping"}"#) { _, _, _ in throw Failure(message: "omni: not running", code: Exit.unavailable) }
        XCTAssertEqual(down.id as? String, "x")
        XCTAssertEqual(down.code, -32000)
        XCTAssertEqual(try error(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#) { _, _, _ in (400, Data(#"{"error":"bad request"}"#.utf8)) }.code, -32000)
        let garbage = try error("not json") { _, _, _ in XCTFail("nothing to send"); return (200, Data()) }
        XCTAssertEqual(garbage.code, -32700)
        XCTAssertTrue(garbage.id is NSNull)
        XCTAssertNil(stdioReply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)) { _, _, _ in (202, Data()) })
        XCTAssertNil(stdioReply(to: Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#.utf8)) { _, _, _ in throw NotRunning() })
    }

    /// The 2026-07-28 revision says over HTTP again, in headers, what the body says.
    func testStdioMirrorsTheModernRevisionsHeaders() {
        let meta = ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]
        XCTAssertEqual(mirroredHeaders(["method": "tools/call", "params": ["name": "search", "_meta": meta] as [String: Any]]),
                       ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "search"])
        XCTAssertEqual(mirroredHeaders(["method": "tools/call", "params": ["name": "é", "_meta": meta] as [String: Any]])["Mcp-Name"], "=?base64?w6k=?=")
        XCTAssertEqual(mirroredHeaders(["method": "tools/list", "params": [:] as [String: Any]]), [:])
        // Nothing of a message can add a header of its own.
        XCTAssertNil(mirroredHeaders(["method": "x\r\nHost: y", "params": ["_meta": meta]])["Mcp-Method"])
    }
}
