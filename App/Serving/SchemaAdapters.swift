import Foundation
import ImageIO
import OmniKit
import UniformTypeIdentifiers

// All adapters are stateless enums. They parse JSON via JSONSerialization, call the
// backend, and emit a provider-shaped JSON response. The engine emits fixed 1024-d
// L2-normalized float vectors; adapters never truncate, requantize, or fabricate vectors.
// Only the usage/billed-units token counts are an acknowledged whitespace heuristic.

// MARK: - Shared helpers

private enum JSONBody {
    /// Parse the request body into a JSON object dictionary, or nil if invalid.
    static func object(_ req: HTTPRequest) -> [String: Any]? {
        guard !req.body.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: req.body),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }
}

/// Whitespace token estimate for usage fields only. Never touches vectors.
private func tokenEstimate(_ texts: [String]) -> Int {
    texts.reduce(0) { acc, t in
        acc + max(1, t.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count)
    }
}

/// Little-endian Float32 bytes, base64-encoded (OpenAI/Jina base64 encoding_format).
private func base64Encode(_ vec: [Float]) -> String {
    var data = Data(capacity: vec.count * 4)
    for f in vec {
        var le = f.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
    return data.base64EncodedString()
}

private func badRequest(_ message: String, type: String = "invalid_request_error") -> HTTPResponse {
    HTTPResponse.json(["error": ["message": message, "type": type]], status: 400)
}

/// IANA MIME type inferred from the path extension (e.g. "image/jpeg"); nil if unknown.
/// Shared by the search/status adapters and MCP so every surface labels files identically.
func mimeType(forPath path: String) -> String? {
    let ext = (path as NSString).pathExtension
    guard !ext.isEmpty else { return nil }
    return UTType(filenameExtension: ext)?.preferredMIMEType
}

/// Lexical-only cleanup to the store's path identity (the crawler's verbatim absolute paths):
/// tilde expansion, duplicate/trailing slashes removed, "." and ".." collapsed - WITHOUT
/// consulting the filesystem. NSString.standardizingPath is deliberately NOT used: it rewrites
/// "/private/tmp/..." to "/tmp/..." (a symlink-derived transform), while the store keys
/// /private-form paths verbatim (AppModel.canonicalizeRoots converts /tmp-style roots INTO
/// /private form), so a stored path fed back in would stop matching. The index never resolves
/// symlinks, so neither does this.
///
/// A "<scheme>://" path (a Photos asset or source, photos://...) is not a filesystem path and is
/// returned as given: split on "/" it came back as "/photos:/all", which matched nothing. A
/// screenshot's link (omni://screenshots/...) is read back to the path the index holds for it, and
/// is returned as given when no shot is at that moment.
func normalizeStorePath(_ raw: String) -> String {
    if ScreenShots.isLink(raw) { return ScreenShots.path(forLink: raw) ?? raw }
    if isSchemePath(raw) { return raw }
    let expanded = (raw as NSString).expandingTildeInPath
    var parts: [String] = []
    for comp in expanded.split(separator: "/") {
        if comp == "." { continue }
        if comp == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
        parts.append(String(comp))
    }
    return "/" + parts.joined(separator: "/")
}

/// "photos://...", "omni://screenshots/...": a name with a scheme, not a file's path.
func isSchemePath(_ raw: String) -> Bool {
    guard let r = raw.range(of: "://") else { return false }
    return !raw[..<r.lowerBound].isEmpty && raw[..<r.lowerBound].allSatisfy { $0.isLetter }
}

/// `~` expanded, and a name with a scheme left as it is: NSString's expansion reads
/// "omni://screenshots/x" as a path and collapses it to "omni:/screenshots/x".
func expandedPath(_ raw: String) -> String {
    isSchemePath(raw) ? raw : (raw as NSString).expandingTildeInPath
}

// MARK: - Query or document

/// Omni embeds a text one of two ways: as a QUERY (what a searcher types) or as a DOCUMENT (what
/// gets searched). The two are not interchangeable - a query embedded as a document scores
/// noticeably worse against an index of documents - so every schema's role field is honoured, and
/// a value that names neither role is refused rather than silently embedded as a document.
enum EmbedRole {
    /// Jina `task`, or the `input_type` of Voyage and NVIDIA-style OpenAI servers. nil when neither
    /// is present, which means document: the OpenAI schema has no role field and embeds content.
    struct Invalid: Error { let message: String }

    static func parse(task: Any?, inputType: Any?) -> Result<Bool, Invalid> {
        for raw in [task, inputType] {
            guard let value = raw as? String, !value.isEmpty else { continue }
            let v = value.lowercased()
            if v == "query" || v == "search_query" || v.hasSuffix(".query") { return .success(true) }
            if ["document", "passage", "search_document", "text-matching", "classification",
                "clustering", "separation"].contains(v) || v.hasSuffix(".passage") || v.hasSuffix(".document") {
                return .success(false)
            }
            return .failure(Invalid(message: "unknown role '\(value)': use task 'retrieval.query' or 'retrieval.passage' (Jina), or input_type 'query' or 'document'"))
        }
        return .success(false)
    }
}

/// Embed a batch whose items carry their own roles, keeping input order. Queries and documents go
/// to the engine as two batches, because the role is per call there.
private func embedMixed(_ texts: [String], queries: [Bool], _ backend: any ServingBackend) -> [[Float]] {
    let q = texts.indices.filter { queries[$0] }
    let d = texts.indices.filter { !queries[$0] }
    let qv = backend.embedBatch(q.map { texts[$0] }, query: true)
    let dv = backend.embedBatch(d.map { texts[$0] }, query: false)
    var out = [[Float]](repeating: [], count: texts.count)
    for (k, i) in q.enumerated() where k < qv.count { out[i] = qv[k] }
    for (k, i) in d.enumerated() where k < dv.count { out[i] = dv[k] }
    return out
}

// MARK: - OpenAI + Jina (one OpenAI-shaped emitter)

/// One request must not occupy the engine for minutes: cap the batch like hosted APIs do
/// (Jina caps at 2048 inputs). Callers get an explicit 400, not a silent truncation.
let servingMaxInputs = 2048

enum OpenAIJinaAdapter {
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return badRequest("invalid JSON body") }

        // Any `model` is taken (OpenAI clients send their own default), but the answer names the
        // model that embedded: echoing "nope" back labelled Omni's vectors as some other model's.
        let model = backend.modelName
        guard let texts = flattenInput(body["input"]) else {
            // Silently dropping unrecognized items (token-id arrays, numbers, nulls) would return
            // fewer `data` entries than inputs with shifted indexes - corrupt for the caller.
            return badRequest("unsupported 'input' element: expected a string or {\"text\": ...}")
        }
        if texts.isEmpty { return badRequest("'input' is required") }
        if texts.count > servingMaxInputs { return badRequest("'input' exceeds \(servingMaxInputs) items") }

        // The model serves exactly one dimension; a client asking for another (OpenAI `dimensions`)
        // must hear "no" here, not discover a mismatch downstream in its vector store.
        if let want = body["dimensions"] as? Int, want != backend.dim {
            return badRequest("'dimensions' must equal \(backend.dim) for \(backend.modelName)")
        }

        let asQuery: Bool
        switch EmbedRole.parse(task: body["task"], inputType: body["input_type"]) {
        case .success(let q): asQuery = q
        case .failure(let e): return badRequest(e.message)
        }

        // base64 if either OpenAI's encoding_format or Jina's embedding_type asks for it.
        let wantsBase64 = matchesBase64(body["encoding_format"]) || matchesBase64(body["embedding_type"])

        let vectors = backend.embedBatch(texts, query: asQuery)

        var data: [[String: Any]] = []
        data.reserveCapacity(vectors.count)
        for (i, vec) in vectors.enumerated() {
            let embedding: Any = wantsBase64 ? base64Encode(vec) : vec
            data.append([
                "object": "embedding",
                "index": i,
                "embedding": embedding
            ])
        }

        let tokens = tokenEstimate(texts)
        let payload: [String: Any] = [
            "object": "list",
            "data": data,
            "model": model,
            "usage": ["prompt_tokens": tokens, "total_tokens": tokens]
        ]
        return HTTPResponse.json(payload)
    }

    /// Accepts String, [String], [{"text": ...}], or a mix; flattens to [String].
    /// Returns nil if the array contains an unrecognized element (the caller responds 400) so the
    /// response `data` always has one entry per input, indexes aligned.
    private static func flattenInput(_ raw: Any?) -> [String]? {
        if let s = raw as? String { return [s] }
        if let arr = raw as? [Any] {
            var out: [String] = []
            for item in arr {
                if let s = item as? String {
                    out.append(s)
                } else if let obj = item as? [String: Any], let t = obj["text"] as? String {
                    out.append(t)
                } else {
                    return nil
                }
            }
            return out
        }
        return []
    }

    private static func matchesBase64(_ raw: Any?) -> Bool {
        if let s = raw as? String { return s.lowercased() == "base64" }
        if let arr = raw as? [String] { return arr.contains { $0.lowercased() == "base64" } }
        return false
    }
}

