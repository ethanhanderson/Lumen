import Foundation
import LumenComponents
import LumenEdit

// The values that leave the store. All are Sendable snapshots: no `@Model` object leaves `SceneDatabase`
// (I-APP-DB-1).

/// The address of one scene: `<library id>/<scene id>` (a scene id is unique in its library, I-APP-SCN-4).
/// Wire form: ONE JSON string, `"library/scene"` (the `description`), not an object.
public struct SceneRef: Hashable, Codable, Sendable, CustomStringConvertible {
    public var library: String
    public var scene: String

    public init(library: String, scene: String) {
        self.library = library
        self.scene = scene
    }

    /// Parses `<library id>/<scene id>`.
    /// - Ensures: nil unless both parts pass `LibraryLoader.isValidID`.
    public init?(_ text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, LibraryLoader.isValidID(parts[0]), LibraryLoader.isValidID(parts[1]) else { return nil }
        self.init(library: parts[0], scene: parts[1])
    }

    /// Reads the one-string wire form.
    /// - Throws: `DecodingError.dataCorrupted` when `SceneRef.init?(_:)` returns nil for the string.
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = SceneRef(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A scene ref is <library>/<scene>."))
        }
        self = parsed
    }

    /// Writes the one-string wire form.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var description: String { "\(library)/\(scene)" }
}

/// How a scene came to be. A generated scene is rebuilt from its table, so tools warn before they edit it.
public enum SceneOrigin: Codable, Equatable, Sendable {
    case authored
    /// Built by a `scenelib` generator (I-APP-SCN-5), named here: `thumbnails`, `playlists`, ...
    case generated(by: String)
}

/// Who made a change. Stored with each revision.
public enum EditAuthor: String, Codable, Sendable {
    case user
    case agent
    case generator
    case importer
}

public struct LibrarySummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var symbol: String
    public var order: Int
    public var sceneCount: Int
    /// The id of the folder of design files that holds the library, or nil (I-APP-DB-4). Never part of a scene address.
    public var folderID: String? = nil
}

/// A folder of design files: a name that groups libraries (`folder.json`).
public struct FolderSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String
    public var symbol: String
    public var order: Int
    /// The libraries whose `folderID` is this folder.
    public var libraryCount: Int
}

/// One scene that `SceneDatabase.movePage` moved to another library: the address before and after.
public struct SceneMove: Codable, Equatable, Sendable {
    public var from: SceneRef
    public var to: SceneRef
}

public struct CategorySummary: Codable, Equatable, Sendable, Identifiable {
    /// `<library id>/<category id>`.
    public var id: String
    public var libraryID: String
    public var categoryID: String
    public var name: String
    public var summary: String
    public var symbol: String
    public var media: CategoryManifest.Media
    public var order: Int
    public var sceneCount: Int
}

/// One scene without its document: what a list, a search result, or the sidebar needs.
public struct SceneSummary: Codable, Equatable, Sendable, Identifiable {
    public var ref: SceneRef
    public var categoryID: String
    /// The place of the scene in its category.
    public var order: Int
    public var name: String
    public var summary: String
    public var kind: SceneMeta.Kind
    public var tags: [String]
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double
    public var origin: SceneOrigin
    public var digest: SceneDigest
    /// Starts at 1 and rises by 1 with each stored change.
    public var revision: Int
    public var updatedAt: Date
    /// The component types the scene uses, sorted.
    public var componentTypes: [String]
    /// Every node: children and filters. A stored column: a row written before this count included filters keeps its old
    /// value until the scene is written again (`encodedScenes()` and `scenes(matching:)` return what is stored).
    public var nodeCount: Int
    /// The source of a linked copy (I-APP-LINK-1); nil for a scene that is not a linked copy. Omitted from JSON when nil.
    public var link: SceneRef? = nil

    public var id: String { ref.description }
}

/// One scene with its document and its asset folder.
public struct StoredScene: Equatable, Sendable {
    public var summary: SceneSummary
    public var document: SceneDocument
    /// The folder with `Fonts`, `Shapes`, `Photos`, `Audio` (I-APP-LIB-1). nil when the scene has no assets.
    public var assetDirectory: URL?
}

/// A filter for `SceneDatabase.scenes(matching:)`. Every set field must match.
public struct SceneQuery: Codable, Equatable, Sendable {
    public var library: String?
    public var category: String?
    public var kind: SceneMeta.Kind?
    public var tag: String?
    /// Case-insensitive words; each must be in the scene id, name, summary, or a tag.
    public var text: String?
    public var usesComponent: String?
    public var limit: Int
    public var offset: Int

