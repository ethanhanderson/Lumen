import Foundation

/// The folders the tool reads and writes.
public struct AppFolders: Sendable {
    /// The app folder (`LumenApp` in the repository).
    public var app: URL
    /// The engine package (`LumenEngine`, next to the app folder).
    public var engine: URL
    /// `Libraries` in the app folder, or the folder in `LUMEN_LIBRARIES_ROOT`.
    public var libraries: URL

    public init(app: URL, engine: URL, libraries: URL? = nil) {
        self.app = app
        self.engine = engine
        self.libraries = libraries ?? app.appending(path: "Libraries")
    }

    /// The app folder holds this package (`Tools/SceneLibrary`), so the default is found from this source file.
    /// The engine package is next to the app folder.
    public static func located(app: URL? = nil, engine: URL? = nil) -> AppFolders {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let appFolder = app ?? root
        var libraries: URL?
        if let path = ProcessInfo.processInfo.environment[librariesRootVariable], !path.isEmpty {
            libraries = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return AppFolders(app: appFolder, engine: engine ?? appFolder.deletingLastPathComponent().appending(path: "LumenEngine"),
                          libraries: libraries)
    }

    // MARK: Library layout (the only place that knows it)
    //
    // `Libraries/<folder>/folder.json` and `Libraries/<folder>/<library id>/{library.json, categories/, assets/}`.

    /// The environment variable that replaces the `Libraries` folder, so the tool and its tests can run on a copy.
    public static let librariesRootVariable = "LUMEN_LIBRARIES_ROOT"

    /// The folder of each library that this tool writes, for a library that is not on disk yet.
    static let defaultFolders = ["examples": "examples", "ncbf-brand": "ncbf", "ncbf-live": "ncbf", "ncbf-sermons": "ncbf"]

    /// Every library folder on disk (`Libraries/*/*/library.json`), sorted by path.
    public func libraryFolders() -> [URL] {
        let manager = FileManager.default
        let groups = ((try? manager.contentsOfDirectory(atPath: libraries.path)) ?? []).sorted()
        return groups.flatMap { group -> [URL] in
            let names = ((try? manager.contentsOfDirectory(atPath: libraries.appending(path: group).path)) ?? []).sorted()
            return names.map { libraries.appending(path: "\(group)/\($0)") }
                .filter { manager.fileExists(atPath: $0.appending(path: "library.json").path) }
        }
    }

    /// The folder of the library `id`: where it is on disk, else where the tool writes it.
    public func libraryFolder(id: String) -> URL {
        libraryFolders().first { $0.lastPathComponent == id }
            ?? libraries.appending(path: "\(Self.defaultFolders[id] ?? id)/\(id)")
    }

    public func libraryAssets(id: String) -> URL { Self.assets(in: libraryFolder(id: id)) }

    /// The id of the library that holds the scene file (`<library>/categories/<category>/scenes/<file>`).
    public static func libraryID(ofScene file: URL) -> String {
        var folder = file
        for _ in 0..<4 { folder.deleteLastPathComponent() }
        return folder.lastPathComponent
    }

    static func assets(in library: URL) -> URL { library.appending(path: "assets") }

    public func scene(library: String, category: String, id: String) -> URL {
        libraryFolder(id: library).appending(path: "categories/\(category)/scenes/\(id)\(SceneFile.suffix)")
    }

    public func category(library: String, _ category: String) -> URL {
        libraryFolder(id: library).appending(path: "categories/\(category)/category.json")
    }

    /// The scene file `id` and the asset folder of the library that holds it. Nil when no library has it.
    public func findScene(id: String) -> (assets: URL, file: URL)? {
        for library in libraryFolders() {
            if let file = sceneFiles(in: library).first(where: { $0.lastPathComponent == "\(id)\(SceneFile.suffix)" }) {
                return (Self.assets(in: library), file)
            }
        }
        return nil
    }
}

/// The files a job wants on disk. `check` compares them with the disk; `apply` writes only what differs.
public struct FilePlan: Sendable {
    public private(set) var writes: [(url: URL, data: Data)] = []
    public private(set) var removals: [URL] = []

    public init() {}

    public mutating func write(_ url: URL, text: String) {
        write(url, data: Data(text.utf8))
    }

