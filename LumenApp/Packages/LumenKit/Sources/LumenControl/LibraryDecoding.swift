import Foundation
import LumenComponents
import LumenStore

/// The decoders of the folder and library commands (`folder.set`, `folder.delete`, `folder.export`, `library.create`, `library.organize`).
extension Decoders {
    /// `folder.set`: inputs `id` and `name` (required), `summary`, `symbol`, `order`. Builds `.library(.folderSet)` with the whole manifest.
    /// - Throws: `.badRequest` for an `id` that is not lowercase letters, digits and `-`.
    static func folderSet(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "folder.set", allowed: ["id", "name", "summary", "symbol", "order"])
        let manifest = FolderManifest(
            id: try validID(try input.requiredString("id"), key: "id", command: "folder.set"), name: try input.requiredString("name"),
            summary: try input.string("summary"), symbol: try input.string("symbol"), order: try input.int("order", in: -1_000_000...1_000_000))
        return .library(.folderSet(manifest))
    }

    /// `folder.delete`: input `id` (required).
    static func folderDelete(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "folder.delete", allowed: ["id"])
        return .library(.folderDelete(id: try validID(try input.requiredString("id"), key: "id", command: "folder.delete")))
    }

    /// `folder.export`: inputs `id` and `path` (required): the directory that will hold `folder.json`.
    static func folderExport(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "folder.export", allowed: ["id", "path"])
        return .library(.folderExport(id: try validID(try input.requiredString("id"), key: "id", command: "folder.export"), path: RequestLimits.absolutePath(try input.requiredString("path"))))
    }

    /// `library.create`: inputs `id`, `name` and `path` (required), `folder`, `summary`, `symbol`, `order`. The library gets `assets: "assets"`.
    static func libraryCreate(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "library.create", allowed: ["id", "name", "folder", "summary", "symbol", "order", "path"])
        let manifest = LibraryManifest(
            id: try validID(try input.requiredString("id"), key: "id", command: "library.create"), name: try input.requiredString("name"),
            summary: try input.string("summary"), symbol: try input.string("symbol"), categories: [], assets: "assets",
            order: try input.int("order", in: -1_000_000...1_000_000))
        let folder = try optionalID(input, "folder", command: "library.create")
        return .library(.create(manifest: manifest, folder: folder, path: RequestLimits.absolutePath(try input.requiredString("path"))))
    }

    /// `library.organize`: `action` is `movePage` (`page`, `to`, optional `index`), `deletePage` (`page`), `delete` (`id`) or `setFolder` (`id`, optional `folder`).
    static func libraryOrganize(_ value: JSONValue) throws(ControlFailure) -> ControlRequest {
        let input = try Input(value, command: "library.organize", allowed: ["action", "page", "to", "index", "id", "folder"])
        switch try input.requiredString("action") {
        case "movePage":
            return .library(.organize(.movePage(
                key: try pageKey(input, command: "library.organize"), to: try validID(try required(input, "to", "movePage"), key: "to", command: "library.organize"),
                index: try input.int("index", in: 0...Int(Int32.max)))))
        case "deletePage":
            return .library(.organize(.deletePage(key: try pageKey(input, command: "library.organize"))))
        case "delete":
            return .library(.organize(.deleteLibrary(id: try validID(try required(input, "id", "delete"), key: "id", command: "library.organize"))))
        case "setFolder":
            let folder = try optionalID(input, "folder", command: "library.organize")
            return .library(.organize(.setFolder(id: try validID(try required(input, "id", "setFolder"), key: "id", command: "library.organize"), folder: folder)))
        case let other:
            throw Input.failure("library.organize", "Input `action` of library.organize is \"\(other)\".", "Send `action` as movePage, deletePage, delete or setFolder.")
        }
    }

    private static func required(_ input: Input, _ key: String, _ action: String) throws(ControlFailure) -> String {
        guard let text = try input.string(key) else {
            throw Input.failure("library.organize", "Input `\(key)` of library.organize is required for \(action).", "Send `\(key)` with the value for \(action).")
        }
        return text
    }

    private static func pageKey(_ input: Input, command: String) throws(ControlFailure) -> String {
        let key = try required(input, "page", "this action")
        guard PageKey.parse(key) != nil else {
            throw Input.failure(command, "Input `page` of \(command) is not a page key: \"\(key)\".", "Write `page` as library/category, with lowercase letters, digits and `-`. Call page.get with no key to list the keys.")
        }
        return key
    }

    private static func validID(_ id: String, key: String, command: String) throws(ControlFailure) -> String {
        guard LibraryLoader.isValidID(id) else {
            throw Input.failure(command, "Input `\(key)` of \(command) is not a valid id: \"\(id)\".", "Use lowercase letters, digits and `-`, starting with a letter or a digit.")
        }
        return id
    }
}

extension Decoders {
    private static func optionalID(_ input: Input, _ key: String, command: String) throws(ControlFailure) -> String? {
        guard let text = try input.string(key) else { return nil }
        guard LibraryLoader.isValidID(text) else {
            throw Input.failure(command, "Input `\(key)` of \(command) is not a valid id: \"\(text)\".", "Use lowercase letters, digits and `-`, starting with a letter or a digit.")
        }
        return text
    }
}
