import Foundation
import LumenComponents
import LumenStore

/// The decoders of the page commands.
extension Decoders {
    /// `page.get`: input `key` (optional). Builds `.getPage(key:)`; no `key` lists every page.
    /// - Throws: `.badRequest` for a `key` that is not `<library id>/<category id>`.
    static func pageGet(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "page.get", allowed: ["key"])
        guard let key = try input.string("key") else { return .getPage(key: nil) }
        return .getPage(key: try checkedKey(key, command: "page.get"))
    }

    /// `page.show`: input `key` (required). Builds `.showPage(key:)`.
    static func pageShow(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "page.show", allowed: ["key"])
        return .showPage(key: try checkedKey(try input.requiredString("key"), command: "page.show"))
    }

    /// `page.render`: inputs `key` (required) and `maxEdge` (16 to 4096, default 1024). Builds `.renderPage(key:maxEdge:)`.
    /// `out` is a CLI flag that writes the PNG to a file; the caller handles it.
    static func pageRender(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "page.render", allowed: ["key", "maxEdge", "out"])
        let key = try checkedKey(try input.requiredString("key"), command: "page.render")
        return .renderPage(key: key, maxEdge: try input.int("maxEdge", in: 16...4096) ?? 1024)
    }

    private static func checkedKey(_ key: String, command: String) throws(ControlFailure) -> String {
        guard PageKey.parse(key) != nil else {
            throw Input.failure(command, "Input `key` of \(command) is not a page key: \"\(key)\".", "Write `key` as library/category, with lowercase letters, digits and `-`. Call page.get with no key to list the keys.")
        }
        return key
    }
}