    public init(library: String? = nil, category: String? = nil, kind: SceneMeta.Kind? = nil, tag: String? = nil, text: String? = nil, usesComponent: String? = nil, limit: Int = 50, offset: Int = 0) {
        self.library = library
        self.category = category
        self.kind = kind
        self.tag = tag
        self.text = text
        self.usesComponent = usesComponent
        self.limit = limit
        self.offset = offset
    }
}

public struct RevisionSummary: Codable, Equatable, Sendable {
    public var revision: Int
    public var digest: SceneDigest
    public var label: String
    public var author: EditAuthor
    public var date: Date
    public var opCount: Int
}

/// A change that another writer made, read from the store history (`SceneDatabase.changes(after:)`).
public struct StoreChange: Codable, Equatable, Sendable {
    /// `moved`: the scene changed category, or only its order in the category changed (the frames of the page change with it).
    /// A consumer re-reads the page for `.moved`.
    public enum Kind: String, Codable, Sendable { case created, changed, deleted, moved }
    public var ref: SceneRef
    public var kind: Kind
    public var digest: SceneDigest?
    public var revision: Int?
}

/// The result of `SceneDatabase.changeSet(after:)`.
public struct ChangeSet: Sendable, Equatable {
    /// The changes after the token, oldest first. Empty when `reset` is true.
    public var changes: [StoreChange]
    /// Pass it back to read only newer changes. Empty when the store has no history yet.
    public var token: Data
    /// True when the token the caller passed has expired (the store dropped that part of its history). Reload everything:
    /// `changes` is empty, and `token` is the newest one.
    public var reset: Bool
    /// True when a library, a category or a folder row changed in the transactions after the token (a folder or library created,
    /// changed, moved into a folder or deleted, a page moved to another library or deleted). The scene rows of such a change are
    /// in `changes` too: a page moved to another library appears as `.deleted` for each old ref and `.created` for each new ref.
    /// A consumer then reads the libraries again. Always false when `reset` is true (the consumer reloads everything).
    public var librariesChanged: Bool

    public init(changes: [StoreChange], token: Data, reset: Bool, librariesChanged: Bool = false) {
        self.changes = changes
        self.token = token
        self.reset = reset
        self.librariesChanged = librariesChanged
    }
}

/// One difference between a library in the store and its folder of files.
public struct LibraryDrift: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case onlyInStore, onlyInFolder, different }
    /// A path relative to the library folder, such as `categories/live/scenes/welcome.lumen.json`.
    public var path: String
    public var kind: Kind
}

public struct ImportReport: Codable, Equatable, Sendable {
    public var library: String
    public var created: Int
    public var updated: Int
    /// Files that need no change; scenes that the store deleted or moved to another category and whose file did not change.
    public var unchanged: Int
    /// Files that could not be read or are not valid, and notes (a category that `library.json` no longer lists).
    public var issues: [String]
    /// Paths relative to the library folder of files that were NOT imported because both the file and the store
    /// changed since the last import or export, including a scene that the store deleted or moved and whose file changed.
    /// The store keeps its version (I-APP-DB-3).
    public var conflicts: [String]
}

public enum StoreError: Error, Equatable, Sendable {
    case notFound(SceneRef)
    case unknownLibrary(String)
    case unknownCategory(String)
    case duplicate(SceneRef)
    case unknownRevision(SceneRef, Int)
    /// The scene changed after the caller read it.
    case conflict(expected: SceneDigest, actual: SceneDigest)
    case invalid([SceneIssue])
    /// Another process holds the writer lock (I-APP-DB-2). `pid` is 0 when it is not known.
    case locked(pid: Int32)
    /// The store was opened as a reader.
    case readOnly
    /// `SceneDatabase.close()` ran. The database accepts no more calls.
    case closed
    /// `scenes(matching:)` got a `limit` or an `offset` out of range. The text says which.
    case badQuery(String)
    /// No folder of design files has this id.
    case unknownFolder(String)
    /// A folder or library id that fails `LibraryLoader.isValidID`.
    case invalidID(String)
    /// `deleteFolder`: these libraries still name the folder.
    case folderInUse(folder: String, libraries: [String])
    /// `createLibrary`: a library with this id exists already.
    case libraryExists(String)
    /// `deleteLibrary`: the library still has this many categories (pages).
    case libraryNotEmpty(library: String, categories: Int)
    /// `movePage`: the target library has a category with this id already (`<target library>/<category>`).
    case pageExists(String)
    /// A write that a linked copy does not take (`commit`, `undo`, `revert`, `move` to another library): the copy follows `source`
    /// (I-APP-LINK-1). Unlink the copy, or change the source.
    case linkedCopy(SceneRef, source: SceneRef)
    /// `createLink`: the text says why the link cannot be made (the source is itself a linked copy, or the source is the copy).
    case badLink(String)
    case io(String)
}
