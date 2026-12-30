import Foundation
import OmniKit
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import AppKit

/// MCP (Model Context Protocol) endpoint: JSON-RPC 2.0 over streamable HTTP at POST /mcp.
/// Stateless by design - every request is self-contained, no session ids, and responses are
/// single JSON bodies (the spec permits a plain `application/json` reply for servers that do
/// not stream). That makes the endpoint work with every MCP client that speaks the HTTP
/// transport - `claude mcp add --transport http`, Cursor, VS Code, etc. - with zero setup
/// beyond the URL.
///
/// Tools: `search` (whole-index), `search_inline` (rank passages within given paths), `read_file`
/// (the text Omni read from an indexed file, by page, line or offset), `file_status` (index
/// coverage/freshness per file), `tag_image`, `ocr` (transcribe a scan to Markdown), and the four
/// source tools when the app has wired them. Agents that want raw
/// vectors use the OpenAI-style /v1/embeddings endpoint instead; MCP is for the things agents
/// actually do with Omni - reach the user's files by meaning and trust what the index covers.
enum MCPAdapter {
    /// The revisions this server answers, newest first. Its replies are valid under each: tools
    /// with annotations and titles, no sessions, no batching, nothing a later revision removed.
    /// A client asking for one of these gets it back; any other request gets the newest, which the
    /// spec says the client then accepts or disconnects on. It used to echo whatever was asked -
    /// "2099-01-01" and "bogus" included - so a client believed it had negotiated anything.
    static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// MODERN revisions: no handshake, no session - every request names its revision and the
    /// client's capabilities in `_meta`, and the server answers each on its own (2026-07-28). A
    /// request that carries that metadata is served this way; one that opens with `initialize` is a
    /// legacy client and is served as before. Both on one endpoint, as the spec allows a dual-era
    /// server to.
    static let modernVersions = ["2026-07-28"]
    static let versionMetaKey = "io.modelcontextprotocol/protocolVersion"
    static let serverInfoMetaKey = "io.modelcontextprotocol/serverInfo"

    /// The passage width an agent gets by default. 500 was A/B'd against 200 with real agents: no
    /// fewer calls, no more answers, more input tokens on 81 of 125 queries (index.md, "Passages").
    /// It is the window's row width (220), so the two surfaces cut the same windows and share their
    /// vectors (WindowVectors) instead of embedding a 200- and a 220-character tiling of one chunk.
    static let defaultSnippet = Indexer.defaultSnippetLength

    /// Longest edge of the one picture an answer with a single image result carries (matches
    /// jina-ai/MCP's image handling). Two or more come as one sheet (`sheets`).
    private static let inlineImageMaxEdge = 800
    /// A listing counts the screenshots it left out up to this many.
    static let shotsLeftOutCap = 1000
    static func shotsLeftOutLine(_ n: Int) -> String {
        let count = n >= shotsLeftOutCap ? "\(shotsLeftOutCap.formatted())+" : n.formatted()
        return "\(count) screenshot\(n == 1 ? " was" : "s were") taken then, left out of the listing: folder omni://screenshots lists them."
    }
    /// Longest edge of the picture `read_file` returns unless asked otherwise: the size a vision
    /// model takes whole, and the size of a screenshot's indexed still. Up to `pictureEdgeLimit`
    /// on request (a screenshot then comes from the history, as the display showed it).
    private static let pictureMaxEdge = 1568
    private static let pictureEdgeLimit = 4096

    /// yyyy-MM-dd in the local calendar. The only date format that is unambiguous to a reader who
    /// does not know the server's locale, and the only precision a relevance question ever needs.
    /// Spelled by hand (ServedClock): a DateFormatter made for every result was 39 µs a row.
    static func shortDate(_ epoch: Double) -> String { ServedClock.day(epoch) }

    /// What `initialize` tells a client about the whole server. Also the body of SKILL.md
    /// (AgentSkill), so it is written for an agent reading it cold.
    static let instructions = "Search the user's local files by meaning. Files of every kind - text, code, PDFs, images, audio, video - share one embedding space, so describe the CONTENT you want in natural language (any language). `search` finds files across the whole index; `search_inline` ranks the best passages WITHIN a specific set of files or folders you already know; `read_file` reads an indexed file's text by page, line or offset, including formats you cannot open, and returns an indexed image, or a PDF page with region, as a picture to look at; `file_status` reports whether given files are indexed and whether the index is still fresh for them. `ocr` transcribes a scanned PDF or an image to Markdown, page by page. Results are file paths with scores, the passage that matched and media metadata; a search ends with how many more there are (`offset` pages) and where the top matches are.\n\nIf the user has Omni record screenshots, what was on their screen is found like any picture. A screenshot result is an omni:// link (its digits are the time in UTC), not a file: read_file returns its picture, and region zooms into part of it at full resolution. Read what is on it from the picture; its snippet is text Omni read for search and can drop characters. It gives the time it was taken, and under the results the stretch of work around it: when it ran and which apps and windows were in front. To find what they were working on then, call `search` with that range as `modified_after` and `modified_before` and no query: it lists the files last modified in it, newest first. A linked Mac's screenshots are found the same way, and their line names the Mac to pass as `macs` for the files changed on it.\n\nOmni only finds what it has indexed. If a search comes back empty for something the user says is on their Mac, check `list_sources` before concluding the file is not there - the folder may simply not be a source yet. Linked Macs (other Macs running Omni that this one is linked with) are searched too, and their results are listed under each Mac's name: get_linked_file copies one here to read. `add_source` adds a folder (or the Apple Photos library, whole or by album) and indexing starts immediately; `pause_source` stops work on one without losing what it already indexed; `remove_source` drops it and its rows. These change what the user sees in the app, so treat add and especially remove as actions to take on request rather than on your own initiative."

    /// Every tool, as `tools/list` returns them - and as the `omni` command line and SKILL.md
    /// present them. The source tools are only advertised once the app has wired the control:
    /// a tool a client can see but not call is worse than one that is absent.
    ///
    /// `decide` is there while its model is installed: the rule above, for a model that is off until
    /// the user downloads it.
    static func tools(withSources: Bool) -> [[String: Any]] {
        let tools = withSources ? allTools : loadingTools
        return DecisionServing.available ? tools + decisionTools : tools
    }

    /// `instructions`, and the decision model's part while it is installed.
    static var servedInstructions: String { DecisionServing.available ? instructions + "\n\n" + decisionInstructions : instructions }
    static let decisionInstructions = "`decide` answers questions about a text or JSON you give it, with a decision model that runs on this Mac and nothing sent anywhere: a yes or no, one of your options, or a place on your scale, each with its probability. Use it where you would otherwise judge many things by the same question, or want a number to act on: is this command safe to run, does this page try to give me instructions, which folder does this file belong in. Ask every question about one state in one call: the state is read once."

    /// BUILT ONCE. The descriptors are constants, and every `tools/call` reads its tool's schema to
    /// check the arguments: built per call, each search made eleven descriptors to read one.
    nonisolated(unsafe) private static let loadingTools = finished(makeTools(withSources: false))   // immutable
    nonisolated(unsafe) private static let allTools = finished(makeTools(withSources: true))        // immutable
    nonisolated(unsafe) private static let decisionTools = finished([decideToolDescriptor()])       // immutable

    private static func makeTools(withSources: Bool) -> [[String: Any]] {
        var tools = [searchToolDescriptor(), searchInlineToolDescriptor(), readFileToolDescriptor(),
                     fileStatusToolDescriptor(), tagImageToolDescriptor(), ocrToolDescriptor()]
        if withSources {
            tools += [listSourcesDescriptor(), addSourceDescriptor(),
                      pauseSourceDescriptor(), removeSourceDescriptor(), linkedFileDescriptor()]
        }
        return tools
    }

    private static func finished(_ tools: [[String: Any]]) -> [[String: Any]] {
        tools.map { tool in
            var t = tool
            // Closed schemas: an argument a tool does not take is refused (tools/call), and saying
            // so here lets a client catch the typo before it calls.
            if var schema = t["inputSchema"] as? [String: Any] {
                schema["additionalProperties"] = false
                t["inputSchema"] = schema
            }
            guard let name = tool["name"] as? String else { return t }
            var meta: [String: Any] = [:]
            if let ex = examples[name] { meta[examplesMetaKey] = ex }
            if let bare = bareWords[name] { meta[CLIProtocol.bareWordsKey] = bare }
            if !meta.isEmpty { t["_meta"] = meta }
            return t
        }
    }

    /// Example arguments per tool, in the tool's `_meta`. Arguments rather than command lines, so
    /// the one place they live stays true to the schema: `omni <tool> --help` renders them as
    /// commands, and an MCP client may show them as they are.
    static let examplesMetaKey = CLIProtocol.examplesKey
    /// The parameter `omni <tool>` gives the bare words to, for a tool with no required one:
    /// `omni add_source ~/Projects` was refused as "takes no bare arguments".
    private static let bareWords = ["add_source": "path", "search": "query"]
    nonisolated(unsafe) private static let examples: [String: [[String: Any]]] = [   // immutable
        "search": [
            ["query": "invoice from anthropic in february"],
            ["query": "photos of a red sports car", "kinds": ["image"], "top_k": 5],
            ["query": "meeting notes about the launch", "modified_after": "2026-09-01", "ext": "md"],
            ["query": "tax return 2025", "macs": ["none"]],
            ["modified_after": "2026-11-10T13:00:00+01:00", "modified_before": "2026-11-10T14:00:00+01:00"],
        ],
        "search_inline": [["query": "termination clause", "paths": ["/Users/me/Documents/contract.pdf"]]],
        "read_file": [["path": "/Users/me/Documents/contract.pdf", "page": 7], ["path": "/Users/me/Projects/app/server.log", "line": 1200],
                      ["path": "/Users/me/Documents/proposal.docx", "offset": 4000], ["path": "/Users/me/Pictures/whiteboard.heic"],
                      ["path": "/Users/me/Documents/report.pdf", "page": 12, "region": [0, 0, 1, 0.5]]],
        "file_status": [["paths": ["/Users/me/Documents/report.pdf", "/Users/me/Desktop/notes.md"]]],
        "tag_image": [["paths": ["/Users/me/Pictures/IMG_0001.jpg"]]],
        "ocr": [["path": "/Users/me/Downloads/scan.pdf"], ["path": "/Users/me/Downloads/scan.pdf", "pages": "11-20"]],
        "decide": [["state": "Build failed after the API key rotation. Customers cannot publish.",
                    "questions": ["blocked": ["type": "noul", "instructions": "Is the customer blocked right now?"]]]],
        "list_sources": [[:]],
        "get_linked_file": [["mac": "Studio", "path": "/Users/me/Documents/tax-2025.pdf"]],
        "add_source": [["path": "/Users/me/Projects"], ["album": "all"]],
        "pause_source": [["key": "/Users/me/Downloads"], ["key": "/Users/me/Downloads", "paused": false]],
        "remove_source": [["key": "/Users/me/Old Projects"]],
    ]

    /// How deep the pool a page is cut from goes, at least: deep enough to say where the matches sit.
    static let summaryPool = 30
    /// The furthest `offset` the search tool takes (its schema's maximum).
    static let maxOffset = 140

    /// How deep the ranking a page is cut from goes: the page's end, and never under `summaryPool`.
    ///
    /// `sort: date` ORDERS A FIXED SET, the top matches whatever the page. Cut at top_k + offset the
    /// set grew with the offset, so each page was sorted out of different results: offset 20 put
    /// the newest of 30 first, offset 30 the newest of 40, and rows repeated and went missing
    /// between them. One for the tool and for /v1/search.
    static func poolDepth(topK: Int, offset: Int, byDate: Bool, cap: Int) -> Int {
        byDate ? max(topK, summaryPool) : min(max(topK + offset, summaryPool), cap)
    }

    /// IS THERE A NEXT PAGE THE CALLER MAY ASK FOR. `more: true` is a promise that `offset` + the
    /// rows shown is an offset this surface takes: said of a page that ended past the furthest
    /// offset (top_k 50 at offset 100 ends at 150, the tool takes 140 at the most), the caller's
    /// next request was refused as out of range. The line under the results already held back
    /// (`poolSummary`); the structured answer and /v1/search did not.
    /// (Proofs/Omni/Paging.lean: `ce7`, `rest_ce`, `moreGuarded_accepted`.)
    static func more(offset: Int, shown: Int, ranked: Int, deeper: Bool, maxOffset: Int) -> Bool {
        let end = offset + shown
        return (end < ranked || deeper && shown > 0) && end <= maxOffset
    }

