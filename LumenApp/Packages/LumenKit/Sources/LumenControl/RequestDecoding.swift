import Foundation
import LumenComponents
import LumenEdit
import LumenStore

/// One command input object with typed, checked reads. Every bad value is `ControlFailure(.badRequest)` whose
/// `fix` names the field.
///
/// A command input comes from an agent (JSON values) or from the CLI (flag values, which can be strings). So a number
/// accepts a whole number or a string of digits, a boolean accepts `true`/`false` or the strings, and a list of strings
/// accepts an array or one comma-separated string.
struct Input {
    private let command: String
    private let fields: [String: JSONValue]

    /// - Throws: `.badRequest` when `value` is not an object or has a key that is not in `allowed`.
    init(_ value: JSONValue, command: String, allowed: Set<String>) throws(ControlFailure) {
        guard case .object(let fields) = value else {
            throw Input.failure(command, "The input of \(command) must be a JSON object.", "Send an object with the keys: \(allowed.sorted().joined(separator: ", ")).")
        }
        let unknown = Set(fields.keys).subtracting(allowed)
        if let key = unknown.sorted().first {
            throw Input.failure(command, "\(command) has no input `\(key)`.", "Use only these keys: \(allowed.sorted().joined(separator: ", ")).")
        }
        self.command = command
        self.fields = fields
    }

    static func failure(_ command: String, _ message: String, _ fix: String) -> ControlFailure {
        ControlFailure(code: .badRequest, message: message, fix: fix)
    }

    private func bad(_ key: String, _ expected: String) -> ControlFailure {
        Input.failure(command, "Input `\(key)` of \(command) must be \(expected).", "Send `\(key)` as \(expected).")
    }

    /// The value of `key`; nil when the key is missing or null.
    private func value(_ key: String) -> JSONValue? {
        guard let value = fields[key], value != .null else { return nil }
        return value
    }

    func string(_ key: String) throws(ControlFailure) -> String? {
        guard let value = value(key) else { return nil }
        guard case .string(let text) = value else { throw bad(key, "a string") }
        return text
    }

    func requiredString(_ key: String) throws(ControlFailure) -> String {
        guard let text = try string(key) else { throw bad(key, "a string (required)") }
        return text
    }

    func int(_ key: String) throws(ControlFailure) -> Int? {
        guard let value = value(key) else { return nil }
        switch value {
        case .number(let number) where number.rounded() == number && abs(number) < 1e15:
            return Int(number)
        case .string(let text):
            guard let parsed = Int(text) else { throw bad(key, "a whole number") }
            return parsed
        default:
            throw bad(key, "a whole number")
        }
    }

    func double(_ key: String) throws(ControlFailure) -> Double? {
        guard let value = value(key) else { return nil }
        switch value {
        case .number(let number) where number.isFinite:
            return number
        case .string(let text):
            guard let parsed = Double(text), parsed.isFinite else { throw bad(key, "a number") }
            return parsed
        default:
            throw bad(key, "a number")
        }
    }

    func bool(_ key: String) throws(ControlFailure) -> Bool? {
        guard let value = value(key) else { return nil }
        switch value {
        case .bool(let flag): return flag
        case .string("true"): return true
        case .string("false"): return false
        default: throw bad(key, "true or false")
        }
    }

    func strings(_ key: String) throws(ControlFailure) -> [String]? {
        guard let value = value(key) else { return nil }
        switch value {
        case .string(let text):
            return text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        case .array(let items):
            var result: [String] = []
            for item in items {
                guard case .string(let text) = item else { throw bad(key, "a list of strings") }
                result.append(text)
            }
            return result
        default:
            throw bad(key, "a list of strings")
        }
    }

    func requiredStrings(_ key: String) throws(ControlFailure) -> [String] {
        guard let list = try strings(key) else { throw bad(key, "a list of strings (required)") }
        return list
    }

    func ref(_ key: String) throws(ControlFailure) -> SceneRef {
        let text = try requiredString(key)
        guard let ref = SceneRef(text) else {
            throw Input.failure(command, "Input `\(key)` of \(command) is not a scene address: \"\(text)\".", "Write `\(key)` as library/scene, with lowercase letters, digits and `-`. Find refs with scene.find.")
        }
        return ref
    }

