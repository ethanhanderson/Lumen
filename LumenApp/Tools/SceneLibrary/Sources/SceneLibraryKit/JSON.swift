import Foundation

/// A JSON value that keeps the order of object keys and the difference between `1` and `1.0`.
///
/// The library files were first written by Python's `json.dumps(indent=2, ensure_ascii=False)`. `JSONText`
/// writes the same bytes, so a file that this tool reads and writes again does not change. `Foundation`'s
/// `JSONSerialization` sorts or reorders keys and writes `1.0` as `1`, so it cannot do this.
public indirect enum JSON: Equatable, Sendable {
    case object(JSONObject)
    case array([JSON])
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    public var object: JSONObject? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var array: [JSON]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// The number as a `Double`, for an int or a double.
    public var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }

    public subscript(key: String) -> JSON? {
        object?[key]
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) { self = .object(JSONObject(elements)) }
    public init(nilLiteral: ()) { self = .null }
}

/// A JSON object. Keys keep the order they were read or added in, like a Python `dict`.
public struct JSONObject: Equatable, Sendable, ExpressibleByDictionaryLiteral {
    public struct Member: Equatable, Sendable {
        public var key: String
        public var value: JSON
    }

    public private(set) var members: [Member] = []

    public init() {}

    public init(_ pairs: [(String, JSON)]) {
        for (key, value) in pairs { self[key] = value }
    }

    public init(dictionaryLiteral elements: (String, JSON)...) {
        self.init(elements)
    }

    public var keys: [String] { members.map(\.key) }

    /// Setting a key that exists changes the value in place. A new key goes at the end (Python `dict` rules).
    /// Setting `nil` removes the key.
    public subscript(key: String) -> JSON? {
        get { members.first { $0.key == key }?.value }
        set {
            let index = members.firstIndex { $0.key == key }
            switch (index, newValue) {
            case let (index?, value?): members[index].value = value
            case let (nil, value?): members.append(Member(key: key, value: value))
            case let (index?, nil): members.remove(at: index)
            case (nil, nil): break
            }
        }
    }

    /// A copy with `changes` set in order, like Python's `dict(base, **changes)`.
    public func merging(_ changes: JSONObject) -> JSONObject {
        var result = self
        for member in changes.members { result[member.key] = member.value }
        return result
    }

    /// A copy without the given keys.
    public func removing(_ keys: Set<String>) -> JSONObject {
        var result = self
        result.members.removeAll { keys.contains($0.key) }
        return result
    }
}

/// Reads and writes JSON text with the same layout as Python's `json.dumps(value, indent=2, ensure_ascii=False)`.
public enum JSONText {
    public struct ParseError: Error, CustomStringConvertible {
        public var offset: Int
        public var message: String
        public var description: String { "JSON error at byte \(offset): \(message)" }
    }

    // MARK: Writing

    /// The text of a library file: the indented JSON and one newline.
    public static func file(_ value: JSON) -> String {
        encode(value, indent: 2) + "\n"
    }

    public static func encode(_ value: JSON, indent: Int = 2) -> String {
        var text = ""
        write(value, indent: indent, level: 0, into: &text)
        return text
    }

    private static func write(_ value: JSON, indent: Int, level: Int, into text: inout String) {
        switch value {
        case .null: text += "null"
        case .bool(let flag): text += flag ? "true" : "false"
        case .int(let number): text += String(number)
        case .double(let number): text += pythonRepr(number)
        case .string(let string): writeString(string, into: &text)
        case .array(let items):
            if items.isEmpty { text += "[]"; return }
            text += "["
            for (index, item) in items.enumerated() {
                text += index == 0 ? "" : ","
                newline(indent, level + 1, into: &text)
                write(item, indent: indent, level: level + 1, into: &text)
            }
            newline(indent, level, into: &text)
            text += "]"
        case .object(let object):
            if object.members.isEmpty { text += "{}"; return }
            text += "{"
            for (index, member) in object.members.enumerated() {
                text += index == 0 ? "" : ","
                newline(indent, level + 1, into: &text)
                writeString(member.key, into: &text)
                text += ": "
                write(member.value, indent: indent, level: level + 1, into: &text)
            }
            newline(indent, level, into: &text)
            text += "}"
        }
    }

    private static func newline(_ indent: Int, _ level: Int, into text: inout String) {
        text += "\n" + String(repeating: " ", count: indent * level)
    }