// MARK: - Cohere (v1 + v2)

enum CohereAdapter {
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend, v2: Bool) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return cohereError("invalid JSON body") }

        guard let texts = parseTexts(body) else {
            return cohereError("'texts' must be an array of strings, and every 'inputs' item must carry text")
        }
        if texts.count > servingMaxInputs { return cohereError("'texts' exceeds \(servingMaxInputs) items") }
        if texts.isEmpty { return cohereError("'texts' is required") }

        let inputType = (body["input_type"] as? String)?.lowercased()
        if v2, inputType == nil {
            return cohereError("input_type is required")
        }
        // Cohere's four text roles; `image` is refused because this endpoint embeds text only.
        if let t = inputType, !["search_query", "search_document", "classification", "clustering"].contains(t) {
            return cohereError("unsupported input_type '\(t)': use search_query or search_document")
        }
        let asQuery = inputType == "search_query"

        let requestedTypes = (body["embedding_types"] as? [String])?.map { $0.lowercased() } ?? []
        // We only produce float vectors. Quantized types are never fabricated.
        if let bad = requestedTypes.first(where: { $0 != "float" }) {
            return cohereError("unsupported embedding_type: \(bad)")
        }

        let vectors = backend.embedBatch(texts, query: asQuery)
        let floatRows: [[Float]] = vectors

        // v2 always emits the object form; v1 emits bare list unless embedding_types given.
        let embeddings: Any
        if v2 || !requestedTypes.isEmpty {
            embeddings = ["float": floatRows]
        } else {
            embeddings = floatRows
        }

        let tokens = tokenEstimate(texts)
        let payload: [String: Any] = [
            "id": UUID().uuidString,
            // The Cohere SDK tells its two embed response types apart by this field.
            "response_type": v2 || !requestedTypes.isEmpty ? "embeddings_by_type" : "embeddings_floats",
            "embeddings": embeddings,
            "texts": texts,
            "meta": [
                "api_version": ["version": v2 ? "2" : "1"],
                "billed_units": ["input_tokens": tokens]
            ]
        ]
        return HTTPResponse.json(payload)
    }

    /// texts from "texts", or inputs[].text (v4 multimodal item form, text parts only). nil when an
    /// item is not text: dropping it would shift every later embedding onto the wrong input.
    private static func parseTexts(_ body: [String: Any]) -> [String]? {
        if let raw = body["texts"] { return raw as? [String] }
        if let inputs = body["inputs"] as? [Any] {
            var out: [String] = []
            for item in inputs {
                guard let obj = item as? [String: Any], let t = obj["text"] as? String else { return nil }
                out.append(t)
            }
            return out
        }
        return []
    }

    private static func cohereError(_ message: String) -> HTTPResponse {
        HTTPResponse.json(["message": message], status: 400)
    }
}

// MARK: - Gemini (embedContent + batchEmbedContents)

enum GeminiAdapter {
    private static let queryTaskTypes: Set<String> = [
        "RETRIEVAL_QUERY", "QUESTION_ANSWERING", "CODE_RETRIEVAL_QUERY"
    ]

