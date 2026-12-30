import Foundation
import OmniKit

// Pure value types + a hand-rolled HTTP/1.1 parser. No I/O here, so this file is
// unit-testable in isolation. HTTPServer feeds raw bytes in; gets requests out.

enum HTTPError: Error {
    case badRequest
    case payloadTooLarge
}

struct HTTPRequest {
    /// Uppercased HTTP method (GET, POST, ...).
    let method: String
    /// Raw request target including any query string, e.g. "/v1/search?key=abc".
    let path: String
    /// `path` with the query string stripped, e.g. "/v1/search".
    let routePath: String
    /// Parsed query parameters (percent-decoded best-effort).
    let query: [String: String]
    /// Header keys are lowercased; values are trimmed.
    let headers: [String: String]
    /// Request body bytes (length == contentLength once fully buffered).
    var body: Data

    var contentLength: Int { Int(headers["content-length"] ?? "") ?? 0 }

    /// HTTP/1.1 defaults to keep-alive unless Connection: close; HTTP/1.0 is the inverse.
    var wantsKeepAlive: Bool {
        let conn = headers["connection"]?.lowercased() ?? ""
        if httpVersion == "HTTP/1.0" { return conn == "keep-alive" }
        return conn != "close"
    }
    /// Version token from the request line ("HTTP/1.1" when absent).
    var httpVersion: String = "HTTP/1.1"

    /// Bearer token from Authorization header, case-insensitive scheme match.
    var bearer: String? {
        guard let raw = headers["authorization"] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        let prefix = "bearer "
        guard lower.hasPrefix(prefix) else { return nil }
        let token = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    /// Google-style API key header (Gemini).
    var googApiKey: String? { headers["x-goog-api-key"] }
}

enum HTTPParse {
    /// Body cap shared by the parser (head-time refusal) and the server (buffer-time refusal).
    static let maxBody = 8 * 1024 * 1024
    /// The OCR routes take a whole document inline - a scanned PDF outside the indexed folders has
    /// no other way in - and 8 MB of base64 is a 6 MB file, smaller than an ordinary scan.
    static let maxDocumentBody = 48 * 1024 * 1024
    /// The largest body any route accepts: what the server may buffer before the head is parsed.
    static let maxAnyBody = maxDocumentBody

    static func bodyCap(forTarget target: String) -> Int {
        let route = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        return route == "/v1/ocr" || route == "/v1/chat/completions" ? maxDocumentBody : maxBody
    }

    /// Try to parse one full request from the head of `buf`.
    /// Returns (request, bytesConsumed) once the head and the Content-Length body are
    /// fully buffered; returns nil to signal "read more bytes"; throws HTTPError.badRequest
    /// on a malformed head, non-UTF8 head, or a chunked transfer encoding (unsupported).
    static func tryParse(_ buf: Data) throws -> (HTTPRequest, Int)? {
        guard let (head, bodyStart, contentLength) = try parseHead(buf) else { return nil }
        let available = buf.distance(from: bodyStart, to: buf.endIndex)
        if available < contentLength { return nil } // need more bytes

        let bodyEnd = buf.index(bodyStart, offsetBy: contentLength)
        var req = head
        req.body = buf.subdata(in: bodyStart..<bodyEnd)
        let consumed = buf.distance(from: buf.startIndex, to: bodyEnd)
        return (req, consumed)
    }

    /// The request head alone, once it is buffered - with an empty body, where the body starts, and
    /// how long it will be. The server reads it before the body is in, to decide whether a caller
    /// may send a body larger than the default cap at all.
    static func parseHead(_ buf: Data) throws -> (HTTPRequest, Data.Index, Int)? {
        // Find the CRLFCRLF that ends the head.
        guard let headerEnd = rangeOfHeaderTerminator(in: buf) else { return nil }
        let headData = buf.subdata(in: buf.startIndex..<headerEnd.lowerBound)
        guard let headString = String(data: headData, encoding: .utf8) else {
            throw HTTPError.badRequest
        }

        // Split head into lines on CRLF (tolerate a bare LF too).
        let lines = headString.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let requestLine = lines.first, !requestLine.isEmpty else { throw HTTPError.badRequest }

        // Request line: METHOD SP TARGET SP VERSION  (we accept >= 2 parts).
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { throw HTTPError.badRequest }
        let method = parts[0].uppercased()
        let target = parts[1]
        let version = parts.count >= 3 ? parts[2].uppercased() : "HTTP/1.1"

        // Headers: everything after the request line, first ":" splits name/value.
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name.isEmpty { continue }
            headers[name] = value
        }

        // Reject chunked bodies: we only support Content-Length framing.
        if let te = headers["transfer-encoding"], !te.isEmpty {
            throw HTTPError.badRequest
        }

        // Strict Content-Length: a non-numeric value parsed as 0 would re-parse the body bytes as
        // a pipelined "next request" (garbage 400s at best); an oversized declaration gets refused
        // at the head instead of after buffering megabytes.
        var contentLength = 0
        if let raw = headers["content-length"] {
            guard let cl = Int(raw.trimmingCharacters(in: .whitespaces)), cl >= 0 else {
                throw HTTPError.badRequest
            }
            contentLength = cl
        }
        if contentLength > bodyCap(forTarget: target) { throw HTTPError.payloadTooLarge }

        let (routePath, query) = splitTarget(target)
        let req = HTTPRequest(
            method: method,
            path: target,
            routePath: routePath,
            query: query,
            headers: headers,
            body: Data(),
            httpVersion: version
        )
        return (req, headerEnd.upperBound, contentLength)
    }