    /// WHAT ELSE THERE IS, in one line under the results: how many more ranked results a next page
    /// holds, and where the top matches sit - the folders under each source and the kinds. A list of
    /// ten says nothing about the eleventh; measured on agents over a large corpus, exact counts beat
    /// "there are more" (IndexAct, arXiv 2610.07960: 74.0 vs 62.0), and the folders are the corpus's
    /// own structure, which the agent can pass back as `folder` to narrow the next search.
    ///
    /// `deeper`: the ranking goes on past the pool, which was cut at its depth. The count is then a
    /// floor ("20+ more"), and a page that ends where the pool does still names the next offset:
    /// it read "20 more" and then nothing at all, where a search by meaning ranks every file there is.
    static func poolSummary(_ pool: [ResultGroup], offset: Int, shown: Int, pageSize: Int, roots: [String],
                            deeper: Bool = false) -> String? {
        let end = offset + shown
        var parts: [String] = []
        if end < pool.count { parts.append("More: offset=\(end) (\(pool.count - end)\(deeper ? "+" : "") more).") }
        else if deeper, shown > 0, end <= maxOffset { parts.append("More: offset=\(end).") }
        guard pool.count > shown else { return parts.first }
        // A source's own top-level folders, named from the source's folder name ("Documents/Work"):
        // specific enough to scope by - the result paths above give the full spelling - and short
        // enough that the line costs a few tokens, not a few hundred.
        func label(_ path: String) -> String {
            if PhotoLibrary.isPhotoPath(path) { return "Photos" }
            // A shot is named by its link above, so its folder by the scheme an agent scopes with.
            if ScreenShots.isShotPath(path) { return ScreenHistory.linkScheme }
            let dir = (path as NSString).deletingLastPathComponent
            guard let root = roots.filter({ dir == $0 || dir.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else {
                return (dir as NSString).lastPathComponent
            }
            let name = (root as NSString).lastPathComponent
            return dir.dropFirst(root.count).split(separator: "/").first.map { name + "/" + $0 } ?? name
        }
        var byFolder: [String: Int] = [:], byKind: [String: Int] = [:]
        for g in pool {
            byFolder[label(g.representative.path), default: 0] += 1
            byKind[g.representative.fileKind, default: 0] += 1
        }
        let ranked = byFolder.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        var folders = ranked.prefix(4).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        if ranked.count > 4 { folders += ", +\(ranked.count - 4)" }
        let kinds = byKind.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        parts.append("Top \(pool.count): \(folders); \(kinds).")
        return parts.joined(separator: " ")
    }

    /// A passage on one line, the way the stored snippet is: line breaks and tabs become one space.
    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
    }

    /// `onThisMac`: the caller can only be on this Mac (the local scope, or the command line's
    /// socket). False when the server is open to the network, where a tool says nothing of the
    /// disk outside the indexed folders (`callFileStatus`).
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend, appVersion: String,
                       sources: SourcesControl? = nil, onThisMac: Bool = true) async -> HTTPResponse {
        // GET is the SSE stream in the full spec; this server has no server-initiated
        // messages, and the spec allows refusing it.
        guard req.method == "POST" else {
            return HTTPResponse.json(jsonRPCError(id: NSNull(), code: -32600,
                                                  message: "use POST; this server does not offer an SSE stream"),
                                     status: 405)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) else {
            return HTTPResponse.json(jsonRPCError(id: NSNull(), code: -32700, message: "parse error"), status: 400)
        }
        // JSON-RPC batching was removed in 2025-06-18; answer arrays explicitly.
        guard let msg = obj as? [String: Any] else {
            return HTTPResponse.json(jsonRPCError(id: NSNull(), code: -32600,
                                                  message: "batch requests are not supported"), status: 400)
        }

        let method = msg["method"] as? String ?? ""
        let id = msg["id"] ?? NSNull()
        let params = msg["params"] as? [String: Any] ?? [:]

        if let version = (params["_meta"] as? [String: Any])?[versionMetaKey] as? String {
            return await handleModern(req, method: method, id: id, params: params, isNotification: msg["id"] == nil,
                                      version: version, backend, appVersion: appVersion, sources: sources,
                                      onThisMac: onThisMac)
        }
        // After initialize the client names its revision on every request; one this server does
        // not speak is a 400, as the spec says. (A modern request was checked above, against its
        // `_meta`, so an unknown modern revision gets the error that lists the supported ones.)
        if let v = req.headers["mcp-protocol-version"], !supportedVersions.contains(v) {
            return HTTPResponse.json(jsonRPCError(id: NSNull(), code: -32600,
                message: "unsupported MCP-Protocol-Version \(v); supported: \(supportedVersions.joined(separator: ", "))"),
                status: 400)
        }

        // Notifications (no id) get a 202 with no body.
        if msg["id"] == nil {
            return HTTPResponse(status: 202, headers: ["Content-Type": "application/json"], body: Data())
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            return result(id: id, [
                "protocolVersion": requested.flatMap { supportedVersions.contains($0) ? $0 : nil } ?? supportedVersions[0],
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "omni", "title": "Omni - local semantic file search",
                               "version": appVersion],
                "instructions": servedInstructions
            ])

        case "ping":
            return result(id: id, [:])

        case "tools/list":
            // Sorted keys: the same bytes every launch, so a client's prompt cache holds across them.
            return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "result": ["tools": tools(withSources: sources != nil)]], sortedKeys: true)

        case "tools/call":
            return await callTool(id: id, params: params, backend, sources: sources, onThisMac: onThisMac, body: req.body)

        default:
            return HTTPResponse.json(jsonRPCError(id: id, code: -32601, message: "method not found: \(method)"))
        }
    }

    // MARK: - The search tool

    private static func searchToolDescriptor() -> [String: Any] {
        [
            "name": "search",
            "title": "Search local files by meaning",
            "description": "Semantic search over the files Omni has indexed on this Mac (text, code, PDFs, images, audio, video - one embedding space). Describe the content in any language; keywords are not required. Returns paths with scores and the passage that matched; copies of a file count once. With no query and a time range, lists the files last modified in it.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "What to find, described by meaning, e.g. 'invoice from Anthropic in February' or 'photos of a red sports car'. Leave it out and give modified_after or modified_before to list the files last modified in that range, newest first."
                    ],
                    "top_k": [
                        "type": "integer",
                        "description": "Number of results (default 10, max 50).",
                        "minimum": 1, "maximum": 50
                    ],
                    "max_snippet": [
                        "type": "integer",
                        "description": "Max characters of text shown per result (default \(defaultSnippet), max 2000): for a text result, the part of its matching passage closest to the query, or the whole passage when it fits. 0 omits it.",
                        "minimum": 0, "maximum": 2000
                    ],
                    "include_images": [
                        "type": "boolean",
                        "description": "The image and scan results as one picture: a sheet of them, each under its result's number and its name, cut to what it shows (a single one comes as itself; more than a sheet shows clearly, as two to four sheets). To see what was found before reading any of it; read_file shows an image whole, ocr reads a scan's page. On by itself when half the results or more are images or scans; false turns that off."
                    ],
                    "kinds": [
                        "type": "array",
                        "items": ["type": "string", "enum": ["text", "image", "audio", "video", "scan"]],
                        "description": "Restrict to these file kinds. 'scan' is scanned PDFs."
                    ],
                    "folder": [
                        "type": "string",
                        "description": "Restrict to files under this absolute folder path; omni://screenshots for the screenshots Omni took."
                    ],
                    "folders": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Restrict to files under any of these absolute folder paths."
                    ],
                    "modified_after": [
                        "type": "string",
                        "description": "Only files last modified at or after this ISO 8601 date or date-time ('2026-10-01', '2026-10-01T14:30:00+02:00')."
                    ],
                    "modified_before": [
                        "type": "string",
                        "description": "Only files last modified before this date or date-time."
                    ],
                    "ext": [
                        "type": "string",
                        "description": "Only files with this extension, e.g. 'pdf' or '.md' (case-insensitive)."
                    ],
                    "exclude_folders": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Leave out files under these folders."
                    ],
                    "exclude_ext": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Leave out these extensions."
                    ],
                    "tags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Only media with any of these tags (words tag_image reports)."
                    ],
                    "exclude_tags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Leave out media with these tags."
                    ],
                    "filename": [
                        "type": "string",
                        "description": "Only files whose name matches these words."
                    ],
                    "sort": [
                        "type": "string",
                        "enum": ["relevance", "date"],
                        "description": "date: newest first among the top matches."
                    ],
                    "offset": [
                        "type": "integer",
                        "description": "Skip this many results: the next page.",
                        "minimum": 0, "maximum": maxOffset
                    ],
                    "min_score": [
                        "type": "number",
                        "description": "Relevance floor, 0 to 1, scaled per kind (default: none; weaker matches are marked instead). 0.5 keeps strong matches only.",
                        "minimum": 0, "maximum": 1
                    ],
                    "macs": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Linked Macs to search too, by name (default: all; [\"none\"] or [] for this Mac only). Their paths are on that Mac: get_linked_file copies one here. A listing with no query asks a linked Mac only when named here."
                    ],
                    "group_duplicates": [
                        "type": "boolean", "default": true,
                        "description": "Collapse copies of a file into one result (default true); false lists every copy."
                    ]
                ] as [String: Any]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    private static func callSearch(id: Any, args: [String: Any], backend: any ServingBackend,
                                   sources: SourcesControl?, surface: ServedSurface, cli: Bool) async -> HTTPResponse {
        if AppModel.servedIndexObsolete.isOn {
            return result(id: id, ["content": [["type": "text", "text": AppModel.servedRebuildingMessage]], "isError": true])
        }
        let query = (args["query"] as? String) ?? ""
        // Ranges are checked against the schema before any tool runs (invalidArgument).
        let topK = (args["top_k"] as? Int) ?? 10
        let maxSnippet = (args["max_snippet"] as? Int) ?? Self.defaultSnippet
        // Not given: pictures come by themselves when half the results or more are (see `sheets`).
        let includeImages = args["include_images"] as? Bool
        let (parsed, err) = SearchArgs.filter(args)
        if let err { return toolError(id: id, "search failed: \(err)") }
        let filter = parsed
        // NO QUERY, A TIME RANGE: the files last modified in it, newest first - the store's own
        // listing, with nothing embedded and nothing ranked. It is the second half of finding work
        // by what was on screen: a screenshot gives the time, this gives the files (ScreenHints).
        let listing = query.isEmpty
        if listing, filter.since == nil, filter.until == nil {
            // Tool-level (not protocol-level) failure: isError true with a readable message.
            return toolError(id: id, "search failed: 'query' is required, unless 'modified_after' or 'modified_before' gives a time range to list")
        }
        let offset = (args["offset"] as? Int) ?? 0
        let byDate: Bool
        switch (args["sort"] as? String)?.lowercased() ?? "relevance" {
        case "relevance": byDate = false
        // A LISTING IS ALREADY IN ORDER OF TIME and ranks nothing, so there is no fixed set of top
        // matches for `sort: date` to order: taken as one, a range of 200 files ended at 30
        // ("offset 30 is beyond the end") and the agent reported it complete (review 2026-12-14).
        case "date": byDate = !listing
        default: return toolError(id: id, "search failed: 'sort' must be 'relevance' or 'date'")
        }

        // INDEX STATE, FETCHED CONCURRENTLY. An agent cannot tell an empty result set caused by
        // "not on this Mac" from one caused by "not indexed yet", and the second reading is the
        // one that makes it stop trusting the tool. The snapshot is a main-actor hop, so it is
        // started BEFORE the blocking scan and awaited after: the hop overlaps the search rather
        // than adding to it.
        let tIn = omniPerfEnabled ? Date() : nil
        async let snapshot: SourcesSnapshot? = { if let sources { return await sources.recentSnapshot() }; return nil }()

        // Same duplicate collapsing as the HTTP endpoint and the app's own list. Copies cost an
        // agent more than they cost a human - every one is context spent re-reading a file it has
        // already seen - so this defaults ON, with "group_duplicates": false for the flat list.
        let group = (args["group_duplicates"] as? Bool) ?? true
        let k = topK, width = maxSnippet
        // THE POOL: the top matches a page is cut from, at least 30 deep, so the answer can say what
        // else there is (where those matches sit, how many more) and `offset` can page through the
        // same ranking. A page is a slice of it - a second call with offset=10 runs the same search
        // and returns the next ten, and no ranking is held between calls.
        let poolSize = Self.poolDepth(topK: k, offset: offset, byDate: byDate, cap: 190)
        let asked = listing || !group ? poolSize : min(poolSize * 3, 300)

        // LINKED MACS, ASKED BESIDE THIS MAC'S SEARCH, not after it: each answers from its own
        // index over the network, and waited for in turn its round trip was added to every answer.
        // Every linked Mac unless the caller names some, or none with [] or ["none"]. A listing is
        // this Mac's unless the caller names one: the files changed in a stretch of work are asked
        // of the Mac the work was on (a linked screenshot's line names it).
        var named = args["macs"] as? [String]
        if named?.count == 1, named?.first?.caseInsensitiveCompare("none") == .orderedSame { named = [] }
        let macs = named
        let linkedSearch = (!listing || macs?.isEmpty == false) && macs?.isEmpty != true ? sources?.linkedSearch : nil
        // A page of a linked Mac's results is the same `offset` into its own ranking.
        async let linkedAnswers: [LinkedSearchAnswer] = {
            guard let linkedSearch else { return [] }
            return await linkedSearch(query, filter, min(topK + offset, VectorStore.shippedTopK), macs ?? ["all"], macs != nil)
        }()

        let (hits, pool, groups, passages, screen, shotsLeftOut, tQueued, tRan) = await ServedWork.run {
            () -> ([SearchHit], [ResultGroup], [ResultGroup], [Passage?], [String: ScreenHints.Moment], Int, Date, Date) in
            let tQueued = Date()
            if listing {
                let hits = backend.list(filter: filter, topK: poolSize)
                let pool = backend.groupedResults(hits, enabled: false, limit: poolSize)
                let groups = offset < pool.count ? Array(pool[offset ..< min(pool.count, offset + k)]) : []
                // The screenshots taken then, which a listing leaves out: an empty answer over a stretch
                // with 29 of them read as "nothing happened" (an agent's review of 0.20.4).
                let leftOut = backend.shotsLeftOut(filter: filter, cap: Self.shotsLeftOutCap)
                return (hits, pool, groups, groups.map { _ in nil }, ScreenHints.moments(groups.map(\.representative)), leftOut, tQueued, Date())
            }
            let (hits, vector) = backend.searchReturningVector(query, topK: asked, filter: filter, surface: surface)
            var pool = backend.groupedResults(hits, enabled: group, limit: poolSize)
            if byDate { pool.sort { $0.representative.modified > $1.representative.modified } }
            let groups = offset < pool.count ? Array(pool[offset ..< min(pool.count, offset + k)]) : []
            // The text a result shows is its chunk's own, recovered from the file: the whole chunk
            // when it fits `max_snippet`, else the window of it that matches the query. Media and
            // anything that cannot be recovered keep the stored snippet.
            let passages = SearchAdapter.textPassages(groups.map(\.representative), query: query, vector: vector, width: width, backend: backend)
            // A screenshot Omni took: when, and the stretch of work around it.
            let screen = ScreenHints.moments(groups.map(\.representative))
            return (hits, pool, groups, passages, screen, 0, tQueued, Date())
        }
        let reps = groups.map(\.representative)
        let dupesByPath = Dictionary(uniqueKeysWithValues: groups.map { ($0.representative.path, $0) })
        // The ranking goes on past the pool: it is full, or the store gave as many as were asked
        // for. A date sort's set is the top matches and ends where they do.
        let deeper = !byDate && (pool.count >= poolSize || hits.count >= asked)

        // One text block per result, and nothing else.
        //
        // This used to interleave a `resource_link` carrying the same path as a file:// URI. MCP
        // defines a resource_link as something the client then READS BACK through `resources/read`,
        // and this server implements no resources at all - `resources/list` answers "method not
        // found" and the handshake declares `{"tools": {}}`. So the links named a door that was
        // never built, restating a path the text line above already gives in full. Measured, they
        // were 2,079 bytes of a 9,656-byte ten-result response, about 519 tokens of a model's
        // context per search. An agent that wants the file opens the path; a local search server
        // is talking to a client that already has the filesystem.
        //
        // Implementing resources/read instead would be the other way out, and it would mean serving
        // bytes the client can already open for itself.
        let snap = await snapshot
        if let tIn {
            omniPerfLog(String(format: "served-search queued=%.0fms work=%.0fms snapshot=%.0fms",
                               tQueued.timeIntervalSince(tIn) * 1000, tRan.timeIntervalSince(tQueued) * 1000,
                               -tRan.timeIntervalSinceNow * 1000))
        }
        let note = indexStateLine(snap)
        // The app folds these under "Show N Weaker Matches"; an agent is told the same thing.
        // Judged over the whole pool, so a later page is folded by the same measure as the first.
        let poolWeak = listing ? [] : VectorStore.weakFold(pool.map(\.representative))
        let weaker = reps.indices.map { offset + $0 < poolWeak.count ? poolWeak[offset + $0] : false }

        var content: [[String: Any]] = []
        if let note { content.append(diagnostic(note)) }
        if hits.isEmpty {
            // Say WHICH kind of nothing this is, so the agent's next move is right.
            var text = listing ? "No indexed file was last modified in that range." : "No results for \"\(query)\"."
            if shotsLeftOut > 0 { text += " " + Self.shotsLeftOutLine(shotsLeftOut) }
            if let snap {
                if snap.sources.isEmpty {
                    text += " Omni has no sources yet, so nothing is searchable"
                        + " - add_source indexes a folder or the Photos library."
                }
            }
            content.append(diagnostic(text))
        } else {
            // THE PICTURES AS ONE SHEET (ContactSheet; notes/index.md, "A sheet of the pictures").
            // Asked for with include_images, and by itself when half the results or more are
            // pictures: an agent that searches pictures mostly does not know what is there, and
            // their names and tags do not show it. Two or more come as one sheet (more than five
            // columns hold, as several), each tile numbered as its row is; one alone comes as itself.
            let (wantsPictures, media) = ContactSheet.plan(reps, wanted: includeImages)
            let onSheet = !media.isEmpty
            // DRAWN ON THE SERVED WORK QUEUE, LIKE THE SEARCH. This runs on the Swift concurrency pool,
            // which is as wide as the Mac has cores: that many agents searching for pictures at once
            // held every thread of it for as long as their sheets took, and nothing else was answered.
            let (made, alone) = await ServedWork.run {
                (onSheet ? sheets(of: media.map { (offset + $0 + 1, reps[$0], passages[$0]?.locator ?? reps[$0].locator) }, screen: screen) : [],
                 reps.map { h in wantsPictures && !onSheet && ContactSheet.isPicture(h) ? thumbnailBase64(for: h) : nil })
            }
            for (i, h) in reps.enumerated() {
                let score = Int((max(0, min(1, h.score)) * 100).rounded())
                let locator = passages[i]?.locator ?? h.locator
                let loc = locator.isEmpty ? "" : ", \(locator)"
                // Resolution/duration/size suffix on media hits only (text hits stay clean):
                // lets the reading agent weigh quality without a follow-up call.
                let isTextKind = h.fileKind == FileKind.text.rawValue
                var meta = isTextKind ? "" : mediaLabel(width: h.width, height: h.height,
                                                        duration: h.duration, bytes: h.size)
                // State what the row stands for, in the text block itself.
                if let g = dupesByPath[h.path], g.isStack {
                    meta += g.reason == .exact
                        ? ", \(g.count) identical copies"
                        : ", \(g.count) near-identical files"
                }
                // Carried here because the text block is now the ONLY representation. Both were
                // reachable solely through structuredContent before, and both change what an agent
                // does next: chunk_count says whether search_inline has more of this file to give,
                // and the date is what a "most recent" question turns on. A few characters each.
                if h.chunkCount > 1 { meta += ", \(h.chunkCount) passages" }
                // To the second where the time is the point: a listing is ordered by it, and a
                // screenshot's is the moment it shows.
                meta += ", " + (listing || screen[h.path] != nil ? ScreenHints.stamp(h.modified) : Self.shortDate(h.modified))
                if weaker[i] { meta += ", weaker match" }
                // A listing ranks nothing, so it has no score to show.
                var text = "\(offset + i + 1). \(screen[h.path]?.link ?? h.path)  (\(h.fileKind)\(listing ? "" : ", \(score)%")\(loc)\(meta))"
                if maxSnippet > 0 {
                    let snippet = oneLine(passages[i]?.text ?? h.snippet)
                    if !snippet.isEmpty { text += "\n   \(String(snippet.prefix(maxSnippet)))" }
                }
                content.append(["type": "text", "text": text])
                // The one picture of an answer that has one. A file that cannot be decoded leaves
                // its row as it is: the text carries the path.
                if let b64 = alone[i] {
                    content.append(["type": "image", "data": b64, "mimeType": "image/jpeg", pictureMark: screen[h.path]?.link ?? h.path])
                }
            }
            if !made.isEmpty {
                // read_file shows an image; a scanned PDF it refuses, and names ocr.
                let scans = media.contains { reps[$0].fileKind == FileKind.scan.rawValue }
                content.append(["type": "text", "text": Self.sheetLine(pictures: media.count, sheets: made.count, scans: scans, cli: cli)])
                for (k, one) in made.enumerated() {
                    if made.count > 1, let first = one.numbers.first, let last = one.numbers.last {
                        content.append(["type": "text", "text": "Sheet \(k + 1) of \(made.count): results \(first) to \(last)."])
                    }
                    content.append(["type": "image", "data": one.jpeg, "mimeType": "image/jpeg", pictureMark: made.count > 1 ? "sheet \(k + 1)" : "sheet"])
                }
            }
            let roots = snap?.sources.filter { $0.kind == "folder" }.map(\.key) ?? []
            for line in ScreenHints.sessionLines(reps, screen, offset: offset, cli: cli) {
                content.append(["type": "text", "text": line])
            }
            if reps.contains(where: { screen[$0.path]?.link != nil }) { content.append(["type": "text", "text": ScreenHints.notAFile(cli: cli)]) }
            if reps.isEmpty {
                content.append(diagnostic(listing ? "No files past \(pool.count) in that range: offset \(offset) is beyond the end."
                                                  : byDate ? "No results past \(pool.count) for \"\(query)\": sort=date orders the top \(poolSize) matches (top_k up to 50 takes more)."
                                                  : "No results past \(pool.count) for \"\(query)\": offset \(offset) is beyond the end."))
            } else if let line = poolSummary(pool, offset: offset, shown: reps.count, pageSize: topK, roots: roots, deeper: deeper) {
                content.append(["type": "text", "text": line])
            }
            if shotsLeftOut > 0 { content.append(["type": "text", "text": Self.shotsLeftOutLine(shotsLeftOut)]) }
        }

        // Linked Macs, after this Mac's results: each under its name, its paths on that Mac.
        var linked: [[String: Any]] = []
        let answers = await linkedAnswers
        if linkedSearch != nil {
            let floor = listing ? 0 : filter.minScore ?? EngineServingBackend.minScore
            // Offline Macs and Macs with nothing to add, one line each, not one line a Mac under every
            // answer (an agent's review of 0.20.4).
            var offline: [String] = [], empty: [String] = [], ended: [String] = []
            defer {
                if !offline.isEmpty { content.append(diagnostic("Offline: \(offline.joined(separator: ", ")).")) }
                if !empty.isEmpty {
                    content.append(diagnostic((listing ? "No indexed file was last modified in that range on: " : "No results for \"\(query)\" on: ")
                                              + empty.joined(separator: ", ") + "."))
                }
                if !ended.isEmpty { content.append(diagnostic("No more results at offset \(offset) on: \(ended.joined(separator: ", ")).")) }
            }
            for a in answers {
                // THE SAME PAGE OF THAT MAC'S RANKING. It answered every page with its top results,
                // numbered from 1, so an agent paging through this Mac's read the linked ones again
                // each time.
                let kept = a.hits.filter { floor <= 0 || Double($0.score) / $0.lift >= VectorStore.relevanceFloor($0, base: floor) }
                let hits = Array(kept.dropFirst(offset).prefix(topK))
                if a.note == "offline" {
                    offline.append(a.mac)
                } else if let note = a.note {
                    content.append(diagnostic("On \(a.mac): \(note.hasSuffix(".") ? note : note + ".")"))
                } else if hits.isEmpty {
                    if kept.isEmpty { empty.append(a.mac) } else { ended.append(a.mac) }
                } else {
                    // THE WAY TO THE FILE GOES WITH THE PATHS. An agent given paths on another Mac and
                    // nothing else concluded it could only read the snippets: the tool's name was in
                    // the server instructions, which many clients never show the model.
                    let how = !a.canOpen ? "\(a.mac) does not allow opening its files, so only these snippets"
                        : cli ? "paths on \(a.mac); copy one here with: omni get_linked_file <path> --mac \"\(a.mac)\""
                        : "paths on \(a.mac); copy one here to read with get_linked_file, mac \"\(a.mac)\""
                    content.append(["type": "text", "text": "On \(a.mac) (\(how)):"])
                    for (i, h) in hits.enumerated() {
                        let score = Int((max(0, min(1, h.score)) * 100).rounded())
                        let loc = h.locator.isEmpty ? "" : ", \(h.locator)"
                        // To the second where the time is the point, as for this Mac's results.
                        let when = listing || a.shots[h.path] != nil ? ScreenHints.stamp(h.modified) : Self.shortDate(h.modified)
                        var text = "\(offset + i + 1). \(a.shots[h.path]?.link ?? h.path)  (\(h.fileKind)\(listing ? "" : ", \(score)%")\(loc), \(when))"
                        if maxSnippet > 0 {
                            let snippet = h.snippet.replacingOccurrences(of: "\n", with: " ")
                            if !snippet.isEmpty { text += "\n   \(String(snippet.prefix(maxSnippet)))" }
                        }
                        content.append(["type": "text", "text": text])
                    }
                    // That Mac's screenshots: the stretch of work each was taken in, on that Mac.
                    for line in ScreenHints.sessionLines(hits, a.shots, offset: offset, cli: cli, mac: a.mac) {
                        content.append(["type": "text", "text": line])
                    }
                    if a.canOpen, hits.contains(where: { a.shots[$0.path]?.link != nil }) {
                        content.append(["type": "text", "text": ScreenHints.notAFile(cli: cli, mac: a.mac)])
                    }
                }
                linked.append(["mac": a.mac, "note": a.note ?? NSNull(), "canOpen": a.canOpen, "results": hits.map { h -> [String: Any] in
                    var row: [String: Any] = ["path": a.shots[h.path]?.link ?? h.path, "kind": h.fileKind, "snippet": h.snippet,
                                              "locator": h.locator, "modified": h.modified, "size": h.size]
                    if !listing { row["score"] = Double(max(0, min(1, h.score))) }
                    if let moment = a.shots[h.path] { row["screenshot"] = ScreenHints.row(moment) }
                    return row
                }])
            }
        }

        let rows = !cli ? ReadOnlyRequest(id: 0, args: [:]) : await ServedWork.run {   // it asks the store
            ReadOnlyRequest(id: 0, args: ["results": SearchAdapter.rows(groups, backend: backend, passages: passages, scored: !listing, screen: screen, weaker: weaker)])
        }
        return answer(id: id, content, cli: cli) {
            var body: [String: Any] = ["results": rows.args["results"] ?? [],
                                       "grouped": group && !listing, "offset": offset, "ranked": pool.count,
                                       "more": Self.more(offset: offset, shown: groups.count, ranked: pool.count, deeper: deeper, maxOffset: maxOffset)]
            if !listing { body["query"] = query }
            if !linked.isEmpty { body["linked"] = linked }
            return body
        }
    }

    // MARK: - The search_inline tool

    private static func searchInlineToolDescriptor() -> [String: Any] {
        [
            "name": "search_inline",
            "title": "Search within specific files",
            "description": "Semantic search restricted to the files (or folders) you name: ranks the best-matching passages (chunks) INSIDE those paths for the query. Reuses the existing index - only the query is embedded, nothing is re-read from disk - so it is fast. Use it to pinpoint where in a known set of documents something is discussed. Each path may be an exact indexed file or a folder (all indexed files under it are included); paths that are not indexed are skipped.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "What to find inside the given files, described by meaning."
                    ],
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Absolute file paths to search within. A folder path includes every indexed file under it. Files not yet indexed are silently skipped."
                    ],
                    "top_k": [
                        "type": "integer",
                        "description": "Number of passages to return across all the given paths (default 10, max 100).",
                        "minimum": 1, "maximum": 100
                    ],
                    "max_snippet": [
                        "type": "integer",
                        "description": "Max characters of each passage (default 400, max 4000): the passage's own text, or the part of it closest to the query when it is longer. 0 omits passages.",
                        "minimum": 0, "maximum": 4000
                    ],
                    "exact": [
                        "type": "boolean",
                        "description": "Find the query as an exact phrase (any case, any spacing) in the files' text instead of by meaning: for names, numbers, codes and quotes. Scans are not searched."
                    ]
                ] as [String: Any],
                "required": ["query", "paths"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    private static func callSearchInline(id: Any, args: [String: Any], backend: any ServingBackend,
                                         surface: ServedSurface, cli: Bool) -> HTTPResponse {
        if AppModel.servedIndexObsolete.isOn {
            return result(id: id, ["content": [["type": "text", "text": AppModel.servedRebuildingMessage]], "isError": true])
        }
        guard let query = args["query"] as? String, !query.isEmpty else {
            return result(id: id, [
                "content": [["type": "text", "text": "search_inline failed: 'query' is required"]],
                "isError": true
            ])
        }
        // Read as read_file and file_status read a path: `~` expanded, "." and ".." and doubled
        // slashes folded, a screenshot's link (or omni://screenshots) back to what the index holds.
        // Taken as typed, "~/Documents/a.pdf" and "/Users/me/Documents/../Documents/a.pdf" named
        // no indexed file, and the answer was "no passages matched".
        let given = (args["paths"] as? [String])?.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        guard !given.isEmpty else {
            return result(id: id, [
                "content": [["type": "text", "text": "search_inline failed: 'paths' must be a non-empty array of absolute file or folder paths"]],
                "isError": true
            ])
        }
        if let err = FileStatusAdapter.relativePath(given) { return toolError(id: id, "search_inline failed: " + err) }
        let paths = given.map { normalizeStorePath(expandedPath($0)) }
        let topK = (args["top_k"] as? Int) ?? 10
        let maxSnippet = (args["max_snippet"] as? Int) ?? 400
        if args["exact"] as? Bool == true {
            return callPhrase(id: id, phrase: query, paths: paths, keep: topK, backend: backend, cli: cli)
        }

        let ranked = backend.searchInline(query, paths: paths, topK: topK, surface: surface)
        if ranked.tooBroad {
            // Refused, and said: it came back as "no passages matched", which is the one thing a
            // scope too wide to rank is not.
            return toolError(id: id, "search_inline failed: those paths hold more than \(VectorStore.inlineScopeLimit.formatted()) indexed passages, too many to rank in one call. Name narrower folders or the files themselves, or use search with 'folder' to find the files first.")
        }
        var hits = ranked.hits
        // Each passage is the chunk's own text now, not its stored 220-character opening: the
        // whole chunk when it fits `max_snippet`, else the window of it that matches the query.
        if maxSnippet > 0 {
            let found = backend.passages(for: hits.map { ($0.path, $0.chunkIndex, $0.locator) }, query: query, vector: nil, width: maxSnippet, waits: true,
                                         pinned: [])
            for i in hits.indices {
                guard let p = found[i] else { continue }
                hits[i].snippet = p.text
                if let l = p.locator { hits[i].locator = l }
            }
        }

        var content: [[String: Any]] = []
        if hits.isEmpty {
            content.append(diagnostic("No indexed passages in the given paths matched \"\(query)\". (search_inline only reads files Omni has already indexed; unindexed paths are skipped.)"))
        } else {
            for (i, h) in hits.enumerated() {
                let score = Int((max(0, min(1, h.score)) * 100).rounded())
                let loc = h.locator.isEmpty ? "" : ", \(h.locator)"
                var text = "\(i + 1). \(ScreenShots.served(h.path))  (\(h.kind), chunk \(h.chunkIndex), \(score)%\(loc))"
                if maxSnippet > 0 {
                    let snippet = oneLine(h.snippet)
                    if !snippet.isEmpty { text += "\n   \(String(snippet.prefix(maxSnippet)))" }
                }
                content.append(["type": "text", "text": text])
            }
        }
        return answer(id: id, content, cli: cli) {
            ["query": query, "results": hits.map { h -> [String: Any] in
                ["path": ScreenShots.served(h.path), "kind": h.kind, "chunk_index": h.chunkIndex,
                 "score": Double(max(0, min(1, h.score))), "snippet": h.snippet, "locator": h.locator]
            }]
        }
    }

    /// search_inline with `exact`: the phrase found in the files' text, where it occurs and how often.
    /// GREP OVER THE FILES AN AGENT IS WORKING WITH, for what meaning does not find - a name, an amount,
    /// a code, a quote - in formats it cannot grep itself (Word, PDF, Pages). Agents quote phrases
    /// constantly, and taking cross-document matching away from a research agent cut its accuracy from
    /// 82 to 40 (arXiv 2606.14885); the index reads no content words, only names and identifiers, so
    /// the text is read here, from the files the scope names.
    private static func callPhrase(id: Any, phrase: String, paths: [String], keep: Int,
                                   backend: any ServingBackend, cli: Bool) -> HTTPResponse {
        let found = backend.findPhrase(phrase, paths: paths, keep: keep)
        var content: [[String: Any]] = []
        for (i, p) in found.places.enumerated() {
            content.append(["type": "text", "text": "\(i + 1). \(ScreenShots.served(p.path))  (\(p.locator))\n   \(p.context)"])
        }
        var summary = found.total == 0
            ? "\"\(phrase)\" does not occur in the text of \(found.filesSearched) indexed file\(found.filesSearched == 1 ? "" : "s") in those paths."
            : "\(found.total) match\(found.total == 1 ? "" : "es") in \(found.filesWithMatches) of \(found.filesSearched) file\(found.filesSearched == 1 ? "" : "s")"
                + (found.total > found.places.count ? "; the first \(found.places.count) shown (top_k for more)." : ".")
        if found.filesInScope > found.filesSearched + found.scans + found.skipped {
            summary += " Only the first \(EngineServingBackend.maxPhraseFiles) of \(found.filesInScope) files were searched: name narrower paths."
        }
        if found.scans > 0 { summary += " \(found.scans) scanned PDF\(found.scans == 1 ? " was" : "s were") not searched: its text is OCR (ocr reads it)." }
        if !found.partial.isEmpty { summary += " Searched only partly (very long): \(found.partial.prefix(3).joined(separator: ", "))." }
        if found.filesInScope == 0 { summary = found.shots > 0 ? "" : "No indexed files in those paths." }
        if found.shots > 0 {
            // Not "does not occur": not looked at. A screenshot is found by search (by meaning, and an
            // exact code or name) and read on its picture.
            summary += (summary.isEmpty ? "" : " ") + "\(found.shots) screenshot\(found.shots == 1 ? " was" : "s were") not searched: Omni keeps no text of a screenshot to match."
                + (cli ? " omni search finds one by what was on screen; omni read_file <omni:// link> shows it."
                       : " search finds one by what was on screen; read_file with its omni:// link shows it.")
        }
        content.append(diagnostic(summary))
        return answer(id: id, content, cli: cli) {
            ["query": phrase, "exact": true, "total": found.total, "files_searched": found.filesSearched,
             "files_with_matches": found.filesWithMatches,
             "matches": found.places.map { ["path": ScreenShots.served($0.path), "locator": $0.locator, "context": $0.context] }]
        }
    }

    // MARK: - The read_file tool

    private static func readFileToolDescriptor() -> [String: Any] {
        [
            "name": "read_file",
            "title": "Read an indexed file",
            "description": "The text Omni read from an indexed text, code, PDF, Word, Pages, RTF, Keynote, PowerPoint, Excel or Numbers file, a stretch at a time (pages, lines, or characters; a slide or a sheet is a page): for reading past a search result in formats you may not open yourself. An indexed IMAGE comes back as a picture to look at, a JPEG whatever the file is (HEIC, a screenshot Omni took, a photo in Apple Photos); a screenshot also says when it was taken and what was in front. A PDF PAGE comes as a picture when region is given ([0, 0, 1, 1] for all of it): for a chart, a table, a form or a scan its text does not give. Read what is on a screenshot from its picture, with region to zoom into small text; the text search shows of it was read for finding and can drop or merge characters. Reads a copy get_linked_file made too. Audio and video have nothing to read; scans: use ocr.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path of a file Omni has indexed, or a screenshot's omni:// link, as search listed it."],
                    "page": ["type": "integer", "minimum": 1, "description": "PDF, deck or workbook: first page, slide or sheet (default 1); with region, the page to see."],
                    "line": ["type": "integer", "minimum": 1, "description": "Text and code: first line (default 1). A workbook: first row of the sheet `page` names (a hit's \"Stock A508:D518\" is row 508)."],
                    "offset": ["type": "integer", "minimum": 0, "description": "First character, for documents (default 0)."],
                    "max_edge": ["type": "integer", "minimum": 256, "maximum": pictureEdgeLimit, "description": "An image, or a PDF page with region: the longest edge of the picture, in pixels (default \(pictureMaxEdge)). Ask for more to read small text; a screenshot goes up to the display's own size."],
                    "region": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
                               "description": "An image or a PDF page: [left, top, right, bottom] of the part to see, in the picture's pixels or as fractions (0-1), at full resolution. For small text."],
                    "max_chars": ["type": "integer", "minimum": 100, "maximum": 20000, "description": "Default 4000; one page or line longer than that still comes whole."]
                ] as [String: Any],
                "required": ["path"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false]
        ]
    }

    /// Runs on the served work queue. Only files the index holds, outside the clipboard history:
    /// this is not a general file reader for whatever path an agent names.
    private static func callReadFile(id: Any, args: [String: Any], backend: any ServingBackend, cli: Bool) -> HTTPResponse {
        guard let raw = args["path"] as? String, !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return toolError(id: id, "read_file failed: 'path' is required")
        }
        let typed = raw.trimmingCharacters(in: .whitespaces)
        let photo = PhotoLibrary.Ref(typed) != nil
        let path = photo ? typed : normalizeStorePath(expandedPath(typed))
        let clip = AppModel.clipboardDirectory.path
        // A copy get_linked_file made is read like the file it is a copy of: the Mac it came from
        // served it from its own index.
        let linkedCopy = path.hasPrefix(RemoteFiles.shared.root.path + "/")
        if ScreenShots.isLink(path) {
            return toolError(id: id, "read_file failed: no screenshot at \(path) in Omni's screen history (deleted, or older than Settings > Screenshots keeps).")
        }
        guard photo || path.hasPrefix("/"), path != clip, !path.hasPrefix(clip + "/"),
              linkedCopy && FileManager.default.fileExists(atPath: path) || backend.fileStatus(paths: [path])[path] != nil else {
            return toolError(id: id, "read_file failed: \(path) is not in Omni's index. read_file reads only indexed files; file_status says which are.")
        }
        if photo || FileExtractor.kind(forExtension: (path as NSString).pathExtension.lowercased()) == .image {
            return readPicture(id: id, path: path, maxEdge: args["max_edge"] as? Int,
                               region: (args["region"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue }, cli: cli)
        }
        if let region = args["region"] as? [Any], FileExtractor.pdfExtensions.contains((path as NSString).pathExtension.lowercased()) {
            if args["offset"] != nil || args["line"] != nil {
                return toolError(id: id, "read_file failed: 'region' shows a PDF page as a picture: give 'page' with it, not 'offset' or 'line'")
            }
            return readPage(id: id, path: path, page: (args["page"] as? Int) ?? 1, maxEdge: args["max_edge"] as? Int,
                            region: region.compactMap { ($0 as? NSNumber)?.doubleValue }, cli: cli)
        }
        let maxChars = (args["max_chars"] as? Int) ?? 4000
        // `offset` reads by character from the start of the file, and was taken over `page` and
        // `line` without a word when both were given.
        if args["offset"] != nil, args["page"] != nil || args["line"] != nil {
            return toolError(id: id, "read_file failed: give 'offset' (by character) or 'page'/'line', not both")
        }
        // One page or line longer than the DEFAULT comes whole (up to the most max_chars takes); a
        // max_chars the caller chose is kept to, and the cut said.
        let outcome = TextSlice.read(path: path, page: args["page"] as? Int, line: args["line"] as? Int,
                                     offset: args["offset"] as? Int, maxChars: maxChars,
                                     wholeUnitUpTo: args["max_chars"] == nil ? 20000 : nil)
        switch outcome {
        case .scanned(let n):
            return toolError(id: id, "read_file: \(path) is a scanned PDF (\(n) page\(n == 1 ? "" : "s")) with no text layer. Use ocr with this path and the pages you want, e.g. pages \"1-3\", or look at one: page and region [0, 0, 1, 1].")
        case .media(let kind):
            return toolError(id: id, "read_file: \(path) is \(kind == "audio" ? "audio" : "a video"); Omni searches it by meaning but keeps no text of it to read.")
        case .unreadable(let why):
            return toolError(id: id, "read_file failed: \(why) (\(path)).")
        case .text(let s):
            let plural = s.unit == "character" ? "characters" : s.unit + "s"
            var head = s.start == s.end || s.unit == "character" && s.end - s.start <= 1
                ? "\(path): \(s.unit) \(s.start) of \(s.total)"
                : "\(path): \(plural) \(s.start)-\(s.end) of \(s.total)"
            if s.unit == "character" { head = "\(path): characters \(s.start)-\(s.end) of \(s.total)" }
            if s.unit == "row", let sheet = s.page { head += " in sheet \(sheet)" }
            if let cut = s.cut {
                // NEVER A SILENT CUT: `next` names the unit after this one, so the rest of a page or
                // a line longer than max_chars was skipped by an agent that read on.
                head += "; \(s.unit) \(s.end) is cut at \(s.text.count.formatted())" + (cut.length.map { " of \($0.formatted())" } ?? "") + " characters"
                if let resume = cut.resume { head += " (offset=\(resume) reads on from the cut)" }
                else if s.text.count < 20000 { head += " (max_chars up to 20000 reads more of it)" }
            }
            if let next = s.next {
                head += "; next: " + (s.unit == "character" ? "offset=\(next)" : s.unit == "row" ? "page=\(s.page ?? 1), line=\(next)" : "\(s.unit)=\(next)")
            } else { head += s.unit == "row" ? "; end of sheet" : "; end of file" }
            // The command line prints the header to stderr: `omni read_file x > x.md` is the text alone.
            let blocks = cli ? [diagnostic(head), ["type": "text", "text": s.text]] : [["type": "text", "text": head + "\n\n" + s.text]]
            return answer(id: id, blocks, cli: cli) {
                var out: [String: Any] = ["path": path, "unit": s.unit, "start": s.start, "end": s.end, "total": s.total,
                                          "next": s.next.map { $0 as Any } ?? NSNull(), "text": s.text]
                if let sheet = s.page { out["page"] = sheet }
                if let cut = s.cut {
                    var c: [String: Any] = ["shown": s.text.count]
                    if let n = cut.length { c["length"] = n }
                    if let r = cut.resume { c["resume_offset"] = r }
                    out["cut"] = c
                }
                return out
            }
        }
    }

    /// An indexed image as a picture an agent can look at: a JPEG, because that is what every
    /// model that reads images reads (HEIC only one of them does, and Claude Code's file reader
    /// refuses it). The file is converted when asked for and never stored twice; a screenshot is
    /// a frame of the screen history's video, taken out when asked for. Runs on the served work queue.
    private static func readPicture(id: Any, path: String, maxEdge: Int?, region raw: [Double]?, cli: Bool) -> HTTPResponse {
        let edge = min(max(maxEdge ?? pictureMaxEdge, 256), pictureEdgeLimit)
        // A screenshot is named by its link: its path has no file behind it.
        let shown = ScreenShots.served(path)
        // A REGION IS CUT FROM THE SOURCE: the whole picture at full resolution, then the part, so
        // small text comes back with every pixel the recording or the file has (a 1920 frame shown
        // at 1568 has lost a fifth of them). Without one, the picture at the edge it is shown at.
        var size = imageSize(path: path)
        // A Photos asset has no file to read a size from: its own pixels, as its search result
        // gives them. With none, a region was counted in whatever came back from PhotoKit (a
        // rendering of up to 4096), a frame no answer had named: pixels read off the picture as
        // shown, or off the result's width and height, cut another part or were refused.
        if size == nil, let ref = PhotoLibrary.Ref(path), let info = PhotoLibrary.info(ref), info.width > 0, info.height > 0 {
            size = (info.width, info.height)
        }
        var image: CGImage?
        if ScreenHints.isShot(path), let shot = AppModel.screenHistory.shot(atPath: path),
           let got = AppModel.screenHistory.picture(of: shot, maxDimension: raw == nil ? edge : 1 << 16) {
            image = got.image
            size = (got.width, got.height)      // the frame as it was recorded: what a region counts in
        }
        let sourceEdge = raw == nil ? edge : size.map { max($0.width, $0.height) } ?? pictureEdgeLimit
        guard var image = image ?? Self.image(path: path, maxEdge: sourceEdge) else {
            return toolError(id: id, "read_file failed: \(FileExtractor.isDataless(path) ? FileExtractor.inICloudOnly : "the image could not be opened") (\(shown)).")
        }
        var cut: CGRect?
        if let raw {
            let whole = size ?? (image.width, image.height)
            let asked: CGRect
            switch Self.region(raw, of: whole) {
            case .success(let r): asked = r
            case .failure(let why): return toolError(id: id, why.message)
            }
            let sx = CGFloat(image.width) / CGFloat(whole.width), sy = CGFloat(image.height) / CGFloat(whole.height)
            let rect = CGRect(x: asked.minX * sx, y: asked.minY * sy, width: asked.width * sx, height: asked.height * sy).integral
            guard let part = image.cropping(to: rect) else {
                return toolError(id: id, "read_file failed: the region could not be cut (\(shown)).")
            }
            image = Self.fitted(part, maxEdge: edge)
            cut = asked
        }
        guard let data = jpegBase64(image, quality: 0.8) else {
            return toolError(id: id, "read_file failed: the image could not be opened (\(shown)).")
        }
        var head = "\(shown): image"
        if let size { head += ", \(size.width) x \(size.height) pixels" }
        if let cut { head += ", region \(Self.corners(cut))" }
        let full = cut == nil && size.map { image.width == $0.width && image.height == $0.height } == true
        if !full || cut != nil { head += ", shown at \(image.width) x \(image.height)" }
        var shot: [String: Any]?
        if let moment = ScreenHints.moment(ofShot: path) {
            let front = [moment.app, moment.title].filter { !$0.isEmpty }.joined(separator: " - ")
            head += "\nScreenshot taken \(ScreenHints.stamp(moment.taken))" + (front.isEmpty ? "" : ", in front: \(front)")
            if let span = moment.span { head += "\nIt was " + ScreenHints.sessionText(span, cli: cli) }
            shot = ScreenHints.row(moment)
        }
        var picture: [String: Any] = ["type": "image", "data": data, "mimeType": "image/jpeg"]
        picture[pictureMark] = shown
        return answer(id: id, [cli ? diagnostic(head) : ["type": "text", "text": head], picture], cli: cli) {
            var out: [String: Any] = ["path": shown, "kind": "image", "shown_width": image.width, "shown_height": image.height]
            if let size { out["width"] = size.width; out["height"] = size.height }
            if let cut { out["region"] = Self.numbers(cut) }
            if let shot { out["screenshot"] = shot }
            return out
        }
    }

    /// A PDF's page, or the part of it asked for, as a picture: what its text does not give (a
    /// chart, a form, a scan), seen by the model that asked. No model of Omni's runs.
    private static func readPage(id: Any, path: String, page n: Int, maxEdge: Int?, region raw: [Double], cli: Bool) -> HTTPResponse {
        guard !FileExtractor.isDataless(path) else {
            return toolError(id: id, "read_file failed: \(FileExtractor.inICloudOnly) (\(path)).")
        }
        guard let doc = PDFDocument(url: URL(fileURLWithPath: path)), !doc.isLocked, doc.pageCount > 0 else {
            return toolError(id: id, "read_file failed: the PDF could not be opened (\(path)).")
        }
        let total = doc.pageCount
        guard n <= total, let page = doc.page(at: n - 1) else {
            return toolError(id: id, "read_file failed: page \(n) is past the end (\(total) page\(total == 1 ? "" : "s")) (\(path)).")
        }
        // A page has no pixels of its own: a region counts in the page as it comes whole by default.
        let points = FileExtractor.shownSize(page)
        let k = CGFloat(pictureMaxEdge) / max(points.width, points.height, 1)
        let size = (width: Int((points.width * k).rounded()), height: Int((points.height * k).rounded()))
        let part: CGRect
        switch region(raw, of: size) {
        case .success(let r): part = r
        case .failure(let why): return toolError(id: id, why.message)
        }
        let edge = min(max(maxEdge ?? pictureMaxEdge, 256), pictureEdgeLimit)
        guard let image = FileExtractor.picture(of: page, part: CGRect(x: part.minX / k, y: part.minY / k, width: part.width / k, height: part.height / k), maxEdge: edge),
              let data = jpegBase64(image, quality: 0.8) else {
            return toolError(id: id, "read_file failed: the page could not be drawn (\(path)).")
        }
        let whole = Int(part.width.rounded()) >= size.width && Int(part.height.rounded()) >= size.height
        let head = "\(path): page \(n) of \(total), \(size.width) x \(size.height) pixels"
            + (whole ? "" : ", region \(corners(part))") + (whole && image.width == size.width ? "" : ", shown at \(image.width) x \(image.height)")
        return answer(id: id, [cli ? diagnostic(head) : ["type": "text", "text": head],
                               ["type": "image", "data": data, "mimeType": "image/jpeg", pictureMark: path]], cli: cli) {
            var out: [String: Any] = ["path": path, "kind": "page", "page": n, "total": total, "width": size.width, "height": size.height,
                                      "shown_width": image.width, "shown_height": image.height]
            if !whole { out["region"] = numbers(part) }
            return out
        }
    }

    private struct RegionError: Error { let message: String }

    /// `region` as read_file takes it - four numbers in the picture's pixels, or fractions of it - in
    /// pixels, its corners in order and inside the picture.
    private static func region(_ raw: [Double], of size: (width: Int, height: Int)) -> Result<CGRect, RegionError> {
        guard raw.count == 4, raw.allSatisfy(\.isFinite) else {
            return .failure(RegionError(message: "read_file: 'region' takes four numbers, [left, top, right, bottom], in the picture's pixels or as fractions of it (0-1)."))
        }
        let (w, h) = (Double(size.width), Double(size.height))
        let r = raw.allSatisfy { $0 >= 0 && $0 <= 1 } ? [raw[0] * w, raw[1] * h, raw[2] * w, raw[3] * h] : raw
        let x0 = max(0, min(r[0], r[2])), x1 = min(w, max(r[0], r[2]))
        let y0 = max(0, min(r[1], r[3])), y1 = min(h, max(r[1], r[3]))
        guard x1 - x0 >= 8, y1 - y0 >= 8 else {
            return .failure(RegionError(message: "read_file: 'region' is outside the picture (\(size.width) x \(size.height) pixels) or under 8 pixels across."))
        }
        return .success(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
    }
    private static func numbers(_ r: CGRect) -> [Int] { [r.minX, r.minY, r.maxX, r.maxY].map { Int($0.rounded()) } }
    private static func corners(_ r: CGRect) -> String { let n = numbers(r); return "\(n[0]),\(n[1]) to \(n[2]),\(n[3])" }

    /// A picture no longer than `maxEdge` on its long side; never enlarged.
    private static func fitted(_ image: CGImage, maxEdge: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxEdge, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        let k = Double(maxEdge) / Double(longest)
        let w = max(1, Int((Double(image.width) * k).rounded())), h = max(1, Int((Double(image.height) * k).rounded()))
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return image }
        cg.interpolationQuality = .high
        cg.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return cg.makeImage() ?? image
    }

    /// An image file's pixel size as it is shown (its orientation applied). nil for a Photos asset
    /// and for a file that does not open.
    private static func imageSize(path: String) -> (width: Int, height: Int)? {
        guard path.hasPrefix("/"), let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let turned = ((props[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
        return turned ? (h, w) : (w, h)
    }

    // MARK: - The file_status tool

    private static func fileStatusToolDescriptor() -> [String: Any] {
        [
            "name": "file_status",
            "title": "Check whether files are indexed",
            "description": "For each given absolute file path, whether Omni's index covers it: its kind, how many chunks (pages/passages) are indexed, and whether the file on disk still matches the indexed version (up to date, stale, or missing); for a file that is not indexed, why. Use it to check coverage before search_inline, or to tell whether a file's latest edits are searchable yet. Nothing is embedded or read from the file's contents.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Absolute file paths to check (files, not folders; up to 2048)."
                    ] as [String: Any]
                ] as [String: Any],
                "required": ["paths"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    private static func callFileStatus(id: Any, args: [String: Any], backend: any ServingBackend,
                                       snap: SourcesSnapshot?, cli: Bool, onThisMac: Bool = true) -> HTTPResponse {
        let paths = (args["paths"] as? [String])?.filter { !$0.isEmpty } ?? []
        guard !paths.isEmpty else {
            return result(id: id, [
                "content": [["type": "text", "text": "file_status failed: 'paths' must be a non-empty array of absolute file paths"]],
                "isError": true
            ])
        }
        // Same cap as POST /v1/files/status: an unbounded batch would sweep the store's
        // queue and stat the disk once per path.
        guard paths.count <= servingMaxInputs else {
            return result(id: id, [
                "content": [["type": "text", "text": "file_status failed: 'paths' exceeds \(servingMaxInputs) items"]],
                "isError": true
            ])
        }
        if let err = FileStatusAdapter.relativePath(paths) { return toolError(id: id, "file_status failed: " + err) }
        let rows = FileStatusAdapter.rows(for: paths, backend: backend)

        let content: [[String: Any]] = rows.enumerated().map { i, row in
            let p = row["path"] as? String ?? ""
            let line: String
            if row["indexed"] as? Bool == true {
                let kind = row["kind"] as? String ?? "?"
                let chunks = row["chunk_count"] as? Int ?? 0
                let fresh: String
                if row["up_to_date"] as? Bool == true { fresh = "up to date" }
                else if row["exists"] as? Bool == true { fresh = "STALE: file changed on disk since indexing" }
                else { fresh = ScreenHints.isShot(p) ? "no longer in the screen history" : "file MISSING on disk" }
                line = "\(i + 1). \(p)  indexed (\(kind), \(chunks) chunk\(chunks == 1 ? "" : "s"), \(fresh))"
            } else {
                // WHY NOT, since the next step differs: a bare "NOT indexed" for a folder or a URL
                // read as "go and index it", and sent agents to add_source.
                let asked = i < paths.count ? paths[i] : p
                var isDir: ObjCBool = false
                let why: String
                if PhotoLibrary.isPhotoPath(p) {
                    why = snap?.sources.contains(where: { $0.key == p }) == true
                        ? "a Photos source, not a file: search covers it, and list_sources says how many photos it holds"
                        : "NOT indexed: no such photo in the index"
                }
                else if p == ScreenHistory.linkScheme { why = "the screenshots Omni took, not a file: search inside them with search's 'folder'" }
                else if ScreenShots.isLink(p) { why = "no screenshot at that moment in Omni's screen history" }
                else if !asked.hasPrefix("/") && !asked.hasPrefix("~") { why = "not an absolute file path" }
                // A CALLER ON THE NETWORK IS TOLD NOTHING OF THE DISK OUTSIDE THE INDEXED FOLDERS, as
                // /v1/files/status tells it nothing: "no such file", "a folder" and "outside the
                // folders" between them answered whether any path on the Mac exists.
                else if !onThisMac, !ScreenShots.isFolder(p),
                        !(snap?.sources.contains { $0.kind == "folder" && RootScope.covers($0.key, p) } ?? false) {
                    why = "NOT indexed: outside the folders Omni indexes (list_sources shows them)"
                }
                else if !ScreenShots.isFolder(p), !FileManager.default.fileExists(atPath: p, isDirectory: &isDir) { why = "no such file" }
                else if isDir.boolValue || ScreenShots.isFolder(p) { why = "a folder, not a file: search inside it with search's 'folder', or list_sources for what is indexed" }
                else { why = notIndexedWhy(p, snap) }
                line = "\(i + 1). \(p)  \(why)"
            }
            return ["type": "text", "text": line]
        }
        return answer(id: id, content, cli: cli) { ["files": rows] }
    }

    /// Why a file that exists is not in the index, as far as Omni can tell without reading it. The
    /// next step differs for each - wait, ask the user to resume, add a folder (only when asked), or
    /// accept that Omni does not read this file - and one vague line for all of them read as "not
    /// on this Mac" to every agent that met it.
    private static func notIndexedWhy(_ path: String, _ snap: SourcesSnapshot?) -> String {
        guard let snap else { return "NOT indexed (outside the indexed folders, a kind Omni skips, or not reached yet)" }
        let real = realpath(path, nil).map { r in defer { free(r) }; return String(cString: r) } ?? path
        guard let source = snap.sources.first(where: { s in
            s.kind == "folder" && (RootScope.covers(s.key, path) || RootScope.covers(s.key, real))
        }) else {
            return "NOT indexed: outside the folders Omni indexes (list_sources shows them; add_source adds one when the user asks)"
        }
        if source.paused {
            return "NOT indexed: its folder \(source.key) is paused (pause_source with paused=false resumes it, when the user asks)"
        }
        // A LINK INSIDE A FOLDER IS NOT INDEXED, and neither is a path through one (issue #34): it
        // read "queued for indexing" for as long as it was asked. Where the link leads is said
        // only when that is inside an indexed folder too, which is the path to ask about.
        if RootScope.covers(source.key, path), FileCrawler.isBehindLink(path, root: source.key, resolved: real) {
            let there = real != path && snap.sources.contains { $0.kind == "folder" && RootScope.covers($0.key, real) }
            return "NOT indexed under this path: it is a symbolic link, or is reached through one, and Omni indexes a folder's own files"
                + (there ? " (the file is \(real): ask about that path)" : "")
        }
        // Ahead of "queued" and "indexing now": what a rule leaves out never comes, however long the wait.
        if snap.ignore.isIgnoredIncludingAncestors(RootScope.covers(source.key, real) ? real : path, isDir: false, root: source.key) {
            return "NOT indexed: an ignore rule leaves it out (the user's .omniignore, in Omni's Settings > Content)"
        }
        // Queued by a file event: the file itself, or a folder it arrived in.
        var queued = false
        for p in Set([path, real]) where !queued {
            var at = p
            while !queued, at.count > source.key.count {
                queued = snap.waiting.contains { $0.contains(at) }
                at = (at as NSString).deletingLastPathComponent
            }
        }
        if queued {
            if snap.paused { return "NOT indexed yet: queued, but indexing is PAUSED in Omni until the user resumes it (File > Resume Indexing)" }
            if let held = snap.heldBy { return "NOT indexed yet: queued, waiting while \(held)" }
            // The queue's oldest change, not this file's: it is the only time the queue keeps.
            let since = snap.waitingSince.map { ", behind changes waiting since " + SourcesSnapshot.clock($0) } ?? ""
            return "NOT indexed yet: queued for indexing\(since)"
        }
        if source.indexing {
            let progress = source.total > 0 ? " (\(source.done.formatted()) of \(source.total.formatted()))" : ""
            return "NOT indexed yet: Omni is indexing \(source.name) now\(progress)"
        }
        let ext = (path as NSString).pathExtension
        if !ext.isEmpty, FileExtractor.kind(forExtension: ext) == nil {
            return "NOT indexed: .\(ext.lowercased()) is not a kind of file Omni indexes"
        }
        if snap.paused {
            return "NOT indexed yet: indexing is PAUSED in Omni until the user resumes it (File > Resume Indexing)"
        }
        // The file is in an indexed folder, so these are about a file Omni was asked to read. The
        // one line for every case left an empty file and one Omni may not open reading the same.
        let attrs = try? FileManager.default.attributesOfItem(atPath: real)
        if (attrs?[.size] as? Int) == 0 { return "NOT indexed: the file is empty" }
        if !FileManager.default.isReadableFile(atPath: real) {
            return "NOT indexed: its permissions do not let Omni read it"
        }
        if ext.lowercased() == "pdf", PDFDocument(url: URL(fileURLWithPath: real))?.isLocked == true {
            return "NOT indexed: the PDF is password-protected"
        }
        if FileExtractor.textExtensions.contains(ext.lowercased()), FileExtractor.looksBinary(URL(fileURLWithPath: real)) {
            return "NOT indexed: its contents are binary, not text"
        }
        if let m = attrs?[.modificationDate] as? Date, m.timeIntervalSinceNow > -10 {
            return "NOT indexed yet: changed in the last few seconds"
        }
        return "NOT indexed: its kind is turned off in Settings, or Omni could not read its contents"
    }

    // MARK: - The tag_image tool

    private static func tagImageToolDescriptor() -> [String: Any] {
        [
            "name": "tag_image",
            "title": "Describe an image with open-vocabulary tags",
            "description": "Return short descriptive tags for images on this Mac (a photo, a screenshot, a scanned page, a video frame). Give absolute file paths inside the user's indexed folders. By default this reports the tags Omni already generated at index time, which are the same words the `tag:` search qualifier matches, so it is instant and costs nothing. Set recompute=true to run the vision model now instead - use that only for a file Omni has not indexed yet, or when the file changed since it was indexed. Tags are single lowercase words and may include other languages.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Absolute image paths inside the user's indexed folders."
                    ] as [String: Any],
                    "recompute": [
                        "type": "boolean",
                        "description": "Run the vision model now rather than reading stored tags. Slower (a forward pass per image, plus 5 refinement crops) and capped at \(mcpTagRecomputeMax) images. Off by default."
                    ] as [String: Any],
                    "top_k": [
                        "type": "integer", "minimum": 1, "maximum": 25,
                        "description": "How many tags per image when recomputing (1-25, default 5). Ignored when reading stored tags."
                    ] as [String: Any]
                ] as [String: Any],
                "required": ["paths"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    /// Recompute is far more expensive than a stored read (6 GPU forwards per image in HQ mode),
    /// and an agent cannot see that cost, so it gets a much tighter cap than servingMaxInputs.
    private static let mcpTagRecomputeMax = 4

    private static func callTagImage(id: Any, args: [String: Any], backend: any ServingBackend, cli: Bool) -> HTTPResponse {
        let paths = (args["paths"] as? [String])?.filter { !$0.isEmpty } ?? []
        guard !paths.isEmpty else {
            return result(id: id, [
                "content": [["type": "text", "text": "tag_image failed: 'paths' must be a non-empty array of absolute image paths"]],
                "isError": true
            ])
        }
        if let err = FileStatusAdapter.relativePath(paths) { return toolError(id: id, "tag_image failed: " + err) }
        let recompute = (args["recompute"] as? Bool) ?? false
        let topK = (args["top_k"] as? Int) ?? OmniTagger.topK

        let rows: [[String: Any]]
        if recompute {
            guard paths.count <= mcpTagRecomputeMax else {
                return result(id: id, [
                    "content": [["type": "text", "text": "tag_image failed: recompute is limited to \(mcpTagRecomputeMax) images per call; drop recompute to read stored tags for more"]],
                    "isError": true
                ])
            }
            guard let computed = TagAdapter.computeRows(paths: paths, topK: topK, backend: backend) else {
                return result(id: id, [
                    "content": [["type": "text", "text": "tag_image failed: tagging is unavailable (it is switched off, or the label cache is still building)"]],
                    "isError": true
                ])
            }
            rows = computed
        } else {
            rows = FileTagsAdapter.rows(for: paths, backend: backend)
        }

        let content: [[String: Any]] = rows.enumerated().map { i, row in
            let p = row["path"] as? String ?? ""
            let tags = row["tags"] as? [String] ?? []
            let line: String
            if let err = row["error"] as? String {
                line = "\(i + 1). \(p)  \(err)"
            } else if !tags.isEmpty {
                line = "\(i + 1). \(p)  \(tags.joined(separator: ", "))"
            } else if row["indexed"] as? Bool == false {
                line = "\(i + 1). \(p)  NOT indexed (tag it now with recompute)"
            } else if row["taggable"] as? Bool == false {
                line = "\(i + 1). \(p)  not an image (only images, scanned pages and video carry tags)"
            } else {
                line = "\(i + 1). \(p)  no tags yet"
            }
            return ["type": "text", "text": line]
        }
        return answer(id: id, content, cli: cli) { ["files": rows] }
    }

    // MARK: - The ocr tool

    private static func ocrToolDescriptor() -> [String: Any] {
        [
            "name": "ocr",
            "title": "Transcribe a scanned document or image to Markdown",
            "description": "Read the text of a scanned PDF or a photographed page on this Mac with Omni's on-device OCR model, as Markdown: tables as HTML, formulas as LaTeX, headers and footers dropped. Use it when a file's text is not otherwise readable - a PDF with no text layer, or an image of a document. A screenshot Omni took is read better from its picture (read_file, with region for small text): OCR can drop or merge repeated characters and miss a block. Give an absolute path inside the user's indexed folders. At most \(OCRServing.maxPagesMCP) pages per call, the first \(OCRServing.maxPagesMCP) by default; the reply says which pages remain, so call again with `pages` for the next ones. Pages Omni has transcribed before come back instantly. A page takes a few seconds on the GPU, and the first call loads the model.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": [
                        "type": "string",
                        "description": "Absolute path of a PDF or image inside the user's indexed folders."
                    ],
                    "pages": [
                        "type": "string",
                        "description": "Pages to transcribe, counted from 1 as search results name them: \"3\", \"1-5\" or \"2,7-9\". Default: the first \(OCRServing.maxPagesMCP)."
                    ]
                ] as [String: Any],
                "required": ["path"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    private static func callOCR(id: Any, args: [String: Any], cli: Bool) async -> HTTPResponse {
        guard let path = args["path"] as? String, !path.isEmpty else {
            return toolError(id: id, "ocr failed: 'path' (an absolute file path) is required")
        }
        let document: OCRServing.Document
        switch OCRServing.open(path: path, inlineHint: false) {
        case .success(let d): document = d
        case .failure(let f): return toolError(id: id, "ocr failed: \(f.message)")
        }
        let count = document.pageCount
        var selected: [Int]
        switch OCRServing.parsePages(args["pages"], count: count, oneBased: true) {
        case .success(let p): selected = p ?? Array(0 ..< min(count, OCRServing.maxPagesMCP))
        case .failure(let f): return toolError(id: id, "ocr failed: \(f.message)")
        }
        guard selected.count <= OCRServing.maxPagesMCP else {
            return toolError(id: id, "ocr failed: \(selected.count) pages asked for; at most \(OCRServing.maxPagesMCP) per call")
        }
        let job: OCRServing.Job
        switch await OCRServing.prepare([(document, selected)]) {
        case .success(let j): job = j
        case .failure(let f): return toolError(id: id, "ocr failed: \(f.message)")
        }
        let pages: [OCRServing.Page]
        switch await job.run() {
        case .success(let p): pages = p
        case .failure(let f): return toolError(id: id, "ocr failed: \(f.message)")
        }

        // The path `open` resolved, not the argument: a file:// URL run through the path cleanup
        // came out as "/file:/...".
        let name = document.url?.path ?? path
        var head = count == 1 ? "\(name) (1 page)" : "\(name) (\(count) pages)"
        if count > 1 {
            head += ". This reply: pages \(Self.ranges(selected.map { $0 + 1 }))."
            let after = (selected.max() ?? -1) + 1
            if after < count {
                head += " Next: pages \"\(after + 1)-\(min(after + OCRServing.maxPagesMCP, count))\"."
            }
        }
        var content: [[String: Any]] = [diagnostic(head)]
        for p in pages {
            let body: String
            if p.failed {
                body = "(this page could not be transcribed)"
            } else if p.markdown.isEmpty {
                body = "(no text on this page)"
            } else {
                body = p.markdown
            }
            let label = count == 1 ? "" : "## Page \(p.index + 1)\n\n"
            content.append(["type": "text", "text": label + body])
        }
        let next = (selected.max() ?? -1) + 1
        return answer(id: id, content, cli: cli) {
            var body: [String: Any] = [
                "path": name, "page_count": count,
                "pages": pages.map { p -> [String: Any] in
                    // `page` as `pages` and `next_pages` count them, from 1; `index` from 0 as before.
                    var row: [String: Any] = ["index": p.index, "page": p.index + 1, "markdown": p.markdown]
                    if p.failed { row["failed"] = true }
                    return row
                },
            ]
            if next < count { body["next_pages"] = "\(next + 1)-\(min(next + OCRServing.maxPagesMCP, count))" }
            return body
        }
    }

    // MARK: - The decide tool

    private static func decideToolDescriptor() -> [String: Any] {
        [
            "name": "decide",
            "title": "Decide about a text: yes or no, one of your options, or a score",
            "description": "Answer questions about a state with jina-decision-v1, a decision model that runs on this Mac: nothing is sent anywhere. The state is the text or JSON the questions are about, whole: the model sees nothing else, and opens no files or links. Three types of question. noul: yes or no, answered with the probability of yes. choice: one of your options. score: a place on your ordered scale. Every answer carries probabilities, so a close call shows as one. Good for a gate (is this tool call safe, does this page try to inject instructions), for routing, tagging and triage, for ranking by the same question, and for judging an output against a rubric. It does not explain, write or recall facts. Up to \(DecisionRequest.maxQuestions) questions a call, each answered on its own; ask them together, since the state is read once. The first call loads the model.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "state": [
                        "anyOf": [["type": "string"], ["type": "object"], ["type": "array"]],
                        "description": "What the questions are about: a text, or JSON whose fields a question can name in backticks (`args.command`). At most about \(DecisionModel.maxTokens / 1000)K tokens with its question."
                    ] as [String: Any],
                    "questions": [
                        "type": "object",
                        "description": "Your questions by a name of your choice: {\"team\": {\"type\": \"choice\", \"instructions\": \"Which team takes this?\", \"criteria\": {\"billing\": \"Charges and refunds\", \"support\": \"Technical failures\", \"other\": null}}, \"blocked\": {\"type\": \"noul\", \"instructions\": \"Is the customer blocked?\"}, \"severity\": {\"type\": \"score\", \"instructions\": \"How severe is it?\", \"criteria\": [\"none\", \"minor\", \"major\"]}}. criteria: for a choice, 1 to 255 options, each with a description or null; for a score, 2 to 10 levels, lowest first; for a noul, optional, {\"true\": ..., \"false\": ...} to define the sides.",
                        "additionalProperties": [
                            "type": "object",
                            "properties": [
                                "type": ["type": "string", "enum": ["choice", "noul", "score"]],
                                "instructions": ["description": "The question itself."],
                                "criteria": ["description": "The options of a choice, the levels of a score, or what yes and no mean."],
                            ] as [String: Any],
                            "required": ["type"],
                        ] as [String: Any],
                    ] as [String: Any],
                ] as [String: Any],
                "required": ["state", "questions"]
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false]
        ]
    }

    private static func callDecide(id: Any, body: Data, cli: Bool) async -> HTTPResponse {
        guard case .object(var args)? = (try? DecisionJSON(parsing: body))?["params"]?["arguments"] else {
            return toolError(id: id, "decide failed: `state` and `questions` are required")
        }
        // Some clients send an object argument as its JSON text.
        if let i = args.firstIndex(where: { $0.key == "questions" }), let text = args[i].value.string,
           let parsed = try? DecisionJSON(parsing: text) { args[i].value = parsed }
        switch await DecisionServing.answer(.object(args)) {
        case .failure(let f): return toolError(id: id, "decide failed: \(f.message)")
        case .success(let (request, answers, tokens)):
            let json = DecisionServing.answersJSON(request, answers)
            let text = cli ? DecisionServing.lines(request, answers) : DecisionServing.lines(request, answers) + "\n\n" + json.dump()
            return answer(id: id, [["type": "text", "text": text]], cli: cli) {
                ["model": DecisionModelCatalog.modelID, "usage": ["input_tokens": tokens],
                 "answers": (try? JSONSerialization.jsonObject(with: Data(json.dump().utf8))) ?? [:] as [String: Any]]
            }
        }
    }

    /// "1-3, 7" for [1, 2, 3, 7].
    private static func ranges(_ pages: [Int]) -> String {
        var out: [String] = []
        var start: Int?
        var prev = 0
        for p in pages.sorted() {
            if start != nil, p == prev + 1 { prev = p; continue }
            if let s = start { out.append(s == prev ? "\(s)" : "\(s)-\(prev)") }
            start = p; prev = p
        }
        if let s = start { out.append(s == prev ? "\(s)" : "\(s)-\(prev)") }
        return out.joined(separator: ", ")
    }

    // mimeType(forPath:) is shared with the HTTP adapters - see SchemaAdapters.swift.

    /// Compact human-readable media suffix for a hit's text line:
    /// resolution for images ("4032x3024"), duration for audio/video ("12:34", "1:23:45"), and
    /// the indexed byte size - the quality clues an agent needs to pick between similar hits.
    private static func mediaLabel(width: Int, height: Int, duration: Double, bytes: Int) -> String {
        var parts: [String] = []
        if width > 0 && height > 0 { parts.append("\(width)x\(height)") }
        if duration > 0 {
            let s = Int(saturating: duration.rounded())
            parts.append(s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                                   : String(format: "%d:%02d", s / 60, s % 60))
        }
        if bytes > 0 { parts.append(bytesLabel(bytes)) }
        return parts.isEmpty ? "" : ", " + parts.joined(separator: ", ")
    }

    /// "8.2 MB"-style label without ByteCountFormatter (not documented thread-safe; this runs
    /// on the connection's detached task).
    private static func bytesLabel(_ bytes: Int) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = Double(bytes), i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(bytes) B" : String(format: v < 10 ? "%.1f %@" : "%.0f %@", v, units[i])
    }

    // MARK: - Inline thumbnails

    /// What is said over an answer's sheets: how many pictures on how many, and how to see one
    /// whole. `read_file` shows an image and refuses a scanned PDF, whose page `ocr` reads: said
    /// only when there is a scan, by the page its tile names.
    static func sheetLine(pictures: Int, sheets: Int, scans: Bool, cli: Bool) -> String {
        let read = cli ? "omni read_file <path>" : "read_file", ocr = cli ? "omni ocr <path> --pages <n>" : "ocr with that as `pages`"
        return "The \(pictures) pictures on \(sheets == 1 ? "one sheet" : "\(sheets) sheets"), numbered as above, each cut to what it shows. "
            + (scans ? "\(read) shows an image whole; a scan's tile names its page, and \(ocr) reads it." : "\(read) shows one whole.")
    }

    /// `work(0 ..< count)`, four at a time, in order. Four threads and no more: as many pictures
    /// as the window decodes at once, and as many readers as the screen history keeps.
    static func fourAtATime<T>(_ count: Int, _ work: @escaping @Sendable (Int) -> T) -> [T] {
        guard count > 1 else { return (0 ..< count).map(work) }
        let slots = UnsafeMutablePointer<T?>.allocate(capacity: count)
        slots.initialize(repeating: nil, count: count)
        defer { slots.deinitialize(count: count); slots.deallocate() }
        nonisolated(unsafe) let out = slots       // each index is written by one lane only
        let lanes = min(4, count)
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            for k in stride(from: lane, to: count, by: lanes) { out[k] = work(k) }
        }
        return (0 ..< count).map { slots[$0]! }
    }

    /// The media results of an answer as sheets (ContactSheet), each a base64 JPEG: one while five
    /// columns hold them, more when not (`ContactSheet.sheets`). Each tile: the result's number,
    /// and under it a name and a line of what it is (a file's name, its date and size; a
    /// screenshot's window and moment; a scan's page). Each picture is made once, four at a time,
    /// and what is blank round its content found while it is in hand (`content(of:)`): the tile
    /// shows the content and has its shape. `numbers`: the results on a sheet, in its order.
    /// Empty when nothing could be drawn.
    ///
    /// FOR AN AGENT, NEVER FOR THE WINDOW (Han, 2026-11-30): MCP, the command line and REST answer
    /// with it; the app's own results are tiles a person scrolls.
    static func sheets(of results: [(number: Int, hit: SearchHit, locator: String)],
                       screen: [String: ScreenHints.Moment]) -> [(jpeg: String, width: Int, height: Int, numbers: [Int])] {
        let edge = ContactSheet.pictureEdge(count: results.count)
        struct Made: @unchecked Sendable { let picture: CGImage; let content: CGRect }
        let made = fourAtATime(results.count) { i -> Made? in
            let h = results[i].hit
            let picture = h.kind == FileKind.scan.rawValue ? pdfPage(path: h.path, pageIndex: pageIndex(from: h.locator), maxEdge: edge)
                : image(path: h.path, maxEdge: ContactSheet.pictureEdge(count: results.count, width: h.width, height: h.height), tile: true)
            return picture.map { Made(picture: $0, content: ContactSheet.content(of: $0)) }
        }
        let tiles = results.enumerated().map { i, r -> ContactSheet.Tile in
            let h = r.hit
            var name = (h.path as NSString).lastPathComponent
            // What the name gives way to. A page says where in its file the picture is (a picture's
            // own "Text" does not).
            var place = h.kind == FileKind.scan.rawValue ? r.locator : ""
            var detail = [shortDate(h.modified), h.width > 0 && h.height > 0 ? "\(h.width) x \(h.height)" : ""]
            let shot = screen[h.path]
            if let moment = shot {
                let front = [moment.app, moment.title].filter { !$0.isEmpty }.joined(separator: " - ")
                name = front.isEmpty ? "Screenshot" : front
                // Sixteen shots of one window have one name: the time of day is what tells them
                // apart, and stays; the day goes first on a narrow tile.
                let stamp = ScreenHints.stamp(moment.taken)                  // 2026-11-10T13:49:13-08:00
                place = String(stamp.dropFirst(11).prefix(8))
                detail = [String(stamp.prefix(10))]
            }
            // The tile's shape is the shape of what the picture shows; one that could not be made
            // keeps the shape the index knows it by.
            let picture = made[i]?.picture
            return ContactSheet.Tile(number: r.number, width: picture?.width ?? h.width, height: picture?.height ?? h.height,
                                     ownWidth: ownWidth(of: h, made: picture, edge: edge),
                                     content: made[i]?.content ?? CGRect(x: 0, y: 0, width: 1, height: 1), name: name, place: place,
                                     detail: detail.filter { !$0.isEmpty }.joined(separator: "  "), nameIsFile: shot == nil)
        }
        // Each picture scaled to its tile in the same lanes: done in the one draw, one after
        // another, it was 40-65 ms of a sheet.
        let sheets = ContactSheet.sheets(tiles)
        var frames = [CGRect](repeating: .zero, count: tiles.count)
        for sheet in sheets { for (k, i) in sheet.tiles.enumerated() { frames[i] = sheet.layout.frames[k] } }
        struct Cut: @unchecked Sendable { let picture: CGImage }
        let cuts = fourAtATime(results.count) { [frames] i in
            made[i].flatMap { ContactSheet.cut($0.picture, for: tiles[i], frame: frames[i]) }.map(Cut.init)
        }
        return sheets.compactMap { sheet in
            let first = sheet.tiles.lowerBound
            guard let drawn = ContactSheet.draw(Array(tiles[sheet.tiles]), layout: sheet.layout, cut: { cuts[first + $0]?.picture }),
                  let jpeg = jpegBase64(drawn) else { return nil }
            return (jpeg, drawn.width, drawn.height, sheet.tiles.map { results[$0].number })
        }
    }

    /// A picture's own width in pixels, for the most a tile enlarges it (`ContactSheet.enlarged`):
    /// the index's, the way up the picture is shown (the index may hold a photograph's sides as
    /// the camera stored them). The picture as it was made when the index has none and it came
    /// smaller than asked: nothing made it smaller, so that is its size. 0 for a PDF's page,
    /// drawn at any size.
    private static func ownWidth(of hit: SearchHit, made: CGImage?, edge: Int) -> Int {
        guard hit.kind != FileKind.scan.rawValue else { return 0 }
        guard hit.width > 0, hit.height > 0 else {
            guard let made, max(made.width, made.height) < edge else { return 0 }
            return made.width
        }
        guard let made else { return hit.width }
        return made.width >= made.height ? max(hit.width, hit.height) : min(hit.width, hit.height)
    }

    /// A base64 JPEG thumbnail for a media hit, longest edge `inlineImageMaxEdge`. Image hits
    /// are downsampled from the file; scanned-PDF hits render the matching page. nil if the
    /// file is missing or undecodable. Runs off the main actor (this adapter is called from
    /// the connection's detached task).
    private static func thumbnailBase64(for hit: SearchHit) -> String? {
        if hit.kind == FileKind.scan.rawValue {
            return pdfPageThumbnail(path: hit.path, pageIndex: pageIndex(from: hit.locator))
        }
        return imageThumbnail(path: hit.path)
    }

    private static func imageThumbnail(path: String) -> String? {
        image(path: path, maxEdge: inlineImageMaxEdge).flatMap { jpegBase64($0) }
    }

    /// An image file or a Photos asset, its longest edge no more than `maxEdge` (never enlarged).
    /// `tile`: for a tile of the sheet, which is drawn into the sheet's own colour space, so a
    /// screenshot's frame may be fitted the fast way (ScreenHistory.Fit.display).
    private static func image(path: String, maxEdge: Int, tile: Bool = false) -> CGImage? {
        // A Photos asset has no file to open; PhotoKit renders it at the same edge cap. Network
        // access stays off - a served response must not trigger an iCloud download.
        if let ref = PhotoLibrary.Ref(path) {
            return PhotoLibrary.image(ref, maxDimension: maxEdge, allowNetwork: false)
        }
        // A screenshot is a frame of the screen history: the desktop at a pixel a point, as the
        // index holds it, no larger than the cap.
        if let history = ScreenShots.history(holding: path), let shot = history.shot(atPath: path) {
            let side = history.size(of: shot).map { min(maxEdge, max($0.width, $0.height)) } ?? maxEdge
            if let got = history.picture(of: shot, maxDimension: side, fit: tile ? .display : .exact) { return got.image }
        }
        // Nor a file whose content is only in iCloud: opening it downloads it, and a sheet asked for
        // fifty at once.
        guard !FileExtractor.isDataless(path) else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // honor EXIF orientation
            kCGImageSourceThumbnailMaxPixelSize: maxEdge
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Render the matching PDF page with Core Graphics (CGPDFDocument + a CGBitmapContext) rather than
    /// PDFKit/NSImage - CG is thread-safe off the main actor (this runs on the serving queue), and
    /// CGPDFDocument is mmap-backed so it doesn't eagerly parse the whole file.
    private static func pdfPageThumbnail(path: String, pageIndex: Int) -> String? {
        pdfPage(path: path, pageIndex: pageIndex, maxEdge: inlineImageMaxEdge).flatMap { jpegBase64($0) }
    }

    /// A PDF's page as a picture, its longest edge `maxEdge`.
    private static func pdfPage(path: String, pageIndex: Int, maxEdge: Int) -> CGImage? {
        guard !FileExtractor.isDataless(path),   // as `image` does
              let doc = CGPDFDocument(URL(fileURLWithPath: path) as CFURL), doc.numberOfPages > 0,
              let page = doc.page(at: max(1, min(pageIndex + 1, doc.numberOfPages))) else { return nil }  // CGPDF pages are 1-based
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = CGFloat(maxEdge) / max(box.width, box.height)
        let w = max(1, Int(saturating: (box.width * scale).rounded())), h = max(1, Int(saturating: (box.height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))   // PDF pages are transparent; paint a white sheet
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        ctx.drawPDFPage(page)
        return ctx.makeImage()
    }

    private static func jpegBase64(_ cg: CGImage, quality: CGFloat = 0.7) -> String? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }

    /// 0-based page index parsed from a locator like "Page 3" (-> 2); 0 if absent.
    private static func pageIndex(from locator: String) -> Int {
        guard let n = locator.split(whereSeparator: { !$0.isNumber }).first.flatMap({ Int($0) }), n > 0
        else { return 0 }
        return n - 1
    }

    // MARK: - JSON-RPC envelopes

    /// The first argument that does not fit what its schema declares - its type, its range, its
    /// allowed values - as a message naming what would, or nil. Checked once, here, from the
    /// schemas the client was given. Each tool used to clamp on its own: `top_k: 5000` quietly
    /// became 50 and `min_score: 1.5` became 1, and the agent took the clamped answer for the one it
    /// asked for. A JSON null reads as absent, as it always has.
    static func invalidArgument(_ args: [String: Any], _ props: [String: Any]) -> String? {
        for key in args.keys.sorted() {
            guard let spec = props[key] as? [String: Any], let value = args[key], !(value is NSNull) else { continue }
            let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
            switch spec["type"] as? String {
            case "integer", "number":
                guard let n = value as? NSNumber, !isBool, n.doubleValue.isFinite else {
                    return "'\(key)' must be a number"
                }
                let d = n.doubleValue
                if spec["type"] as? String == "integer", d.rounded() != d { return "'\(key)' must be a whole number, got \(n)" }
                let lo = (spec["minimum"] as? NSNumber)?.doubleValue, hi = (spec["maximum"] as? NSNumber)?.doubleValue
                // The number refused is shown as it is, never as an Int first: `"top_k": 1e30` is finite and whole,
                // and saying so was a trap that took the app with it.
                func show(_ x: Double) -> String { Int(exactly: x).map(String.init) ?? String(x) }
                if let lo, let hi, d < lo || d > hi { return "'\(key)' must be between \(show(lo)) and \(show(hi)), got \(show(d))" }
                if let lo, hi == nil, d < lo { return "'\(key)' must be at least \(show(lo)), got \(show(d))" }
                if let hi, lo == nil, d > hi { return "'\(key)' must be at most \(show(hi)), got \(show(d))" }
                // A whole number no Int holds was read as none given (`as? Int`): `"line": 1e30` answered with the
                // file from its first line, where 2147483648 was told it is past the end.
                if spec["type"] as? String == "integer", Int(exactly: d) == nil { return "'\(key)' is out of range, got \(show(d))" }
            case "boolean":
                guard isBool else { return "'\(key)' must be true or false" }
            case "string":
                guard let text = value as? String else { return "'\(key)' must be a string" }
                if let allowed = spec["enum"] as? [String], !allowed.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) {
                    return "'\(key)' must be one of \(allowed.map { "'\($0)'" }.joined(separator: ", ")), got '\(text)'"
                }
            case "array":
                guard let items = value as? [Any] else { return "'\(key)' must be a list" }
                if (spec["items"] as? [String: Any])?["type"] as? String == "string", !items.allSatisfy({ $0 is String }) {
                    return "'\(key)' must be a list of strings"
                }
            default:
                continue
            }
        }
        return nil
    }

    /// The arguments that name files or folders on this Mac, by tool. `get_linked_file`'s path is on
    /// another Mac, and a source's `key` is copied from list_sources.
    static let localPathArguments: [String: Set<String>] = [
        "search": ["folder", "folders", "exclude_folders"], "search_inline": ["paths"], "file_status": ["paths"],
        "tag_image": ["paths"], "read_file": ["path"], "ocr": ["path"], "add_source": ["path"],
    ]

    /// A relative path typed at the command line is in the shell's folder. Read from `/` (the app's
    /// own folder), `omni read_file notes.txt` run beside the file said "/notes.txt is not in
    /// Omni's index" (full test 2026-11-03). Other clients send absolute paths and are not touched.
    static func resolvingRelativePaths(_ args: [String: Any], tool: String, cwd: String) -> [String: Any] {
        guard let keys = localPathArguments[tool], cwd.hasPrefix("/") else { return args }
        func resolve(_ v: String) -> String {
            let t = v.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("/"), !t.hasPrefix("~"), !t.contains("://") else { return v }
            return normalizeStorePath((cwd as NSString).appendingPathComponent(t))
        }
        var out = args
        for k in keys {
            if let one = out[k] as? String { out[k] = resolve(one) }
            else if let many = out[k] as? [Any] { out[k] = many.map { ($0 as? String).map(resolve) ?? $0 } }
        }
        return out
    }

    /// `tools/call`, for either era: the arguments checked against the tool's schema, then the tool.
    /// `body`: the request as it arrived, for `decide`, whose options have an order `params` has lost.
    static func callTool(id: Any, params: [String: Any], _ backend: any ServingBackend,
                         sources: SourcesControl?, onThisMac: Bool = true, body: Data) async -> HTTPResponse {
        guard let name = params["name"] as? String else {
            return HTTPResponse.json(jsonRPCError(id: id, code: -32602, message: "missing tool name"))
        }
        var args = params["arguments"] as? [String: Any] ?? [:]
        // AN ARGUMENT THE TOOL DOES NOT TAKE IS AN ERROR, naming the ones it does. `topK` for
        // `top_k` - the slip every agent makes - used to be ignored without a word, and the call
        // ran with the default instead of what was asked.
        if let schema = tools(withSources: sources != nil).first(where: { $0["name"] as? String == name })?["inputSchema"] as? [String: Any],
           let props = schema["properties"] as? [String: Any] {
            let unknown = args.keys.filter { props[$0] == nil }.sorted()
            if !unknown.isEmpty {
                let known = props.keys.sorted().joined(separator: ", ")
                return toolError(id: id, "\(name) failed: unknown argument\(unknown.count == 1 ? "" : "s") \(unknown.map { "'\($0)'" }.joined(separator: ", ")); \(name) takes: \(known)")
            }
            if let bad = invalidArgument(args, props) { return toolError(id: id, "\(name) failed: \(bad)") }
        }
        // The `omni` command line marks its calls (CLI.md): it gets structuredContent and the
        // diagnostic blocks marked for stderr. Every other client's answer is unchanged, one that
        // came through `omni mcp` on the same socket included: it is an MCP client, History too.
        let cli = (params["_meta"] as? [String: Any])?[cliMetaKey] as? Bool == true
        let surface: ServedSurface = cli ? .cli : .mcp
        if cli, let cwd = (params["_meta"] as? [String: Any])?[CLIProtocol.cwdKey] as? String {
            args = resolvingRelativePaths(args, tool: name, cwd: cwd)
        }
        switch name {
        case "search":        return await callSearch(id: id, args: args, backend: backend, sources: sources, surface: surface, cli: cli)
        case "search_inline", "file_status", "tag_image", "read_file":
            // Blocking tools, so the whole call runs on the served work queue (see ServedWork).
            let call = ReadOnlyRequest(id: id, args: args)
            // file_status says why a file is not indexed from the sources' state: taken first,
            // at most a second old and never waited for, since the queue below runs synchronously.
            let snap: SourcesSnapshot? = name == "file_status" ? await sources?.recentSnapshot() : nil
            return await ServedWork.run {
                switch name {
                case "search_inline": return callSearchInline(id: call.id, args: call.args, backend: backend, surface: surface, cli: cli)
                case "file_status":   return callFileStatus(id: call.id, args: call.args, backend: backend, snap: snap, cli: cli, onThisMac: onThisMac)
                case "read_file":     return callReadFile(id: call.id, args: call.args, backend: backend, cli: cli)
                default:              return callTagImage(id: call.id, args: call.args, backend: backend, cli: cli)
                }
            }
        case "ocr":           return await callOCR(id: id, args: args, cli: cli)
        case "decide":        return await callDecide(id: id, body: body, cli: cli)
        case "get_linked_file":
            guard let fetch = sources?.linkedFetch else { return toolError(id: id, "get_linked_file failed: Omni is still loading") }
            return await callLinkedFile(id: id, args: args, fetch: fetch, cli: cli)
        case "list_sources", "add_source", "pause_source", "remove_source":
            guard let sources else {
                return toolError(id: id, "\(name) failed: indexing control is unavailable (the index is still loading)")
            }
            return await callSources(id: id, tool: name, args: args, sources: sources, cli: cli)
        default:
            return HTTPResponse.json(jsonRPCError(id: id, code: -32602, message: "unknown tool: \(name)"))
        }
    }

    // MARK: - The modern revision (2026-07-28)

    /// Who answers, in each modern result's `_meta`.
    private static func serverInfo(_ appVersion: String) -> [String: Any] {
        ["name": "omni", "title": "Omni - local semantic file search", "version": appVersion]
    }

    /// A request carrying its revision in `_meta`: the revision checked, the HTTP headers that mirror
    /// the body checked against it (Streamable HTTP: a mismatch is refused, so a proxy routing on a
    /// header cannot be made to run something else), then the method.
    static func handleModern(_ req: HTTPRequest, method: String, id: Any, params: [String: Any], isNotification: Bool,
                             version: String, _ backend: any ServingBackend, appVersion: String,
                             sources: SourcesControl?, onThisMac: Bool = true) async -> HTTPResponse {
        guard modernVersions.contains(version) else {
            return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "error": [
                "code": -32022, "message": "unsupported protocol version \(version)",
                "data": ["supported": modernVersions + supportedVersions, "requested": version]]], status: 400)
        }
        func mismatch(_ why: String) -> HTTPResponse {
            HTTPResponse.json(["jsonrpc": "2.0", "id": id, "error": ["code": -32020, "message": why]], status: 400)
        }
        guard req.headers["mcp-protocol-version"] == version else {
            return mismatch("the MCP-Protocol-Version header must be \(version), as the request's _meta says")
        }
        guard req.headers["mcp-method"] == method else {
            return mismatch("the Mcp-Method header must be \(method), as the request's method says")
        }
        if ["tools/call", "prompts/get", "resources/read"].contains(method) {
            let named = (params["name"] as? String) ?? (params["uri"] as? String)
            guard let header = req.headers["mcp-name"], let decoded = Self.headerValue(header), decoded == named else {
                return mismatch("the Mcp-Name header must name the same \(method == "resources/read" ? "resource" : "tool") as the request")
            }
        }
        if isNotification { return HTTPResponse(status: 202, headers: ["Content-Type": "application/json"], body: Data()) }
        let info = serverInfo(appVersion)
        // Every result says it is complete and who answered; the list results say how long they keep.
        func complete(_ value: [String: Any]) -> [String: Any] {
            var v = value
            v["resultType"] = v["resultType"] ?? "complete"
            var meta = v["_meta"] as? [String: Any] ?? [:]
            meta[serverInfoMetaKey] = info
            v["_meta"] = meta
            return v
        }
        // The tool list changes only when the app wires its source tools, once, while it loads.
        let ttl = sources == nil ? 5_000 : 300_000
        switch method {
        case "server/discover":
            return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "result": complete([
                "supportedVersions": modernVersions + supportedVersions,
                "capabilities": ["tools": [:] as [String: Any]],
                "instructions": servedInstructions, "ttlMs": ttl, "cacheScope": "private"])], sortedKeys: true)
        case "tools/list":
            return HTTPResponse.json(["jsonrpc": "2.0", "id": id, "result": complete([
                "tools": tools(withSources: sources != nil), "ttlMs": ttl, "cacheScope": "private"])], sortedKeys: true)
        case "tools/call":
            let r = await callTool(id: id, params: params, backend, sources: sources, onThisMac: onThisMac, body: req.body)
            guard var obj = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any],
                  let value = obj["result"] as? [String: Any] else { return r }
            obj["result"] = complete(value)
            return HTTPResponse.json(obj, status: r.status)
        default:
            // Not in this revision (`ping` and `initialize` belong to the legacy handshake) or not offered.
            return HTTPResponse.json(jsonRPCError(id: id, code: -32601, message: "method not found: \(method)"), status: 404)
        }
    }

    /// A header value as sent, or decoded from the spec's `=?base64?...?=` form (for a value that is
    /// not plain header-safe ASCII); nil when that form does not decode.
    static func headerValue(_ raw: String) -> String? {
        guard raw.hasPrefix("=?base64?"), raw.hasSuffix("?="), raw.count >= 11 else { return raw }
        let b64 = String(raw.dropFirst(9).dropLast(2))
        return Data(base64Encoded: b64).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func result(id: Any, _ value: [String: Any]) -> HTTPResponse {
        HTTPResponse.json(["jsonrpc": "2.0", "id": id, "result": value])
    }

    private static func jsonRPCError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    // MARK: - Managing what Omni indexes
    //
    // These four mirror the sidebar one-for-one (add / pause / resume / remove) and go through the
    // same AppModel methods it does - see SourcesAdapter. They are the only MCP tools that CHANGE
    // anything, which is why each description says plainly what the user will see happen.

    private static func linkedFileDescriptor() -> [String: Any] {
        [
            "name": "get_linked_file",
            "title": "Get a file from a linked Mac",
            "description": "Copy a file from a linked Mac - a path search listed under that Mac's name - to this Mac, and return the local path to read. The copy is read-only; editing it changes nothing on the other Mac.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "mac": ["type": "string", "description": "The linked Mac's name, as search listed it."],
                    "path": ["type": "string", "description": "The file's path on that Mac (or a screenshot's omni:// link), as search listed it."],
                ] as [String: Any],
                "required": ["path", "mac"],   // path first: the command line takes it bare
            ] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false],
        ]
    }

    private static func callLinkedFile(id: Any, args: [String: Any],
                                       fetch: @Sendable (String, String) async -> (path: String?, error: String?),
                                       cli: Bool) async -> HTTPResponse {
        guard let mac = args["mac"] as? String, !mac.isEmpty, let path = args["path"] as? String, !path.isEmpty else {
            return toolError(id: id, "get_linked_file failed: 'mac' and 'path' are required")
        }
        let r = await fetch(mac, path)
        guard let local = r.path else { return toolError(id: id, "get_linked_file failed: \(r.error ?? "unknown error")") }
        return answer(id: id, [["type": "text", "text": local]], cli: cli) { ["mac": mac, "path": path, "local": local] }
    }

    private static func listSourcesDescriptor() -> [String: Any] {
        [
            "name": "list_sources",
            "title": "List what Omni indexes",
            "description": "The folders and Apple Photos sources Omni currently indexes, with how many files each holds, whether it is paused, and live progress while it is being indexed. Also lists the Photos albums that could be added but have not been. Call this before concluding that a file is not on the Mac: search only ever covers what is listed here.",
            "inputSchema": ["type": "object", "properties": [:] as [String: Any]] as [String: Any],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false],
        ]
    }

    private static func addSourceDescriptor() -> [String: Any] {
        [
            "name": "add_source",
            "title": "Index a folder or photo album",
            "description": "Add a folder, or the user's Apple Photos library, to what Omni indexes. Indexing starts right away and the source appears in the app's sidebar. Give EITHER 'path' (an absolute folder path) OR 'album' ('all' for the whole Photos library, or an album id from list_sources) - not both. A folder already covered by an indexed parent is reported as such rather than added twice. The disk root, system folders and the home folder itself are refused: add the folders inside them.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path of a folder to index, e.g. /Users/me/Projects. '~' is expanded."],
                    "album": ["type": "string", "description": "'all' for the whole Apple Photos library, or an album id from list_sources. Requires that the user has granted Omni access to Photos in the app."],
                ] as [String: Any],
            ] as [String: Any],
            "annotations": ["readOnlyHint": false, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false],
        ]
    }

    private static func pauseSourceDescriptor() -> [String: Any] {
        [
            "name": "pause_source",
            "title": "Pause or resume a source",
            "description": "Stop indexing one folder or Photos source without losing what it has already indexed - its files stay searchable, and new or changed files are ignored until it is resumed. Pass paused=false to resume. Use 'key' exactly as list_sources reports it.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "key": ["type": "string", "description": "The source's key from list_sources (a folder path, or 'photos://<id>')."],
                    "paused": ["type": "boolean", "default": true, "description": "true to pause (the default), false to resume."],
                ] as [String: Any],
                "required": ["key"],
            ] as [String: Any],
            "annotations": ["readOnlyHint": false, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false],
        ]
    }

    private static func removeSourceDescriptor() -> [String: Any] {
        [
            "name": "remove_source",
            "title": "Stop indexing a source and drop its results",
            "description": "Remove a folder or Photos source from Omni. Its files stop appearing in search and their index entries are deleted. THE FILES THEMSELVES ARE NOT TOUCHED - nothing is deleted from disk or from the Photos library - but re-adding the source means indexing it again from scratch, which can take a long time. Ask the user before calling this.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "key": ["type": "string", "description": "The source's key from list_sources (a folder path, or 'photos://<id>')."],
                ] as [String: Any],
                "required": ["key"],
            ] as [String: Any],
            "annotations": ["readOnlyHint": false, "destructiveHint": true,
                            "idempotentHint": true, "openWorldHint": false],
        ]
    }

    private static func callSources(id: Any, tool: String, args: [String: Any],
                                    sources: SourcesControl, cli: Bool) async -> HTTPResponse {
        func done(_ m: SourceMutation, _ verb: String) async -> HTTPResponse {
            if let err = m.error { return toolError(id: id, "\(tool) failed: \(err)") }
            let snap = await sources.snapshot()
            return sourcesResult(id: id, snap, headline: m.note ?? "\(verb) \(m.key ?? "")", cli: cli)
        }

        switch tool {
        case "list_sources":
            return sourcesResult(id: id, await sources.snapshot(), headline: nil, cli: cli)

        case "add_source":
            let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let album = (args["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch (path?.isEmpty == false ? path : nil, album?.isEmpty == false ? album : nil) {
            case (let p?, nil): return await done(await sources.addFolder(p), "now indexing")
            case (nil, let a?): return await done(await sources.addAlbum(a), "now indexing")
            case (nil, nil):
                return toolError(id: id, "add_source failed: give 'path' (a folder) or 'album' ('all', or an album id from list_sources)")
            default:
                return toolError(id: id, "add_source failed: give 'path' or 'album', not both")
            }

        case "pause_source":
            guard let key = (args["key"] as? String), !key.isEmpty else {
                return toolError(id: id, "pause_source failed: 'key' is required (from list_sources)")
            }
            let paused = (args["paused"] as? Bool) ?? true
            return await done(await sources.setPaused(key, paused), paused ? "paused" : "resumed")

        case "remove_source":
            guard let key = (args["key"] as? String), !key.isEmpty else {
                return toolError(id: id, "remove_source failed: 'key' is required (from list_sources)")
            }
            return await done(await sources.remove(key), "removed")

        default:
            return toolError(id: id, "unknown tool: \(tool)")
        }
    }

    /// One rendering for all four: the caller's next question after any of them is "so what is
    /// indexed now", and answering it in the same turn saves a round trip.
    private static func sourcesResult(id: Any, _ snap: SourcesSnapshot, headline: String?, cli: Bool) -> HTTPResponse {
        var lines: [String] = []
        if let headline { lines.append(headline) }
        if let waiting = snap.waitingLine { lines.append(waiting) }
        if snap.sources.isEmpty {
            lines.append("Omni is not indexing anything yet.")
        } else {
            for s in snap.sources {
                var state: [String] = ["\(s.indexedFiles.formatted()) indexed"]
                if s.paused { state.append("PAUSED") }
                else if s.queued { state.append("waiting to be indexed") }
                // Progress is kept when a pass stops, and read as "indexing" it said work was going
                // on in a paused index.
                else if s.total > 0, s.done < s.total {
                    state.append("\(s.indexing ? "indexing" : "stopped at") \(s.done.formatted())/\(s.total.formatted())")
                }
                lines.append("- [\(s.kind)] \(s.name)  \(s.key)  (\(state.joined(separator: ", ")))")
            }
        }
        if !snap.albums.isEmpty {
            lines.append("Photo albums that can be added: " +
                         snap.albums.map { "\($0.title) (id \($0.id), \($0.count))" }.joined(separator: "; "))
        } else if !snap.photosAuthorized {
            lines.append("Omni has no access to the Apple Photos library; the user grants it in the app.")
        }

        return answer(id: id, [["type": "text", "text": lines.joined(separator: "\n")]], cli: cli) {
            var body = SourcesAdapter.snapshotBody(snap)
            if let headline { body["done"] = headline }
            return body
        }
    }

    // MARK: - Freshness

    /// One line when the index has nothing to search, or nil. Prepended to every search response,
    /// so it has to earn its tokens. There is deliberately no "still indexing" line: the index is
    /// updated continuously (the watcher, the launch pass, tag refinement), so "indexing" is true
    /// most of the time and said nothing about whether this answer was complete - agents read it
    /// as a reason to distrust good results. Per-file freshness is on each hit and in file_status.
    ///
    /// The one exception: indexing HELD (paused, or a stand-down) with changes queued behind it. Then
    /// recent files are missing from every answer and nothing else would say so - an agent asked
    /// for a file written a minute ago reported that it was not on the Mac.
    private static func indexStateLine(_ snap: SourcesSnapshot?) -> String? {
        guard let snap else { return nil }
        if snap.sources.isEmpty {
            return "index: empty - no folders or photo sources are indexed yet (see list_sources / add_source)."
        }
        guard snap.paused || snap.heldBy != nil, snap.waitingChanges > 0, let line = snap.waitingLine else { return nil }
        return "index: " + line
    }

    // MARK: - Answers for the command line

    static let cliMetaKey = CLIProtocol.cliKey
    static let stderrMetaKey = CLIProtocol.stderrKey
    private static let diagnosticMark = "omni.diagnostic"
    /// On an image block: the file it is a picture of. The command line saves the picture and
    /// says which file each one is; any other client gets the block without it.
    private static let pictureMark = "omni.picture"

    /// A text block that is ABOUT the answer - nothing found, an empty index, a cap, a page range -
    /// rather than part of it. An MCP client reads it like any other block; the command line sends
    /// it to stderr, so stdout stays data a pipe can use.
    private static func diagnostic(_ text: String) -> [String: Any] {
        ["type": "text", "text": text, diagnosticMark: true]
    }

    /// A tool's successful answer. For the command line only: `structured` becomes
    /// structuredContent (the same shapes REST answers with) and diagnostic blocks are marked
    /// for stderr. Any other client gets exactly the content blocks, as before.
    private static func answer(id: Any, _ content: [[String: Any]], cli: Bool,
                               structured: () -> [String: Any]) -> HTTPResponse {
        let blocks = content.map { block -> [String: Any] in
            var b = block
            if b.removeValue(forKey: diagnosticMark) != nil, cli { b["_meta"] = [stderrMetaKey: true] }
            if let of = b.removeValue(forKey: pictureMark), cli { b["_meta"] = [CLIProtocol.pictureKey: of] }
            return b
        }
        var value: [String: Any] = ["content": blocks, "isError": false]
        if cli { value["structuredContent"] = structured() }
        return result(id: id, value)
    }

    private static func toolError(id: Any, _ message: String) -> HTTPResponse {
        result(id: id, ["content": [["type": "text", "text": message]], "isError": true])
    }

}