    static func handle(_ req: HTTPRequest, model: String, _ backend: any ServingBackend, batch: Bool) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return geminiError("invalid JSON body") }

        if batch {
            guard let requests = body["requests"] as? [Any] else {
                return geminiError("'requests' is required")
            }
            if requests.count > servingMaxInputs { return geminiError("'requests' exceeds \(servingMaxInputs) items") }
            // Each request carries its OWN taskType. A batch mixing queries and documents used to
            // embed every row as a query if any one of them was.
            var texts: [String] = []
            var queries: [Bool] = []
            for (i, item) in requests.enumerated() {
                guard let obj = item as? [String: Any] else {
                    return geminiError("requests[\(i)] is not an object")
                }
                let text = partsText(obj["content"])
                if text.isEmpty { return geminiError("requests[\(i)].content has no text part") }
                texts.append(text)
                queries.append((obj["taskType"] as? String).map { queryTaskTypes.contains($0) } ?? false)
                if let dimErr = checkDimension(obj["outputDimensionality"], backend) { return dimErr }
            }
            if texts.isEmpty { return geminiError("no content to embed") }

            let vectors = embedMixed(texts, queries: queries, backend)
            let embeddings = vectors.map { ["values": $0] }
            return HTTPResponse.json(["embeddings": embeddings])
        } else {
            if let dimErr = checkDimension(body["outputDimensionality"], backend) { return dimErr }
            let text = partsText(body["content"])
            if text.isEmpty { return geminiError("'content' has no text part") }
            let tt = body["taskType"] as? String
            let asQuery = tt.map { queryTaskTypes.contains($0) } ?? false
            let vectors = backend.embedBatch([text], query: asQuery)
            let values = vectors.first ?? []
            return HTTPResponse.json(["embedding": ["values": values]])
        }
    }

    /// Join all parts[].text in a content object.
    private static func partsText(_ raw: Any?) -> String {
        guard let content = raw as? [String: Any], let parts = content["parts"] as? [Any] else { return "" }
        var pieces: [String] = []
        for p in parts {
            if let obj = p as? [String: Any], let t = obj["text"] as? String { pieces.append(t) }
        }
        return pieces.joined(separator: " ")
    }

    /// outputDimensionality is accepted only if it equals the engine dimension; the engine
    /// emits fixed-width vectors and never truncates.
    private static func checkDimension(_ raw: Any?, _ backend: any ServingBackend) -> HTTPResponse? {
        guard let n = raw as? Int else { return nil }
        if n != backend.dim {
            return geminiError("outputDimensionality must equal \(backend.dim)")
        }
        return nil
    }

    private static func geminiError(_ message: String) -> HTTPResponse {
        HTTPResponse.json([
            "error": ["code": 400, "message": message, "status": "INVALID_ARGUMENT"]
        ], status: 400)
    }
}

// MARK: - Custom search

