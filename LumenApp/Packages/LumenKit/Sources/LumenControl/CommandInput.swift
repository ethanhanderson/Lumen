import Foundation
import LumenComponents

/// What a command line gives: the input object for `Command.decode`, the output format, and the PNG file of `scene.render` and `page.render`.
public struct ParsedCommandLine: Equatable, Sendable {
    public var input: JSONValue
    public var format: OutputFormat
    /// `--out <path>` of `scene.render` and `page.render`; nil for every other command.
    public var out: String?

    public init(input: JSONValue, format: OutputFormat = .json, out: String? = nil) {
        self.input = input
        self.format = format
        self.out = out
    }
}

/// Builds the input object of a command from CLI arguments: `[--json '<object>'] [--<key> <value> ...] [--format json|text]`.
/// A flag value is coerced by the `type` that the `inputSchema` of the command gives its key. Pure: no I/O.
public enum CommandInput {
    /// Parses the arguments after the command name.
    /// - Ensures: `input` holds the flags, then the keys of `--json` on top (a key in `--json` replaces the same flag).
    /// - Ensures: `out` is set only for `scene.render` and `page.render`, from `--out` or from the `out` key of `--json`.
    /// - Throws: `ControlFailure(.badRequest)` with a `fix` for a key that is not in the schema, a value that does not fit
    ///   its type, a flag with no value, a word that is not a flag, or a `--json` value that is not an object.
    public static func parse(_ arguments: [String], for command: Command) throws(ControlFailure) -> ParsedCommandLine {
        var builder = Builder(command: command)
        var index = 0
        while index < arguments.count {
            let (key, inline) = try flag(arguments[index], command: command)
            index += 1
            let (value, used) = try flagValue(for: key, inline: inline, rest: arguments[index...], command: command)
            index += used
            try builder.add(key: key, value: value)
        }
        return builder.finish()
    }

    /// Coerces one flag value by a property schema.
    /// - Parameter text: the value; nil only for a boolean flag with no value, which is `true`.
    public static func coerce(_ text: String?, schema: JSONValue, key: String, command: String) throws(ControlFailure) -> JSONValue {
        if kind(of: schema) == "boolean" { return try boolean(text, key: key, command: command) }
        guard let text else { throw badFlag(command, key, "needs a value") }
        switch kind(of: schema) {
        case "string": return .string(text)
        case "integer": return try integer(text, key: key, command: command)
        case "number": return try number(text, key: key, command: command)
        case "array": return try array(text, schema: schema, key: key, command: command)
        case "object": return try object(text, key: key, command: command)
        default: return (try? json(text)) ?? .string(text)
        }
    }

    // MARK: Scanning

    private struct Builder {
        let command: Command
        var fields: [String: JSONValue] = [:]
        var overrides: [String: JSONValue] = [:]
        var format = OutputFormat.json
        var out: String?

        init(command: Command) { self.command = command }

        mutating func add(key: String, value: String?) throws(ControlFailure) {
            switch key {
            case "json":
                guard let value, case .object(let object) = try CommandInput.parseJSON(value, key: key, command: command.name) else {
                    throw CommandInput.badFlag(command.name, key, "needs a JSON object")
                }
                overrides = object
            case "format":
                guard let value, let parsed = OutputFormat(rawValue: value) else {
                    throw CommandInput.badFlag(command.name, key, "must be json or text")
                }
                format = parsed
            case "out" where CommandInput.writesFile(command):
                guard let value else { throw CommandInput.badFlag(command.name, key, "needs a file path") }
                out = value
            default:
                guard let schema = CommandInput.properties(of: command)[key] else { throw CommandInput.unknownFlag(command, key) }
                fields[key] = try CommandInput.coerce(value, schema: schema, key: key, command: command.name)
            }
        }

        func finish() -> ParsedCommandLine {
            let merged = fields.merging(overrides) { _, json in json }
            let file = out ?? (CommandInput.writesFile(command) ? merged["out"]?.string : nil)
            return ParsedCommandLine(input: .object(merged), format: format, out: file)
        }
    }