    /// Python's `repr(float)`: the shortest text that reads back as the same double. Swift's `description`
    /// follows the same rule (`1.0`, `0.1`, `1e-05`, `1e+16`).
    static func pythonRepr(_ number: Double) -> String {
        precondition(number.isFinite, "JSON has no NaN or infinity")
        return number.description
    }

    private static func writeString(_ string: String, into text: inout String) {
        text += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\n": text += "\\n"
            case "\r": text += "\\r"
            case "\t": text += "\\t"
            case "\u{08}": text += "\\b"
            case "\u{0C}": text += "\\f"
            default:
                if scalar.value < 0x20 {
                    text += String(format: "\\u%04x", scalar.value)
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        text += "\""
    }

    // MARK: Reading

    public static func parse(_ data: Data) throws -> JSON {
        var reader = Reader(bytes: [UInt8](data))
        reader.skipSpace()
        let value = try reader.value()
        reader.skipSpace()
        guard reader.index == reader.bytes.count else { throw reader.error("text after the value") }
        return value
    }

    public static func parse(contentsOf url: URL) throws -> JSON {
        try parse(Data(contentsOf: url))
    }

    private struct Reader {
        let bytes: [UInt8]
        var index = 0

        func error(_ message: String) -> ParseError { ParseError(offset: index, message: message) }

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[index]) { index += 1 }
        }

        mutating func expect(_ literal: String) throws {
            for byte in literal.utf8 {
                guard index < bytes.count, bytes[index] == byte else { throw error("expected \(literal)") }
                index += 1
            }
        }

        mutating func value() throws -> JSON {
            guard index < bytes.count else { throw error("unexpected end") }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try object()
            case UInt8(ascii: "["): return try array()
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try number()
            }
        }

        mutating func object() throws -> JSON {
            index += 1
            var object = JSONObject()
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(object) }
            while true {
                skipSpace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw error("expected a key") }
                let key = try string()
                skipSpace()
                try expect(":")
                skipSpace()
                object[key] = try value()
                skipSpace()
                guard index < bytes.count else { throw error("unexpected end in an object") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(object) }
                throw error("expected , or }")
            }
        }

        mutating func array() throws -> JSON {
            index += 1
            var items: [JSON] = []
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skipSpace()
                items.append(try value())
                skipSpace()
                guard index < bytes.count else { throw error("unexpected end in an array") }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw error("expected , or ]")
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count,
                  let value = UInt32(String(decoding: bytes[index..<index + 4], as: UTF8.self), radix: 16) else {
                throw error("bad \\u escape")
            }
            index += 4
            return value
        }

        mutating func string() throws -> String {
            index += 1
            var out: [UInt8] = []
            while true {
                guard index < bytes.count else { throw error("unterminated string") }
                let byte = bytes[index]
                index += 1
                if byte == UInt8(ascii: "\"") { break }
                if byte != UInt8(ascii: "\\") { out.append(byte); continue }
                guard index < bytes.count else { throw error("unterminated escape") }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(escape)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800...0xDBFF).contains(code), index + 6 <= bytes.count,
                       bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        index += 2
                        let low = try hex4()
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    }
                    guard let scalar = Unicode.Scalar(code) else { throw error("bad code point") }
                    out.append(contentsOf: Array(String(scalar).utf8))
                default: throw error("bad escape")
                }
            }
            return String(decoding: out, as: UTF8.self)
        }

        mutating func number() throws -> JSON {
            let start = index
            var isDouble = false
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: ".") || byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") {
                    isDouble = true
                } else if !(byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") || (0x30...0x39).contains(byte)) {
                    break
                }
                index += 1
            }
            let token = String(decoding: bytes[start..<index], as: UTF8.self)
            if !isDouble, let value = Int(token) { return .int(value) }
            guard let value = Double(token) else { throw error("bad number \(token)") }
            return .double(value)
        }
    }
}

/// Python's `round(x, digits)`: the decimal nearest to the exact binary value, ties to even.
/// `printf` rounds the exact value the same way, so the result matches Python digit for digit.
public func pythonRound(_ value: Double, _ digits: Int) -> Double {
    Double(String(format: "%.\(digits)f", value))!
}

/// Python's `round(x)` with no digits: an integer, ties to even.
public func pythonRound(_ value: Double) -> Int {
    Int(value.rounded(.toNearestOrEven))
}