enum SearchAdapter {
    /// The furthest `offset` /v1/search takes (its schema's maximum).
    static let maxOffset = 200

    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return badRequest("invalid JSON body") }
        // ITS OWN FIELDS BY THE TOOL'S CHECK (`ownSchema`): a type or a range that does not fit is
        // refused, naming what would. Read one by one with `as?`, {"top_k": "3"} answered with
        // twenty results and {"group_duplicates": "false"} grouped, and nothing said so.
        if let bad = MCPAdapter.invalidArgument(body, ownSchema) { return badRequest(bad) }
        let query = (body["query"] as? String) ?? ""
        let topK = (body["top_k"] as? Int) ?? 20

        // A field this endpoint does not take is refused, not ignored: {"ext": "pdf"} beside the
        // query returned .h and .py files, and nothing said the filter was dropped.
        let unknown = body.keys.filter { !Self.fields.contains($0) && !SearchArgs.keys.contains($0) }.sorted()
        guard unknown.isEmpty else {
            return badRequest("unknown field\(unknown.count == 1 ? "" : "s") \(unknown.map { "'\($0)'" }.joined(separator: ", ")); "
                              + "/v1/search takes \((Self.fields.subtracting(["filters"]).sorted() + SearchArgs.keys.sorted()).joined(separator: ", "))")
        }
        // Read by the same code as the MCP tool (SearchArgs): kinds are checked, folders
        // normalized, `ext` cleaned, and a date may be epoch seconds or ISO 8601. Flat, as the
        // tool takes them, or in a `filters` object (the earlier form), not both.
        let flat = body.filter { SearchArgs.keys.contains($0.key) }
        var filter = SearchFilter()
        if let raw = body["filters"] {
            guard let filters = raw as? [String: Any] else { return badRequest("'filters' must be an object") }
            guard flat.isEmpty else { return badRequest("give the filters at the top level or in 'filters', not both") }
            let (parsed, err) = SearchArgs.filter(filters)
            if let err { return badRequest(err) }
            filter = parsed
        } else if !flat.isEmpty {
            let (parsed, err) = SearchArgs.filter(flat)
            if let err { return badRequest(err) }
            filter = parsed
        }

        // No query, a time range: the files last modified in it, newest first, as the MCP tool
        // lists them.
        let listing = query.isEmpty
        if listing, filter.since == nil, filter.until == nil {
            return badRequest("'query' is required, unless 'modified_after' or 'modified_before' gives a time range to list")
        }

        // Duplicate collapsing, on by default: copies of one file waste an agent's top-k and its
        // context exactly as they waste a human's screen. Pass "group_duplicates": false for the
        // flat, pre-grouping list. When on, the search over-fetches so collapsing cannot leave the
        // caller with fewer distinct files than it asked for.
        let group = (body["group_duplicates"] as? Bool) ?? true
        // `offset` and `sort` as the MCP tool takes them: a page of the same ranking, and newest
        // first among the top matches.
        let offset = (body["offset"] as? Int) ?? 0
        let sort = (body["sort"] as? String)?.lowercased() ?? "relevance"
        // The MCP tool's pool: at least `summaryPool` deep whatever the page, so a page is a slice
        // of one ranking. Cut to top_k + offset, a small top_k fetched fewer name matches
        // (fuseLexical) and tied copies reordered from page to page. A date sort's is fixed.
        let deep = MCPAdapter.poolDepth(topK: topK, offset: offset, byDate: sort == "date" && !listing, cap: 400)
        // The pictures among the results on sheets, as the MCP tool draws them (MCPAdapter.sheets).
        // ONLY WHEN ASKED FOR here: this answer is JSON a program reads, or an agent's curl prints
        // into its own context, and a megabyte of base64 nobody asked for is a picture to neither.
        let pictures = (body["include_images"] as? Bool) ?? false
        if listing {
            let pool = backend.groupedResults(backend.list(filter: filter, topK: deep), enabled: false, limit: deep)
            let groups = offset < pool.count ? Array(pool[offset ..< min(pool.count, offset + topK)]) : []
            let screen = ScreenHints.moments(groups.map(\.representative))
            // `more`: there is a next page (`ranked` is the pool's depth, not how many there are).
            var out: [String: Any] = ["results": rows(groups, backend: backend, scored: false, screen: screen),
                                      "grouped": false, "offset": offset, "ranked": pool.count,
                                      "more": MCPAdapter.more(offset: offset, shown: groups.count, ranked: pool.count, deeper: pool.count >= deep, maxOffset: maxOffset)]
            if pictures, let made = sheets(groups.map(\.representative), offset: offset, screen: screen) { out["sheets"] = made }
            return HTTPResponse.json(out)
        }
        let fetch = group ? min(deep * 3, 600) : deep
        let (hits, vector) = backend.searchReturningVector(query, topK: fetch, filter: filter, surface: .rest)
        var pool = backend.groupedResults(hits, enabled: group, limit: deep)
        if sort == "date" { pool.sort { $0.representative.modified > $1.representative.modified } }
        let groups = offset < pool.count ? Array(pool[offset ..< min(pool.count, offset + topK)]) : []
        // Weaker matches judged over the pool, as the tool's text marks them: over the page, a
        // second page's rows were weak or not against that page's own best.
        let poolWeak = VectorStore.weakFold(pool.map(\.representative))
        let weaker = groups.indices.map { offset + $0 < poolWeak.count ? poolWeak[offset + $0] : false }
        let deeper = sort != "date" && (pool.count >= deep || hits.count >= fetch)
        // `max_snippet`, as the MCP tool takes it: each text result's snippet becomes the part of
        // its chunk that matches, up to that many characters. Absent, the stored snippet as before.
        var passages: [Passage?] = []
        if let width = body["max_snippet"] as? Int, width > 0 {
            passages = textPassages(groups.map(\.representative), query: query, vector: vector, width: min(width, 2000), backend: backend)
        }
        let screen = ScreenHints.moments(groups.map(\.representative))
        var out: [String: Any] = ["query": query, "results": rows(groups, backend: backend, passages: passages, screen: screen, weaker: weaker),
                                  "grouped": group, "offset": offset, "ranked": pool.count,
                                  "more": MCPAdapter.more(offset: offset, shown: groups.count, ranked: pool.count, deeper: deeper, maxOffset: maxOffset)]
        if pictures, let made = sheets(groups.map(\.representative), offset: offset, screen: screen) { out["sheets"] = made }
        return HTTPResponse.json(out)
    }

    /// `sheets`, with `include_images`: the pictures among a page's results as JPEGs of them all,
    /// one while a sheet holds them and more when not, each tile numbered by its result's place
    /// (`results`: the places on that sheet, counted from 1 across pages). Two pictures at
    /// least; one alone has its path. (`sheet`, one object, in 0.20.8: a page of fifty did not
    /// fit one.)
    private static func sheets(_ reps: [SearchHit], offset: Int, screen: [String: ScreenHints.Moment]) -> [[String: Any]]? {
        let on = ContactSheet.plan(reps, wanted: true).onSheet
        guard !on.isEmpty else { return nil }
        let made = MCPAdapter.sheets(of: on.map { (offset + $0 + 1, reps[$0], reps[$0].locator) }, screen: screen)
        guard !made.isEmpty else { return nil }
        return made.map { ["mime_type": "image/jpeg", "data": $0.jpeg, "width": $0.width, "height": $0.height, "results": $0.numbers] }
    }

    /// This endpoint's own fields; the filters are SearchArgs.keys.
    static let fields: Set<String> = ["query", "top_k", "offset", "sort", "group_duplicates", "max_snippet", "filters", "include_images"]

    /// Those fields as the `search` tool's schema declares them, for the tool's own check, with the
    /// two ranges that are wider here. REFUSED, NOT CLAMPED: a caller that asked for 5000 and got
    /// 200 read 200 as all there were, and offset 500 answered as offset 200. The filters are read
    /// by SearchArgs, which takes a date as epoch seconds too and says so itself.
    nonisolated(unsafe) private static let ownSchema: [String: Any] = {   // immutable
        let tool = MCPAdapter.tools(withSources: false).first { $0["name"] as? String == "search" }
        let all = (tool?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        var props = all.filter { fields.contains($0.key) }
        props["top_k"] = ["type": "integer", "minimum": 1, "maximum": 200]
        props["offset"] = ["type": "integer", "minimum": 0, "maximum": maxOffset]
        return props
    }()

    /// Each text hit's matching passage (ServingBackend.passages), nil for the rest. Shared with
    /// the MCP search tool.
    static func textPassages(_ reps: [SearchHit], query: String, vector: [Float]?, width: Int, backend: any ServingBackend) -> [Passage?] {
        var out = [Passage?](repeating: nil, count: reps.count)
        guard width > 0 else { return out }
        // A DOCUMENT THAT WON BY A PAGE'S PICTURE (a slide, a Numbers sheet: kind scan) showed the
        // picture's tags: "clubs, roster, tablename, referees, names" for the sheet that holds the
        // rating asked for. It shows that page's words, as a picture with text does below: the best
        // of the file's other rows at the same page, through the same passage step, and that row's
        // stored opening where the step leaves it (its budget, a drawing put off). A page with no
        // words keeps the tags.
        var ask: [(i: Int, hit: (path: String, chunk: Int, locator: String), opening: String?)] = []
        for i in reps.indices where reps[i].fileKind == FileKind.text.rawValue {
            if reps[i].kind == FileKind.text.rawValue {
                ask.append((i, (reps[i].path, reps[i].chunkIndex, reps[i].locator), nil))
            } else if let vector, let words = backend.textChunk(of: reps[i].path, vector: vector, besides: reps[i].chunkIndex,
                                                               at: reps[i].locator, among: 32) {
                ask.append((i, (reps[i].path, words.chunkIndex, words.locator), words.snippet))
            }
        }
        if !ask.isEmpty {
            // The words beside a page's picture are that page's.
            let found = backend.passages(for: ask.map(\.hit), query: query, vector: vector, width: width, waits: false,
                                         pinned: Set(ask.indices.filter { ask[$0].opening != nil }))
            for (j, a) in ask.enumerated() {
                out[a.i] = found[j] ?? a.opening.map { Passage(text: String($0.prefix(width)), opensChunk: true) }
            }
        }
        // A PICTURE THAT WON BY ITS PICTURE showed its tags ("instagram, tweeted, nueva"), which say
        // nothing of why it matched. A picture with text (a screenshot) shows its text chunk that
        // best fits the query instead; one with none keeps its tags.
        if let vector {
            for i in reps.indices where reps[i].fileKind == FileKind.image.rawValue && reps[i].kind == FileKind.image.rawValue {
                guard let c = backend.textChunk(of: reps[i].path, vector: vector, besides: reps[i].chunkIndex, at: "Text", among: 6) else { continue }
                out[i] = Passage(text: String(c.snippet.prefix(width)), opensChunk: true, locator: c.locator.isEmpty ? nil : c.locator)
            }
        }
        return out
    }

    /// The JSON row for each result - REST's `results`, and the MCP search tool's
    /// structuredContent for the `omni` command line, so `omni search --json` and /v1/search
    /// answer in the same shape.
    ///
    /// `scored` false for a listing, which ranks nothing: its rows carry no score. `screen` is the
    /// moment of each row that is a screenshot Omni took, when the caller already has it.
    ///
    /// `weaker`: each row's fold as the caller judged it over its whole pool; not given, over these rows.
    static func rows(_ groups: [ResultGroup], backend: any ServingBackend, passages: [Passage?] = [],
                     scored: Bool = true, screen: [String: ScreenHints.Moment]? = nil, weaker given: [Bool]? = nil) -> [[String: Any]] {
        // Lockstep rule as duplicateChunks: only trust a key whose modified matches the hit's.
        let contentKeys = backend.contentKeys(paths: groups.map { $0.representative.path })
        // Present only on a weaker match (VectorStore.weakFold), so a strong row is unchanged.
        let weaker = !scored ? groups.map { _ in false }
            : given?.count == groups.count ? given! : VectorStore.weakFold(groups.map(\.representative))
        let screen = screen ?? ScreenHints.moments(groups.map(\.representative))
        return groups.enumerated().map { i, g in
            let hit = g.representative
            let passage = i < passages.count ? passages[i] : nil
            var row: [String: Any] = [
                "path": screen[hit.path]?.link ?? hit.path,
                "score": Double(max(0, min(1, hit.score))),
                "snippet": passage?.text ?? hit.snippet,
                "kind": hit.fileKind,
                "modified": hit.modified,
                // Best-matching chunk's position inside the file ("Page 3", "Line 1240"); "" if n/a.
                // A PDF's is the page its passage starts on.
                "locator": passage?.locator ?? hit.locator,
                // Total indexed chunks (pages/passages) in this file.
                "chunk_count": hit.chunkCount
            ]
            // Media metadata recorded at index time, so downstream agents can weigh image
            // resolution or clip length without opening the file. All of it is already resident
            // in the hit (or fetched with the snippet for the winners only) - zero extra cost.
            // 0 = unknown/not applicable (e.g. rows indexed before these columns existed): omitted.
            if hit.width > 0 { row["width"] = hit.width }
            if hit.height > 0 { row["height"] = hit.height }
            if hit.duration > 0 { row["duration"] = hit.duration }
            if hit.size > 0 { row["bytes"] = hit.size }
            // A screenshot is no HEIC file: read_file hands it over as a JPEG.
            if let mime = screen[hit.path] != nil ? "image/jpeg" : mimeType(forPath: hit.path) { row["mime_type"] = mime }
            if let ck = contentKeys[hit.path], ck.modified == hit.modified { row["content_key"] = ck.key }
            if weaker[i] { row["weaker"] = true }
            if !scored { row.removeValue(forKey: "score") }
            // A screenshot Omni took: when, what was in front, and the stretch of work around it
            // with the range that lists the files changed in it.
            if let moment = screen[hit.path] { row["screenshot"] = ScreenHints.row(moment) }
            // What this row stands for. Present only on a stack, so a flat result set is byte-for-byte
            // what it was before grouping existed. "exact" = byte-identical (same content key AND
            // size); "near" = same kind and extension, sizes within 10%, cosine >= 0.98.
            if g.isStack {
                row["duplicate_count"] = g.count
                row["duplicates"] = g.members.dropFirst().map(\.path)
                row["duplicate_kind"] = g.reason == .exact ? "exact" : "near"
            }
            return row
        }
    }
}