    /// Locate the "\r\n\r\n" head terminator. Returns the Range covering those 4 bytes.
    private static func rangeOfHeaderTerminator(in buf: Data) -> Range<Data.Index>? {
        let terminator = Data([0x0d, 0x0a, 0x0d, 0x0a]) // \r\n\r\n
        return buf.range(of: terminator)
    }

    private static func splitTarget(_ target: String) -> (String, [String: String]) {
        guard let q = target.firstIndex(of: "?") else { return (target, [:]) }
        let routePath = String(target[target.startIndex..<q])
        let queryString = String(target[target.index(after: q)...])
        var query: [String: String] = [:]
        for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = decodeURLComponent(String(kv[0]))
            let value = kv.count > 1 ? decodeURLComponent(String(kv[1])) : ""
            if !key.isEmpty { query[key] = value }
        }
        return (routePath, query)
    }

    private static func decodeURLComponent(_ s: String) -> String {
        s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: Data
    /// A streamed body, written with chunked transfer encoding as it is produced. `send` returns
    /// false once the client has gone, which is the producer's cue to stop spending the GPU on it.
    /// When set, `body` is ignored.
    var stream: (@Sendable (_ send: @escaping @Sendable (Data) async -> Bool) async -> Void)?

    init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Server-sent events: `text/event-stream`, one `data:` line per event, produced by `produce`.
    static func eventStream(
        _ produce: @escaping @Sendable (_ send: @escaping @Sendable (Data) async -> Bool) async -> Void
    ) -> HTTPResponse {
        var r = HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream",
                                                   "Cache-Control": "no-cache"])
        r.stream = produce
        return r
    }

    /// The head of a streamed response: no Content-Length, chunked framing, never compressed.
    func serializeStreamHead(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        var h = headers
        if h["Content-Type"] == nil { h["Content-Type"] = "application/json" }
        h["Transfer-Encoding"] = "chunked"
        h["Connection"] = keepAlive ? "keep-alive" : "close"
        h["Date"] = Self.httpDate()
        for (k, v) in h { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8)
    }

    /// One chunk of a chunked body. An empty payload is the terminating chunk.
    static func chunk(_ payload: Data) -> Data {
        var out = Data((String(payload.count, radix: 16) + "\r\n").utf8)
        out.append(payload)
        out.append(contentsOf: [0x0d, 0x0a])
        if payload.isEmpty { out.append(contentsOf: [0x0d, 0x0a]) }
        return out
    }

    /// Build a JSON response from a JSONSerialization-compatible object.
    static func json(_ obj: Any, status: Int = 200, sortedKeys: Bool = false) -> HTTPResponse {
        let data: Data
        var status = status
        // ASKED BEFORE IT IS WRITTEN. A number that is not finite is no Swift error in the writer but an
        // Objective-C exception, which `try?` does not catch: the app was gone where the lines below meant a
        // 500. The question costs a third of the writing (40 us for 50 hits, 130 for a vector of 1,024).
        if JSONSerialization.isValidJSONObject(obj),
           let d = try? JSONSerialization.data(withJSONObject: obj, options: sortedKeys ? [.sortedKeys] : []) {
            data = d
        } else {
            // e.g. a NaN Float slipped into a vector: the payload is garbage, so the status must
            // say failure - a 200 here would make clients ingest the error object as a result.
            data = Data("{\"error\":\"serialization failure\"}".utf8)
            status = 500
        }
        return HTTPResponse(
            status: status,
            headers: ["Content-Type": "application/json"],
            body: data
        )
    }

    /// Smallest body worth compressing. Below about a kilobyte gzip's 18 bytes of framing and the
    /// CPU are not repaid, and a very small payload can come out larger.
    static let gzipThreshold = 1024

    /// Serialize to wire bytes: status line + framing headers + body.
    ///
    /// `acceptEncoding` is the request's header. Compression is NEGOTIATED - a client that does not
    /// ask gets exactly the bytes it got before - which is what makes this safe to turn on: curl
    /// without `--compressed` still shows readable JSON, while every stack an MCP client is built
    /// on asks by default and decompresses transparently (node fetch "gzip, deflate", python httpx
    /// and requests the same). Measured on a real 10-result search: MCP 9,656 bytes to 1,723, REST
    /// 3,834 to 1,161. JSON that repeats long absolute paths in three places is exactly what gzip
    /// eats, which is also why trimming those repeats is not worth an API change.
    ///
    /// Safe here specifically because this server never streams: there is no text/event-stream
    /// path, so there is no response whose first bytes must reach the client before the last are
    /// produced, which is the case where buffering for compression would hurt.
    func serialize(keepAlive: Bool, acceptEncoding: String? = nil) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        var h = headers
        if h["Content-Type"] == nil { h["Content-Type"] = "application/json" }
        var body = self.body
        if h["Content-Encoding"] == nil, body.count >= Self.gzipThreshold,
           acceptEncoding?.lowercased().contains("gzip") == true,
           let z = Gzip.encode(body), z.count < body.count {
            body = z
            h["Content-Encoding"] = "gzip"
        }
        // Stated whether or not this particular response was compressed: the resource varies by
        // the header, and a cache that saw only the uncompressed reply must not serve it to a
        // client that asked for gzip, or the reverse.
        h["Vary"] = h["Vary"].map { $0 + ", Accept-Encoding" } ?? "Accept-Encoding"
        h["Content-Length"] = String(body.count)
        h["Connection"] = keepAlive ? "keep-alive" : "close"
        h["Date"] = Self.httpDate()
        for (k, v) in h {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "OK"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    private static func httpDate() -> String {
        dateFormatter.string(from: Date())
    }
}
