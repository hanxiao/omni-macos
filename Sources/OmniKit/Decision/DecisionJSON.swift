import Foundation

/// JSON that keeps what the decision model reads: the order of an object's keys and how a number is
/// written. JSONSerialization keeps neither, and both reach the model: options are read in the order
/// given (each takes the next marker), and a JSON state is put in the prompt as text.
///
/// `dump` writes what Python's `json.dumps(value, ensure_ascii=False, separators=(",", ":"))` writes
/// for the same input, which is the text the model was trained on.
public indirect enum DecisionJSON: Sendable, Equatable {
    case object([(key: String, value: DecisionJSON)])
    case array([DecisionJSON])
    case string(String)
    /// As Python prints the parsed number.
    case number(String)
    case bool(Bool)
    case null

    public static func == (a: DecisionJSON, b: DecisionJSON) -> Bool { a.dump() == b.dump() }

    public struct ParseError: Error, Sendable {
        public let message: String
    }

    public init(parsing data: Data) throws {
        var p = Parser(bytes: Array(data))
        self = try p.document()
    }

    public init(parsing text: String) throws {
        var p = Parser(bytes: Array(text.utf8))
        self = try p.document()
    }

    public subscript(_ key: String) -> DecisionJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.first { $0.key == key }?.value
    }

    public var string: String? { if case .string(let s) = self { return s } else { return nil } }

    public func dump() -> String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        switch self {
        case .object(let pairs):
            out += "{"
            for (i, p) in pairs.enumerated() {
                if i > 0 { out += "," }
                Self.quote(p.key, into: &out)
                out += ":"
                p.value.write(into: &out)
            }
            out += "}"
        case .array(let items):
            out += "["
            for (i, v) in items.enumerated() {
                if i > 0 { out += "," }
                v.write(into: &out)
            }
            out += "]"
        case .string(let s): Self.quote(s, into: &out)
        case .number(let n): out += n
        case .bool(let b): out += b ? "true" : "false"
        case .null: out += "null"
        }
    }

    static func quote(_ s: String, into out: inout String) {
        out += "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where u.value < 0x20: out += String(format: "\\u%04x", u.value)
            default: out.unicodeScalars.append(u)
            }
        }
        out += "\""
    }

    /// Python's `repr` of a float: the shortest digits that read back, in exponent form below 1e-4
    /// and from 1e16 up.
    static func python(_ d: Double) -> String {
        if d == 0 { return d.sign == .minus ? "-0.0" : "0.0" }
        // Swift prints the same shortest digits; only where the exponent form starts differs.
        let text = d.magnitude.description
        let parts = text.split(separator: "e")
        let mantissa = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        var digits = String(mantissa[0]) + (mantissa.count > 1 ? String(mantissa[1]) : "")
        var exponent = (parts.count > 1 ? Int(parts[1])! : 0) + mantissa[0].count      // 0.digits x 10^exponent
        while digits.hasPrefix("0") { digits.removeFirst(); exponent -= 1 }
        while digits.hasSuffix("0") { digits.removeLast() }
        let sign = d < 0 ? "-" : ""
        let point = exponent                        // digits before the decimal point
        if point > 16 || point < -3 {
            let e = point - 1
            let rest = digits.dropFirst()
            return sign + digits.prefix(1) + (rest.isEmpty ? "" : "." + rest)
                + "e" + (e < 0 ? "-" : "+") + (abs(e) < 10 ? "0" : "") + String(abs(e))
        }
        if point <= 0 { return sign + "0." + String(repeating: "0", count: -point) + digits }
        if digits.count <= point { return sign + digits + String(repeating: "0", count: point - digits.count) + ".0" }
        return sign + digits.prefix(point) + "." + digits.dropFirst(point)
    }

    private struct Parser {
        let bytes: [UInt8]
        var at = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func document() throws -> DecisionJSON {
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { at = 3 }
            let v = try value(depth: 0)
            space()
            guard at == bytes.count else { throw fail("text after the JSON value") }
            return v
        }

        func fail(_ what: String) -> ParseError { ParseError(message: "invalid JSON at byte \(at): \(what)") }

        mutating func space() {
            while at < bytes.count, bytes[at] == 0x20 || bytes[at] == 0x0A || bytes[at] == 0x0D || bytes[at] == 0x09 { at += 1 }
        }

        mutating func literal(_ word: StaticString, _ v: DecisionJSON) throws -> DecisionJSON {
            let n = word.utf8CodeUnitCount
            guard at + n <= bytes.count,
                  bytes[at ..< at + n].elementsEqual(UnsafeBufferPointer(start: word.utf8Start, count: n)) else {
                throw fail("expected a value")
            }
            at += n
            return v
        }

        mutating func value(depth: Int) throws -> DecisionJSON {
            guard depth < 512 else { throw fail("nested too deeply") }
            space()
            guard at < bytes.count else { throw fail("expected a value") }
            switch bytes[at] {
            case UInt8(ascii: "{"):
                at += 1
                var pairs: [(key: String, value: DecisionJSON)] = []
                var index: [String: Int] = [:]
                space()
                if at < bytes.count, bytes[at] == UInt8(ascii: "}") { at += 1; return .object([]) }
                while true {
                    space()
                    guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else { throw fail("expected a key") }
                    let key = try string()
                    space()
                    guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { throw fail("expected ':'") }
                    at += 1
                    let v = try value(depth: depth + 1)
                    // A repeated key keeps its first place and its last value, as a Python dict does.
                    if let i = index[key] { pairs[i].value = v } else { index[key] = pairs.count; pairs.append((key, v)) }
                    space()
                    guard at < bytes.count else { throw fail("unclosed object") }
                    at += 1
                    if bytes[at - 1] == UInt8(ascii: ",") { continue }
                    if bytes[at - 1] == UInt8(ascii: "}") { return .object(pairs) }
                    at -= 1
                    throw fail("expected ',' or '}'")
                }
            case UInt8(ascii: "["):
                at += 1
                var items: [DecisionJSON] = []
                space()
                if at < bytes.count, bytes[at] == UInt8(ascii: "]") { at += 1; return .array([]) }
                while true {
                    items.append(try value(depth: depth + 1))
                    space()
                    guard at < bytes.count else { throw fail("unclosed array") }
                    at += 1
                    if bytes[at - 1] == UInt8(ascii: ",") { continue }
                    if bytes[at - 1] == UInt8(ascii: "]") { return .array(items) }
                    at -= 1
                    throw fail("expected ',' or ']'")
                }
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): return try literal("true", .bool(true))
            case UInt8(ascii: "f"): return try literal("false", .bool(false))
            case UInt8(ascii: "n"): return try literal("null", .null)
            default: return try number()
            }
        }

        mutating func number() throws -> DecisionJSON {
            let start = at
            func digit(_ i: Int) -> Bool { i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 }
            if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
            guard digit(at) else { throw fail("expected a value") }
            if bytes[at] == 0x30 { at += 1 } else { while digit(at) { at += 1 } }
            var float = false
            if at < bytes.count, bytes[at] == UInt8(ascii: "."), digit(at + 1) {
                float = true; at += 1
                while digit(at) { at += 1 }
            }
            if at < bytes.count, bytes[at] | 0x20 == UInt8(ascii: "e") {
                var i = at + 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                if digit(i) {
                    float = true; at = i
                    while digit(at) { at += 1 }
                }
            }
            let text = String(decoding: bytes[start ..< at], as: UTF8.self)
            if !float { return .number(text == "-0" ? "0" : text) }
            guard let d = Double(text), d.isFinite else { throw fail("a number out of range") }
            return .number(DecisionJSON.python(d))
        }

        mutating func string() throws -> String {
            at += 1
            var out: [UInt8] = []
            while at < bytes.count {
                let b = bytes[at]
                if b == UInt8(ascii: "\"") {
                    at += 1
                    guard let s = String(bytes: out, encoding: .utf8) else { throw fail("a string that is not UTF-8") }
                    return s
                }
                guard b >= 0x20 else { throw fail("a control character in a string") }
                if b != UInt8(ascii: "\\") { out.append(b); at += 1; continue }
                at += 1
                guard at < bytes.count else { break }
                let e = bytes[at]
                at += 1
                switch e {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "u"):
                    var code = try hex()
                    if (0xD800 ..< 0xDC00).contains(code), at + 1 < bytes.count,
                       bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u") {
                        let back = at
                        at += 2
                        let low = try hex()
                        if (0xDC00 ..< 0xE000).contains(low) { code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00) } else { at = back }
                    }
                    // Half a surrogate pair has no character.
                    out.append(contentsOf: String(Character(Unicode.Scalar(code) ?? "\u{FFFD}")).utf8)
                default: throw fail("an unknown escape")
                }
            }
            throw fail("unclosed string")
        }

        mutating func hex() throws -> UInt32 {
            guard at + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[at ..< at + 4], as: UTF8.self), radix: 16) else {
                throw fail("expected four hex digits")
            }
            at += 4
            return v
        }
    }
}