    func digest(_ key: String) throws(ControlFailure) -> SceneDigest {
        let text = try requiredString(key)
        return try Input.digest(text, key: key, command: command)
    }

    static func digest(_ text: String, key: String, command: String) throws(ControlFailure) -> SceneDigest {
        let digest: SceneDigest? = try? JSONDecoder().decode(SceneDigest.self, from: JSONEncoder().encode(text))
        guard let digest else {
            throw failure(command, "Input `\(key)` of \(command) is not a digest: \"\(text)\".", "Send the 16 lowercase hex characters from scene.get or from the last edit report.")
        }
        return digest
    }

    /// The raw value of `key`, for a nested object that a decoder reads itself.
    func raw(_ key: String) -> JSONValue? { value(key) }

    func requiredRaw(_ key: String, _ expected: String) throws(ControlFailure) -> JSONValue {
        guard let raw = value(key) else { throw bad(key, "\(expected) (required)") }
        return raw
    }

    /// Reads `key` as a value of type `T` through its `Codable` form.
    func decoded<T: Decodable>(_ key: String, as type: T.Type, expected: String) throws(ControlFailure) -> T {
        try Input.convert(try requiredRaw(key, expected), to: type, what: "Input `\(key)` of \(command)", command: command)
    }

    /// Converts a JSON value to `T` through its `Codable` form.
    static func convert<T: Decodable>(_ value: JSONValue, to type: T.Type, what: String, command: String) throws(ControlFailure) -> T {
        let data: Data
        do { data = try JSONEncoder().encode(value) } catch {
            throw failure(command, "\(what) cannot be read as JSON.", "Send finite numbers and valid JSON values.")
        }
        do { return try SceneStore.decoder().decode(type, from: data) } catch {
            throw failure(command, "\(what) is not valid: \(Input.describe(error)).", "Match the form in the input schema of \(command), then send it again.")
        }
    }

    static func describe(_ error: any Error) -> String {
        guard let decoding = error as? DecodingError else { return error.localizedDescription }
        switch decoding {
        case .keyNotFound(let key, _): return "key `\(key.stringValue)` is missing"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        @unknown default: return decoding.localizedDescription
        }
    }

    /// An optional whole number that must lie in `range` when given.
    func int(_ key: String, in range: ClosedRange<Int>) throws(ControlFailure) -> Int? {
        guard let number = try int(key) else { return nil }
        guard range.contains(number) else {
            throw Input.failure(command, "Input `\(key)` of \(command) is \(number), outside \(range.lowerBound) to \(range.upperBound).", "Send `\(key)` from \(range.lowerBound) to \(range.upperBound).")
        }
        return number
    }
}

/// One decode function per command: it builds the `ControlRequest` from the input object.
enum Decoders {
    static func status(_ input: JSONValue) throws(ControlFailure) -> ControlRequest {
        _ = try Input(input, command: "status", allowed: [])
        return .status
    }

    static func sceneFind(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.find", allowed: ["library", "category", "kind", "tag", "text", "usesComponent", "limit", "offset"])
        var query = SceneQuery()
        query.library = try input.string("library")
        query.category = try input.string("category")
        query.tag = try input.string("tag")
        query.text = try input.string("text")
        query.usesComponent = try input.string("usesComponent")
        if let text = try input.string("kind") {
            guard let kind = SceneMeta.Kind(rawValue: text) else {
                let all = SceneMeta.Kind.allCases.map(\.rawValue).joined(separator: ", ")
                throw Input.failure("scene.find", "Input `kind` of scene.find is \"\(text)\".", "Send `kind` as one of: \(all).")
            }
            query.kind = kind
        }
        query.limit = try input.int("limit", in: 1...500) ?? query.limit
        query.offset = try input.int("offset", in: 0...Int(Int32.max)) ?? query.offset
        return .findScenes(query)
    }