    /// The key of a `--key` or `--key=value` argument, and the inline value.
    private static func flag(_ argument: String, command: Command) throws(ControlFailure) -> (String, String?) {
        guard argument.hasPrefix("--"), argument.count > 2 else {
            throw ControlFailure(code: .badRequest, message: "\(command.name) got \"\(argument)\", which is not a flag.", fix: "Write each input as --key value. Usage: \(command.usage)")
        }
        let body = argument.dropFirst(2)
        guard let equals = body.firstIndex(of: "=") else { return (String(body), nil) }
        return (String(body[..<equals]), String(body[body.index(after: equals)...]))
    }

    /// The value of a flag, and how many arguments after the flag it used (0 or 1).
    /// A boolean flag takes the next word only when it is `true` or `false`; any other flag takes the next word.
    private static func flagValue(for key: String, inline: String?, rest: ArraySlice<String>, command: Command) throws(ControlFailure) -> (String?, Int) {
        if let inline { return (inline, 0) }
        let isBoolean = properties(of: command)[key].map { kind(of: $0) == "boolean" } ?? false
        guard let next = rest.first else {
            if isBoolean { return (nil, 0) }
            throw badFlag(command.name, key, "needs a value")
        }
        if isBoolean { return ["true", "false"].contains(next) ? (next, 1) : (nil, 0) }
        return (next, 1)
    }

    // MARK: Schema

    static func properties(of command: Command) -> [String: JSONValue] {
        guard case .object(let schema) = command.inputSchema, case .object(let properties)? = schema["properties"] else { return [:] }
        return properties
    }

    private static func kind(of schema: JSONValue) -> String? {
        guard case .object(let fields) = schema else { return nil }
        return fields["type"]?.string
    }

    // MARK: Coercion

    private static func integer(_ text: String, key: String, command: String) throws(ControlFailure) -> JSONValue {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)) else { throw badFlag(command, key, "must be a whole number, not \"\(text)\"") }
        return .number(Double(value))
    }

    private static func number(_ text: String, key: String, command: String) throws(ControlFailure) -> JSONValue {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else { throw badFlag(command, key, "must be a number, not \"\(text)\"") }
        return .number(value)
    }

    private static func boolean(_ text: String?, key: String, command: String) throws(ControlFailure) -> JSONValue {
        switch text {
        case nil, "true": return .bool(true)
        case "false": return .bool(false)
        default: throw badFlag(command, key, "must be true or false, not \"\(text ?? "")\"")
        }
    }

    private static func object(_ text: String, key: String, command: String) throws(ControlFailure) -> JSONValue {
        let value = try parseJSON(text, key: key, command: command)
        guard case .object = value else { throw badFlag(command, key, "must be a JSON object") }
        return value
    }

    /// A JSON array (starts with `[`), or items split on commas, each coerced by the `items` schema.
    private static func array(_ text: String, schema: JSONValue, key: String, command: String) throws(ControlFailure) -> JSONValue {
        if text.trimmingCharacters(in: .whitespaces).hasPrefix("[") {
            let value = try parseJSON(text, key: key, command: command)
            guard case .array = value else { throw badFlag(command, key, "must be a JSON array or a comma-separated list") }
            return value
        }
        var items: JSONValue = .object([:])
        if case .object(let fields) = schema, let declared = fields["items"] { items = declared }
        var result: [JSONValue] = []
        for part in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            result.append(try coerce(part, schema: items, key: key, command: command))
        }
        return .array(result)
    }

    private static func parseJSON(_ text: String, key: String, command: String) throws(ControlFailure) -> JSONValue {
        do { return try json(text) } catch {
            throw badFlag(command, key, "is not valid JSON")
        }
    }

    private static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    // MARK: Failures

    static func badFlag(_ command: String, _ key: String, _ problem: String) -> ControlFailure {
        ControlFailure(code: .badRequest, message: "Flag --\(key) of \(command) \(problem).", fix: "Send --\(key) in the form that the input schema of \(command) gives, or send the whole input with --json. See: lumen help")
    }

    static func unknownFlag(_ command: Command, _ key: String) -> ControlFailure {
        let known = properties(of: command).keys.sorted().map { "--\($0)" }.joined(separator: ", ")
        return ControlFailure(code: .badRequest, message: "\(command.name) has no input `\(key)`.", fix: "Use only these flags: \(known.isEmpty ? "(none)" : known), --json, --format. Usage: \(command.usage)")
    }
}

extension CommandInput {
    /// The commands whose `--out` writes the PNG of the response to a file.
    static func writesFile(_ command: Command) -> Bool {
        command.name == "scene.render" || command.name == "page.render"
    }
}