// MARK: - File index status

/// POST /v1/files/status: for each given absolute file path, whether Omni's index currently
/// covers it and how fresh that coverage is. `up_to_date` uses the indexer's own change-detection
/// signature - on-disk (mtime, size) equal to the stored (modified, size) - read with the exact
/// resourceValues expressions the crawler uses, so the answer always agrees with what a reconcile
/// pass would do. Read-only, index-backed metadata lookups: nothing is embedded, the GPU is never
/// touched, and indexing/search speed is unaffected.
enum FileStatusAdapter {
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return badRequest("invalid JSON body") }
        // "paths": [...] is the canonical form; a single "path" string is accepted for convenience.
        // A present-but-mistyped "paths" gets its own message, not the generic "is required".
        var paths: [String]
        if let raw = body["paths"] {
            guard let arr = raw as? [String] else {
                return badRequest("'paths' must be an array of strings")
            }
            paths = arr
        } else if let one = body["path"] as? String {
            paths = [one]
        } else {
            paths = []
        }
        paths = paths.filter { !$0.isEmpty }
        if paths.isEmpty { return badRequest("'paths' (array of absolute file paths) is required") }
        if paths.count > servingMaxInputs { return badRequest("'paths' exceeds \(servingMaxInputs) items") }
        if let err = FileStatusAdapter.relativePath(paths) { return badRequest(err) }

        return HTTPResponse.json(["files": rows(for: paths, backend: backend)])
    }

    /// Why these paths cannot be looked up, or nil: a relative one has no folder to be in, and
    /// read as rooted ("docs/CLI.md" as "/docs/CLI.md") it came back "not indexed".
    static func relativePath(_ paths: [String]) -> String? {
        guard let p = paths.first(where: {
            let t = expandedPath($0.trimmingCharacters(in: .whitespaces))
            return !t.hasPrefix("/") && !t.contains("://")
        }) else { return nil }
        return "'paths' takes absolute paths (got \"\(p)\")"
    }

    /// One status row per input path, input order preserved. Shared with the MCP file_status tool.
    static func rows(for paths: [String], backend: any ServingBackend) -> [[String: Any]] {
        let normalized = paths.map(normalize)
        let status = backend.fileStatus(paths: normalized)

        return normalized.map { p in
            guard let st = status[p] else {
                // Not indexed: report only that, with NO disk probe. Stat-ing arbitrary paths
                // would let any (LAN-token) caller test the existence of files far outside the
                // indexed roots; this endpoint reports index coverage, nothing more.
                return ["path": ScreenShots.served(p), "indexed": false]
            }
            // Freshness: same attribute source as the crawler (FileCrawler.swift) -
            // contentModificationDate + fileSize via resourceValues - so double-for-double
            // equality against the stored signature mirrors the indexer's own change
            // detection ("prev.modified == mtime, prev.size == size").
            //
            // A Photos asset has no file to stat, and the same two numbers come from PhotoKit
            // instead - the indexer compares exactly these (asset modification date, pixel count),
            // so "up to date" means here what it means there. Reporting exists:false for one, as a
            // failed stat would, is simply wrong: the photo is right where the index says it is.
            let exists: Bool, diskMtime: Double, diskSize: Int
            if let ref = PhotoLibrary.Ref(p) {
                let info = PhotoLibrary.assetSignature(ref)
                exists = info != nil
                diskMtime = info?.modified ?? 0
                diskSize = info?.size ?? 0
            } else if ScreenShots.isShotPath(p) {
                // A shot of the screen history has no file either, and never changes: while the
                // history holds it, the index holds its one version (ScreenShots.file).
                exists = !ScreenShots.isGone(p)
                diskMtime = st.modified
                diskSize = st.size
            } else {
                let vals = try? URL(fileURLWithPath: p).resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
                exists = vals?.isRegularFile ?? false
                diskMtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                diskSize = vals?.fileSize ?? 0
            }
            var row: [String: Any] = [
                "path": ScreenShots.served(p),
                "indexed": true,
                // False when the indexed file has since been deleted (or replaced by a non-file).
                "exists": exists,
                "kind": st.kind,
                "chunk_count": st.chunkCount,
                // mtime + byte size of the file VERSION the index holds.
                "modified": st.modified,
                "bytes": st.size,
                // WITHIN A MILLISECOND, the indexer's own test (Indexer: `abs(m - modified) < 0.001`).
                // Exact equality called unchanged files STALE: the crawl stores stat()'s
                // seconds+nanoseconds, Foundation's date goes through a 2001-based Double, and the
                // two can differ in the sixth decimal (measured: .931619817 on disk, .93162 stored).
                "up_to_date": exists && abs(diskMtime - st.modified) < 0.001 && diskSize == st.size
            ]
            // When the indexer last wrote these rows; absent if the rows predate the
            // indexed_at column (they get a real stamp on their next reindex).
            if st.indexedAt > 0 { row["indexed_at"] = st.indexedAt }
            return row
        }
    }

    /// Local alias; the definition is `normalizeStorePath`, at file scope so every path-taking
    /// adapter (status, tags) resolves to the same store identity.
    static func normalize(_ raw: String) -> String { normalizeStorePath(raw) }
}

