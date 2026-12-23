import Foundation

// `omni mcp`: the app's MCP server over stdin and stdout, for clients that start a server themselves
// (Claude Desktop, an MCP registry's package). A pass-through and nothing more: a line in goes to the
// app as it is, over the socket every `omni` command uses, and the app's answer comes back as a line.
// So the tools, their schemas and their answers are the app's, and Serving need not be on.

/// The HTTP headers that repeat what a request of the 2026-07-28 revision says in its body; the
/// server refuses one that lacks them, and a client on stdin has nowhere to put them. An earlier
/// revision's request needs none.
func mirroredHeaders(_ message: [String: Any]) -> [String: String] {
    let params = message["params"] as? [String: Any] ?? [:]
    guard let version = (params["_meta"] as? [String: Any])?["io.modelcontextprotocol/protocolVersion"] as? String,
          let method = message["method"] as? String else { return [:] }
    var h = ["MCP-Protocol-Version": version, "Mcp-Method": method]
    if let name = (params["name"] as? String) ?? (params["uri"] as? String) {
        // The specification's form for a value that is not plain ASCII.
        let plain = name.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7f }
        h["Mcp-Name"] = plain ? name : "=?base64?\(Data(name.utf8).base64EncodedString())?="
    }
    return h.filter { !$0.value.contains { $0.isNewline } }
}

/// What goes back for one line: the app's answer on one line, an error in JSON-RPC's own form when
/// there is none, or nothing for a notification.
func stdioReply(to line: Data, exchange: (Data, [String: String], Bool) throws -> (status: Int, body: Data)) -> Data? {
    let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
    let id = message?["id"]
    func failed(_ why: String) -> Data? {
        guard message == nil || id != nil else { FileHandle.standardError.write(Data((why + "\n").utf8)); return nil }
        return try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id ?? NSNull(),
                                                            "error": ["code": message == nil ? -32700 : -32000, "message": why]])
    }
    guard let message else { return failed("omni mcp: not a JSON-RPC message (one object a line)") }
    do {
        let (status, body) = try exchange(line, mirroredHeaders(message), message["method"] as? String == "tools/call")
        guard id != nil else { return nil }
        guard let answer = try? JSONSerialization.jsonObject(with: body) as? [String: Any], answer["jsonrpc"] != nil else {
            return failed(status == 401 ? "omni: Omni refused the token (Settings > Serving on that Mac)."
                                        : "omni: Omni answered HTTP \(status): \(String(decoding: body.prefix(300), as: UTF8.self))")
        }
        // A line ends the message, and JSON has no use for a bare line break: inside a string it is escaped.
        return Data(body.filter { $0 != 0x0a && $0 != 0x0d })
    } catch let f as Failure {
        return failed(f.message)
    } catch {
        return failed("omni: \(error)")
    }
}

/// Reads until stdin closes. Each request runs on its own, as a client may send the next before the
/// last is answered (a slow `ocr` does not hold up a search); answers are written whole, one at a time.
func serveStdio(_ endpoint: Endpoint) -> Never {
    let work = DispatchQueue(label: "omni.mcp", attributes: .concurrent), out = DispatchQueue(label: "omni.mcp.out")
    let room = DispatchSemaphore(value: 8), all = DispatchGroup()
    while let line = readLine(strippingNewline: true) {
        guard line.contains(where: { !$0.isWhitespace }) else { continue }
        let data = Data(line.utf8)
        room.wait()
        work.async(group: all) {
            // Its own name in serving.log, where a typed command says `omni-cli`.
            let reply = stdioReply(to: data) { try endpoint.exchange($0, headers: $1.merging(["User-Agent": "omni-mcp"]) { a, _ in a }, changes: $2) }
            if let reply { out.sync { FileHandle.standardOutput.write(reply + Data("\n".utf8)) } }
            room.signal()
        }
    }
    all.wait()
    exit(Exit.ok)
}
