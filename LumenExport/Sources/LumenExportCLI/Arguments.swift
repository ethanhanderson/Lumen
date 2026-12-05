import Foundation
import LumenEngine
import LumenExport

/// One JSON line on standard output: the event stream that scripts read.
func emit(_ payload: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(payload), let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
    FileHandle.standardOutput.write(data + Data([0x0A]))
}

/// Prints an error event and exits with `code`.
func fail(_ message: String, code: Int32) -> Never {
    emit(["event": "error", "message": message])
    exit(code)
}

/// `<command> --key value ... --flag`. A token that starts with `--` and has no value after it is a flag.
struct Arguments {
    var command: String
    var values: [String: String] = [:]
    var flags: Set<String> = []
    /// Every value of a flag in order, for flags that repeat (`--set`).
    var lists: [String: [String]] = [:]

    init(_ raw: [String]) {
        command = raw.dropFirst().first ?? ""
        var index = 2
        while index < raw.count {
            let token = raw[index]
            if token.hasPrefix("--"), index + 1 < raw.count, !raw[index + 1].hasPrefix("--") {
                values[String(token.dropFirst(2))] = raw[index + 1]
                lists[String(token.dropFirst(2)), default: []].append(raw[index + 1])
                index += 2
            } else {
                flags.insert(String(token.dropFirst(2)))
                index += 1
            }
        }
    }

    func url(_ key: String) -> URL? { values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }

    func int(_ key: String) -> Int? {
        guard let text = values[key] else { return nil }
        guard let value = Int(text) else { fail("--\(key) expects an integer, got \(text)", code: 1) }
        return value
    }

    func double(_ key: String) -> Double? {
        guard let text = values[key] else { return nil }
        guard let value = Double(text) else { fail("--\(key) expects a number, got \(text)", code: 1) }
        return value
    }

    /// Seconds from `42`, `42.5`, `mm:ss`, or `hh:mm:ss`.
    func seconds(_ key: String) -> Double? {
        guard let text = values[key] else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(where: { $0 == nil || $0! < 0 }) else {
            fail("--\(key) expects seconds, mm:ss, or hh:mm:ss, got \(text)", code: 1)
        }
        return parts.reduce(0) { $0 * 60 + $1! }
    }

    func choice<T: RawRepresentable>(_ key: String, _ type: T.Type) -> T? where T.RawValue == String {
        guard let text = values[key] else { return nil }
        guard let value = T(rawValue: text) else { fail("--\(key) does not accept \(text)", code: 1) }
        return value
    }

    /// `--hide a,b,c` as a list of node ids.
    var hidden: [String] {
        (values["hide"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

extension Arguments {
    /// `--set <nodeID>.<prop>=<json value or bare string>`, repeatable. Without a `.` the prop belongs to the root node.
    var sceneEdits: [SceneEdit] {
        (lists["set"] ?? []).map { item in
            guard let equals = item.firstIndex(of: "="), equals != item.startIndex else {
                fail("--set expects <nodeID>.<prop>=<value>, got \(item)", code: 1)
            }
            let target = String(item[..<equals]), text = String(item[item.index(after: equals)...])
            let value = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
            guard let dot = target.firstIndex(of: ".") else { return SceneEdit(name: target, value: value, nodeID: nil) }
            return SceneEdit(name: String(target[target.index(after: dot)...]), value: value, nodeID: String(target[..<dot]))
        }
    }
}