    public mutating func write(_ url: URL, json: JSON) {
        write(url, text: JSONText.file(json))
    }

    public mutating func write(_ url: URL, data: Data) {
        writes.removeAll { $0.url == url }
        writes.append((url, data))
    }

    public mutating func copy(_ source: URL, to target: URL) throws {
        write(target, data: try Data(contentsOf: source))
    }

    /// A file or folder to remove. Missing items are skipped.
    public mutating func remove(_ url: URL) {
        removals.append(url)
    }

    /// The planned changes that the disk does not have yet, as paths.
    public func pending() -> [URL] {
        let changed = writes.filter { (try? Data(contentsOf: $0.url)) != $0.data }.map(\.url)
        let removed = removals.filter { FileManager.default.fileExists(atPath: $0.path) }
        return changed + removed
    }

    /// Writes what differs and removes what is planned for removal. Returns the paths it changed.
    @discardableResult
    public func apply() throws -> [URL] {
        let changes = pending()
        let manager = FileManager.default
        for (url, data) in writes where changes.contains(url) {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        for url in removals where manager.fileExists(atPath: url.path) {
            try manager.removeItem(at: url)
        }
        return changes
    }
}

/// Rules for scene files that every job follows.
public enum SceneFile {
    public static let suffix = ".lumen.json"

    /// Top-level keys of a scene file, in the order the file lists them. Other keys follow, sorted.
    static let order = ["schemaVersion", "id", "meta", "canvas", "assets", "root", "timeline", "export"]

    public static func ordered(_ document: JSONObject) -> JSONObject {
        var result = JSONObject()
        for key in order { if let value = document[key] { result[key] = value } }
        for key in document.keys.filter({ !order.contains($0) }).sorted(by: { Array($0.unicodeScalars.map(\.value)).lexicographicallyPrecedes($1.unicodeScalars.map(\.value)) }) {
            result[key] = document[key]
        }
        return result
    }

    public static func read(_ url: URL) throws -> JSONObject {
        guard let object = try JSONText.parse(contentsOf: url).object else {
            throw ToolError("\(url.path) is not a JSON object")
        }
        return object
    }

    /// Every node of a scene tree, depth first, parents before children.
    public static func nodes(_ root: JSON) -> [JSONObject] {
        guard let node = root.object else { return [] }
        return [node] + (node["children"]?.array ?? []).flatMap(nodes)
    }

    /// A copy of the tree with the node `id` changed by `change`. A node that is not found leaves the tree as it is.
    static func edit(_ node: JSON, id: String, _ change: (inout JSONObject) -> Void) -> JSON {
        guard var object = node.object else { return node }
        if object["id"]?.string == id { change(&object) }
        if let children = object["children"]?.array { object["children"] = .array(children.map { edit($0, id: id, change) }) }
        return .object(object)
    }

    public static func node(id: String, in root: JSON) -> JSONObject? {
        nodes(root).first { $0["id"]?.string == id }
    }

    /// A node: `type`, `id`, `props`, then `children` when it has any.
    public static func node(_ type: String, _ id: String, _ props: JSONObject = [:], children: [JSON]? = nil) -> JSON {
        var node: JSONObject = ["type": .string(type), "id": .string(id), "props": .object(props)]
        if let children { node["children"] = .array(children) }
        return .object(node)
    }
}

/// A category manifest with its `scenes` list changed. The other keys keep their place.
func categoryManifest(_ url: URL, scenes: (inout [String]) -> Void) throws -> JSON {
    var manifest = try SceneFile.read(url)
    var list = (manifest["scenes"]?.array ?? []).compactMap(\.string)
    scenes(&list)
    manifest["scenes"] = .array(list.map(JSON.string))
    return .object(manifest)
}

public struct ToolError: Error, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// Every scene file under `<library>/categories/*/scenes/`.
func sceneFiles(in library: URL) -> [URL] {
    let categories = library.appending(path: "categories")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: categories.path)) ?? []
    return names.sorted().flatMap { name -> [URL] in
        let scenes = categories.appending(path: "\(name)/scenes")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: scenes.path)) ?? []
        return files.filter { $0.hasSuffix(SceneFile.suffix) }.sorted().map { scenes.appending(path: $0) }
    }
}