// MARK: - Tags

/// Longest edge an incoming image is decoded to before patchifying. Matches
/// IndexSettings.maxImageDimension, so a tag computed here is the tag the indexer would store.
private let tagMaxImageDimension = 1568

/// A path argument is honored only when it sits inside one of the user's indexed roots.
///
/// Without this an authenticated LAN caller could tag ANY image on the Mac, which is a far larger
/// disclosure than the existence probe /v1/files/status already refuses to be (see the "NO disk
/// probe" note in FileStatusAdapter.rows). Inside a root the content is already reachable through
/// /v1/search, so tagging adds no new exposure. Read per request rather than snapshotted at attach
/// time: ServingController.attach runs once at engine load (AppModel.swift), and the user can add
/// or remove roots at any point afterwards.
///
/// BY WHERE THE FILE REALLY IS. The question is what the read will open, so the path is judged
/// after realpath(3): every symlink followed, and every name spelled the way the disk stores it. A
/// link inside an indexed folder that points at ~/.ssh is judged as ~/.ssh and refused.
///
/// And a path written differently from the stored root is judged as the file it names. The check
/// used to compare the path AS WRITTEN, so on a case-insensitive volume `/Users/me/documents/a.pdf`
/// was refused under a root stored as `/Users/me/Documents` although it opens the very same file,
/// and so was any spelling of `/tmp` or `/var` without the `/private` every stored root carries
/// (issue #23, where an agent could not OCR a file inside an indexed folder).
/// The crawl set as the app holds it now (AppModel.recomputeRoots), for served requests, which read
/// it off the main actor. It was read from the `omni.roots` default, which an isolated run never
/// writes: there tag_image and ocr judged paths against the installed app's folders and answered
/// "outside the indexed folders" for every file the run indexed.
enum IndexedRoots {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var paths: [String]?
    static var current: [String] {
        get { lock.withLock { paths } ?? ((UserDefaults.standard.array(forKey: "omni.roots") as? [String]) ?? []) }
        set { lock.withLock { paths = newValue } }
    }
}