    static func sceneGet(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.get", allowed: ["ref", "detail", "under", "depth", "limit"])
        let ref = try input.ref("ref")
        var detail = OutlineDetail.concise
        if let text = try input.string("detail") {
            guard let parsed = OutlineDetail(rawValue: text) else {
                throw Input.failure("scene.get", "Input `detail` of scene.get is \"\(text)\".", "Send `detail` as concise or detailed.")
            }
            detail = parsed
        }
        let depth = try input.int("depth", in: 0...100_000)
        let limit = try input.int("limit", in: 1...2000) ?? 200
        return .getScene(ref: ref, detail: detail, under: try input.string("under"), depth: depth, limit: limit)
    }

    static func sceneNodes(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.nodes", allowed: ["ref", "ids"])
        return .getNodes(ref: try input.ref("ref"), ids: try RequestLimits.uniqueNodeIDs(try input.requiredStrings("ids")))
    }

    static func componentsDescribe(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "components.describe", allowed: ["types"])
        let types = try input.strings("types")
        return .describeComponents(types: types?.isEmpty == true ? nil : types)
    }

    static func sceneEdit(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.edit", allowed: ["ref", "label", "expectedDigest", "ops", "dryRun"])
        let ref = try input.ref("ref")
        let ops = try operations(input, command: "scene.edit")
        let label = try input.requiredString("label")
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Input.failure("scene.edit", "Input `label` of scene.edit is empty.", "Send `label` with a short name for the undo step, such as \"Retitle\".")
        }
        let edit = SceneEdit(label: label, expectedDigest: try input.digest("expectedDigest"), ops: ops)
        return .editScene(ref: ref, edit: edit, dryRun: try input.bool("dryRun") ?? false)
    }

    /// The `ops` array: 1 to `SceneEdit.maxOps` flat operation objects.
    private static func operations(_ input: Input, command: String, allowEmpty: Bool = false) throws(ControlFailure) -> [SceneOp] {
        guard case .array(let items) = try input.requiredRaw("ops", "an array of operations") else {
            throw Input.failure(command, "Input `ops` of \(command) must be an array of operations.", "Send `ops` as [{\"op\":\"setProps\",...}].")
        }
        guard ((allowEmpty ? 0 : 1)...SceneEdit.maxOps).contains(items.count) else {
            throw Input.failure(command, "Input `ops` of \(command) has \(items.count) operations.", "Send \(allowEmpty ? 0 : 1) to \(SceneEdit.maxOps) operations; split a larger batch.")
        }
        var ops: [SceneOp] = []
        for (index, item) in items.enumerated() {
            ops.append(try Input.convert(item, to: SceneOp.self, what: "Operation \(index) of \(command)", command: command))
        }
        return ops
    }

    static func sceneCreate(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.create", allowed: ["library", "category", "id", "name", "from", "ops"])
        let source = try createSource(try input.requiredRaw("from", "an object"))
        var ops: [SceneOp]?
        if input.raw("ops") != nil { ops = try operations(input, command: "scene.create", allowEmpty: true) }
        return .createScene(CreateScene(
            library: try input.requiredString("library"), category: try input.requiredString("category"),
            id: try input.requiredString("id"), name: try input.requiredString("name"), from: source, ops: ops))
    }

    /// `{"blank":{width,height,kind}}`, `{"duplicate":"library/scene"}`, `{"link":"library/scene"}` or `{"document":{...}}`.
    private static func createSource(_ value: JSONValue) throws(ControlFailure) -> CreateScene.Source {
        let fix = "Send `from` as {\"blank\":{\"width\":1920,\"height\":1080,\"kind\":\"still\"}}, {\"duplicate\":\"library/scene\"}, {\"link\":\"library/scene\"} or {\"document\":{...}}."
        guard case .object(let fields) = value, fields.count == 1, let (key, body) = fields.first else {
            throw Input.failure("scene.create", "Input `from` of scene.create must be an object with exactly one key.", fix)
        }
        switch key {
        case "blank":
            let blank = try Input.convert(body, to: BlankInput.self, what: "Input `from.blank` of scene.create", command: "scene.create")
            return .blank(width: blank.width, height: blank.height, kind: blank.kind)
        case "duplicate":
            guard case .string(let text) = body, let ref = SceneRef(text) else {
                throw Input.failure("scene.create", "Input `from.duplicate` of scene.create is not a scene address.", fix)
            }
            return .duplicate(ref)
        case "link":
            guard case .string(let text) = body, let ref = SceneRef(text) else {
                throw Input.failure("scene.create", "Input `from.link` of scene.create is not a scene address.", fix)
            }
            return .link(ref)
        case "document":
            return .document(try Input.convert(body, to: SceneDocument.self, what: "Input `from.document` of scene.create", command: "scene.create"))
        default:
            throw Input.failure("scene.create", "Input `from` of scene.create has the unknown key `\(key)`.", fix)
        }
    }

    private struct BlankInput: Decodable {
        var width: Int
        var height: Int
        var kind: SceneMeta.Kind
    }

    static func sceneOpen(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.open", allowed: ["ref"])
        return .openScene(try input.ref("ref"))
    }

    static func sceneRender(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        // `out` is a CLI flag that writes the PNG to a file; the caller handles it.
        let input = try Input(value, command: "scene.render", allowed: ["ref", "time", "maxEdge", "out"])
        let edge = try input.int("maxEdge", in: 16...4096) ?? 1024
        return .render(ref: try input.ref("ref"), time: try input.double("time"), maxEdge: edge)
    }

    static func sceneHistory(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.history", allowed: ["ref", "limit"])
        return .history(ref: try input.ref("ref"), limit: try input.int("limit", in: 1...1000) ?? 20)
    }

    static func sceneUndo(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.undo", allowed: ["ref", "expectedDigest", "revision"])
        return .undo(ref: try input.ref("ref"), expectedDigest: try input.digest("expectedDigest"), revision: try input.int("revision", in: 1...Int(Int32.max)))
    }

    static func sceneOrganize(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "scene.organize", allowed: ["action", "ref", "category", "index"])
        let ref = try input.ref("ref")
        switch try input.requiredString("action") {
        case "delete":
            return .organize(.delete(ref))
        case "unlink":
            return .organize(.unlink(ref))
        case "move":
            guard let category = try input.string("category") else {
                throw Input.failure("scene.organize", "Input `category` of scene.organize is required for move.", "Send `category` with the target category id.")
            }
            return .organize(.move(ref, category: category, index: try input.int("index", in: 0...Int(Int32.max))))
        case let other:
            throw Input.failure("scene.organize", "Input `action` of scene.organize is \"\(other)\".", "Send `action` as move, delete or unlink.")
        }
    }

    static func libraryImport(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "library.import", allowed: ["path"])
        return .library(.importFolder(path: RequestLimits.absolutePath(try input.requiredString("path")), generatedScenes: [:]))
    }

    static func libraryExport(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "library.export", allowed: ["id", "path", "canonical"])
        return .library(.export(id: try input.requiredString("id"), path: RequestLimits.absolutePath(try input.requiredString("path")), canonical: try input.bool("canonical") ?? false))
    }

    static func libraryStatus(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "library.status", allowed: ["id", "path"])
        switch (try input.string("id"), try input.string("path")) {
        case (nil, nil): return .library(.status)
        case (let id?, let path?): return .library(.drift(id: id, path: RequestLimits.absolutePath(path)))
        default:
            throw Input.failure("library.status", "library.status needs `id` and `path` together, or neither.", "Send both `id` and `path` to list drift, or no input to list the libraries.")
        }
    }
}

/// Size limits that the decoders and the handlers both apply.
enum RequestLimits {
    /// The most node ids of one `scene.nodes` call.
    static let maxNodeIDs = 50

    /// The ids without duplicates, in first-seen order.
    /// - Throws: `.badRequest` when more than `maxNodeIDs` distinct ids remain.
    static func uniqueNodeIDs(_ ids: [String]) throws(ControlFailure) -> [String] {
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        guard unique.count <= maxNodeIDs else {
            throw ControlFailure(code: .badRequest, message: "scene.nodes got \(unique.count) distinct ids; the limit is \(maxNodeIDs).", fix: "Split the call into calls of at most \(maxNodeIDs) ids.")
        }
        return unique
    }

    /// An absolute, tidy path: `~` expands to the home folder and a relative path starts at the current folder.
    static func absolutePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }
}