func pathIsInIndexedRoot(_ path: String) -> Bool {
    // A screenshot Omni took is under a folder that is on no disk since 0.20.3 (the frames are in
    // the screen history's video), so neither the roots nor realpath can find it.
    if ScreenShots.isShotPath(path) { return ScreenShots.history(holding: path)?.shot(atPath: path) != nil }
    let roots = IndexedRoots.current.map(normalizeStorePath)
    func inside(_ p: String, _ roots: [String]) -> Bool {
        roots.contains { root in p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
    }
    func real(_ p: String) -> String? {
        guard let r = realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }
    let realRoots = roots.map { real($0) ?? $0 }
    // The clipboard history is a root of the index and no served surface's to read: `ocr` and
    // `tag_image` open the file they are given, so they are refused it here, by its own path or
    // a link's.
    let held = AppModel.unsharedFolders.flatMap { [$0, real($0) ?? $0] }
    if inside(path, held) { return false }
    if let resolved = real(path) { return !inside(resolved, held) && (inside(resolved, roots) || inside(resolved, realRoots)) }
    // Nothing there to resolve, so the read that follows fails anyway. Judged as before.
    guard inside(path, roots) else { return false }
    let linked = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return linked == path || inside(linked, roots) || inside(linked, realRoots)
}

/// Decode one request image to a CGImage, downscaled the way the indexer does.
/// Accepts a filesystem path (root-gated by the caller) or inline bytes as base64 / a data: URI.
private func decodeRequestImage(path: String?, base64: String?) -> CGImage? {
    var source: CGImageSource?
    // A screenshot Omni took has no file: its frame, out of the screen history's video.
    if let path, ScreenShots.isShotPath(path) {
        guard let history = ScreenShots.history(holding: path), let shot = history.shot(atPath: path) else { return nil }
        return history.picture(of: shot, maxDimension: tagMaxImageDimension)?.image
    }
    if let path {
        source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
    } else if var b64 = base64 {
        // "data:image/png;base64,AAAA..." - keep only the payload.
        if b64.hasPrefix("data:"), let comma = b64.firstIndex(of: ",") { b64 = String(b64[b64.index(after: comma)...]) }
        guard let data = Data(base64Encoded: b64, options: [.ignoreUnknownCharacters]) else { return nil }
        source = CGImageSourceCreateWithData(data as CFData, nil)
    }
    guard let src = source else { return nil }
    // Thumbnail decode rather than full decode + resize: one pass, honors EXIF orientation, and
    // never materializes a 100MP buffer for a photo we are about to shrink anyway.
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: tagMaxImageDimension
    ]
    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
}

/// POST /v1/files/tags: the tags Omni ALREADY generated for the given indexed paths - the same
/// strings the `tag:` search qualifier matches on. Read-only index metadata: nothing is embedded,
/// the GPU is never touched, and indexing/search speed is unaffected. Use /v1/tag to tag an image
/// that is not indexed (or to re-tag one without writing to the index).
enum FileTagsAdapter {
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return badRequest("invalid JSON body") }
        var paths: [String]
        if let raw = body["paths"] {
            guard let arr = raw as? [String] else { return badRequest("'paths' must be an array of strings") }
            paths = arr
        } else if let one = body["path"] as? String {
            paths = [one]
        } else {
            paths = []
        }
        paths = paths.filter { !$0.isEmpty }
        if paths.isEmpty { return badRequest("'paths' (array of absolute file paths) is required") }
        if paths.count > servingMaxInputs { return badRequest("'paths' exceeds \(servingMaxInputs) items") }
        if let err = FileStatusAdapter.relativePath(paths) { return badRequest(err) }

        return HTTPResponse.json(["files": rows(for: paths, backend: backend)])
    }

    /// One row per input path, input order preserved. Shared with the MCP tag tool.
    static func rows(for paths: [String], backend: any ServingBackend) -> [[String: Any]] {
        let normalized = paths.map(normalizeStorePath)
        let tags = backend.storedTags(paths: normalized)
        let status = backend.fileStatus(paths: normalized)

        return normalized.map { p in
            // Absent from storedTags means "no indexed media rows for this path". Distinguish the
            // two reasons using the status lookup we already have, so a caller can tell a text
            // file (never tagged, by design) from a path Omni has never seen. No disk probe here
            // either, for the same reason FileStatusAdapter refuses one.
            guard let t = tags[p] else {
                guard let st = status[p] else { return ["path": ScreenShots.served(p), "indexed": false, "tags": []] }
                return ["path": ScreenShots.served(p), "indexed": true, "kind": st.kind, "taggable": false, "tags": []]
            }
            return [
                "path": ScreenShots.served(p),
                "indexed": true,
                "kind": status[p]?.kind ?? "",
                "taggable": true,
                // Empty means indexed media that carries no tags yet: tagging was off, the label
                // cache was still building, or the forward returned nothing usable.
                "tags": t
            ]
        }
    }
}

/// POST /v1/tag: compute open-vocabulary tags for an image, on demand.
///
/// Input is either {"path": "/abs/file.jpg"} (must sit inside an indexed root) or
/// {"image": "<base64 | data: URI>"}; "paths"/"images" arrays are accepted for batches. Runs the
/// vision tower + tagger on the GPU at INDEXING priority, so an interactive search still preempts
/// it. The result is ephemeral: nothing is written to the index, and - unlike the indexer's own
/// tagging - the image is never folded into the corpus prior (see OmniTagger.finalize).
enum TagAdapter {
    static func handle(_ req: HTTPRequest, _ backend: any ServingBackend) -> HTTPResponse {
        guard let body = JSONBody.object(req) else { return badRequest("invalid JSON body") }

        var paths: [String] = []
        if let raw = body["paths"] {
            guard let arr = raw as? [String] else { return badRequest("'paths' must be an array of strings") }
            paths = arr.filter { !$0.isEmpty }
        } else if let one = body["path"] as? String, !one.isEmpty {
            paths = [one]
        }
        var images: [String] = []
        if let raw = body["images"] {
            guard let arr = raw as? [String] else { return badRequest("'images' must be an array of base64 strings") }
            images = arr.filter { !$0.isEmpty }
        } else if let one = body["image"] as? String, !one.isEmpty {
            images = [one]
        }
        if paths.isEmpty && images.isEmpty {
            return badRequest("'path' (inside an indexed folder) or 'image' (base64) is required")
        }
        let hqRequested = (body["hq"] as? Bool) ?? true
        let maxImages = hqRequested ? tagMaxImagesHQ : tagMaxImages
        if paths.count + images.count > maxImages {
            return badRequest("at most \(maxImages) images per request\(hqRequested ? " in hq mode (each image is 6 forwards; pass \"hq\": false for \(tagMaxImages))" : "")")
        }

        let topK = (body["top_k"] as? Int) ?? OmniTagger.topK
        guard (1 ... 25).contains(topK) else { return badRequest("'top_k' must be between 1 and 25, got \(topK)") }

        // HQ (CWR multi-crop) refinement is ON by default so this endpoint returns the SAME tags
        // the indexer would store for the image (Indexer.swift cuts the same 5 crops on its retag
        // pass). Base quality is a different answer, not just a faster one - a small object that
        // only becomes legible inside a crop is missed without it. "hq": false opts out: 1 forward
        // per image instead of 6, at the cost of disagreeing with the stored tags.
        let hq = (body["hq"] as? Bool) ?? true

        // Availability is a server state, not a bad request: vision may be unloaded, tagging may be
        // switched off, or the label cache may still be building on first launch. 503 tells a
        // client to retry rather than to fix its request.
        guard backend.canTag else {
            return HTTPResponse.json([
                "error": ["message": "image tagging is not available (tagging disabled, or the label cache is still building)",
                          "type": "service_unavailable"]
            ], status: 503)
        }

        // Decode everything BEFORE taking the GPU: preprocessRaw saturates every core via
        // concurrentPerform, and holding the engine gate across it would stall search for no reason.
        var raws: [OmniVisionPreprocess.RawPatches] = []
        var crops: [[OmniVisionPreprocess.RawPatches]] = []
        var labels: [String] = []
        // The same 5-crop CWR geometry the indexer cuts, so HQ tags here match HQ tags there.
        func cutCrops(_ cg: CGImage) -> [OmniVisionPreprocess.RawPatches] {
            guard hq else { return [] }
            return OmniTagger.cwrCropRects(width: cg.width, height: cg.height)
                .compactMap { cg.cropping(to: $0) }
                .map { OmniVisionPreprocess.preprocessRaw($0) }
        }
        for p in paths {
            let np = normalizeStorePath(p)
            guard pathIsInIndexedRoot(np) else {
                return badRequest("'\(ScreenShots.served(np))' is outside the indexed folders; pass the image inline as 'image' instead")
            }
            guard !FileExtractor.isDataless(np) else { return badRequest("'\(np)': \(FileExtractor.inICloudOnly)") }
            guard let cg = decodeRequestImage(path: np, base64: nil) else {
                return badRequest("could not decode an image at '\(ScreenShots.served(np))'")
            }
            raws.append(OmniVisionPreprocess.preprocessRaw(cg))
            crops.append(cutCrops(cg))
            labels.append(ScreenShots.served(np))
        }
        for (i, b64) in images.enumerated() {
            guard let cg = decodeRequestImage(path: nil, base64: b64) else {
                return badRequest("'image[\(i)]' is not decodable base64 image data")
            }
            raws.append(OmniVisionPreprocess.preprocessRaw(cg))
            crops.append(cutCrops(cg))
            labels.append("")
        }

        guard let tagged = backend.tagImages(raws, crops: crops, topK: topK) else {
            return HTTPResponse.json([
                "error": ["message": "tagging failed (the vision model is unavailable)", "type": "service_unavailable"]
            ], status: 503)
        }

        let results: [[String: Any]] = tagged.enumerated().map { i, tags in
            var row: [String: Any] = ["tags": tags]
            if i < labels.count, !labels[i].isEmpty { row["path"] = labels[i] }
            return row
        }
        return HTTPResponse.json(["hq": hq, "results": results])
    }

    /// Recompute tags for indexed-root paths, shaped like FileTagsAdapter.rows so the MCP tag tool
    /// can render stored and recomputed answers with one code path. Always HQ, matching the tags
    /// the indexer would store. nil when tagging is unavailable (the caller reports that once);
    /// a per-path problem lands in that row's "error" instead of failing the whole call.
    static func computeRows(paths: [String], topK: Int, backend: any ServingBackend) -> [[String: Any]]? {
        guard backend.canTag else { return nil }
        var raws: [OmniVisionPreprocess.RawPatches] = []
        var crops: [[OmniVisionPreprocess.RawPatches]] = []
        var ok: [String] = []
        var rows: [String: [String: Any]] = [:]
        for raw in paths {
            let p = normalizeStorePath(raw)
            guard pathIsInIndexedRoot(p) else {
                rows[p] = ["path": ScreenShots.served(p), "tags": [], "error": "outside the indexed folders"]
                continue
            }
            guard !FileExtractor.isDataless(p) else {
                rows[p] = ["path": p, "tags": [], "error": FileExtractor.inICloudOnly]
                continue
            }
            guard let cg = decodeRequestImage(path: p, base64: nil) else {
                rows[p] = ["path": ScreenShots.served(p), "tags": [], "error": "not a decodable image"]
                continue
            }
            raws.append(OmniVisionPreprocess.preprocessRaw(cg))
            crops.append(OmniTagger.cwrCropRects(width: cg.width, height: cg.height)
                .compactMap { cg.cropping(to: $0) }
                .map { OmniVisionPreprocess.preprocessRaw($0) })
            ok.append(p)
        }
        if !raws.isEmpty {
            guard let tagged = backend.tagImages(raws, crops: crops, topK: topK) else { return nil }
            for (i, p) in ok.enumerated() where i < tagged.count {
                rows[p] = ["path": ScreenShots.served(p), "tags": tagged[i], "taggable": true, "recomputed": true]
            }
        }
        return paths.map { rows[normalizeStorePath($0)] ?? ["path": ScreenShots.served(normalizeStorePath($0)), "tags": []] }
    }
}

/// Far below servingMaxInputs: each image is a full vision-tower forward (tens of ms even on this
/// hardware) and the whole batch is decoded into memory up front, so the text-batch cap would let
/// one request hold the GPU for minutes. The 8 MB request-body cap (HTTPMessage.maxBody) is the
/// other practical limit on inline images: base64 inflates by 4/3, so ~5.9 MB of source bytes.
private let tagMaxImages = 16
/// HQ scores 5 crops on top of the image, one gate hold each, and holds all six raw pixel buffers
/// at once - a real memory spike on a low-RAM Mac. Cap the default (HQ) mode far lower.
private let tagMaxImagesHQ = 4

// MARK: - Health / models

enum HealthAdapter {
    static func handle(_ routePath: String, _ backend: any ServingBackend) -> HTTPResponse {
        if routePath == "/health" {
            return HTTPResponse.json([
                "status": "ok",
                "model": backend.modelName,
                "dim": backend.dim,
                "running": true
            ])
        }
        // /v1/models. The OCR model is listed once it is installed: it is what /v1/chat/completions
        // and /v1/ocr answer with, and a client that checks the list before calling should find it.
        var models: [[String: Any]] = [["id": backend.modelName, "object": "model"]]
        if let ocr = OCRServing.modelID { models.append(["id": ocr, "object": "model"]) }
        if DecisionServing.available { models.append(["id": DecisionModelCatalog.modelID, "object": "model"]) }
        return HTTPResponse.json(["object": "list", "data": models])
    }
}
