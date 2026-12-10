import Foundation

// Scene libraries: a library folder holds a `library.json`, category folders with a `category.json`
// each, the scene files, and one asset folder for each scene. The engine knows none of this. It gets
// one scene document and one asset folder at a time.
//
//     <library>/library.json
//     <library>/categories/<category>/category.json
//     <library>/categories/<category>/scenes/<scene id>.lumen.json
//     <library>/assets/<scene id>/{Fonts,Shapes,Photos}
//
// The manifests name their children by paths relative to their own folder, in display order.
//
// A folder of design files groups libraries one level higher (I-APP-DB-4). It only groups: a scene address and a page key
// have two parts and never name the folder.
//
//     <folder>/folder.json
//     <folder>/<library id>/library.json   (and `categories/`, `assets/` as above)
//
// A library directly under a root, with no folder, still loads.

/// `folder.json`: a named group of design files (libraries). It lists no child: the folders on disk below it are its libraries.
public struct FolderManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileName = "folder.json"

    public var schemaVersion: Int
    /// Stable id, lowercase letters, digits and `-`. The id of a folder and the id of a library are separate names.
    public var id: String
    /// The name the sidebar shows as the section title.
    public var name: String
    public var summary: String?
    /// An SF Symbols name.
    public var symbol: String?
    /// Sidebar position: lower comes first. Folders without it follow, by name.
    public var order: Int?

    public init(
        schemaVersion: Int = currentSchemaVersion,
        id: String,
        name: String,
        summary: String? = nil,
        symbol: String? = nil,
        order: Int? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.summary = summary
        self.symbol = symbol
        self.order = order
    }
}

/// A folder that `LibraryLoader` found: its manifest and its directory.
public struct LibraryFolder: Identifiable, Equatable, Sendable {
    public var id: String { manifest.id }
    public let manifest: FolderManifest
    public let folder: URL

    public init(manifest: FolderManifest, folder: URL) {
        self.manifest = manifest
        self.folder = folder
    }

    public var name: String { manifest.name }
}

/// `library.json`: a named collection of categories.
public struct LibraryManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileName = "library.json"

    public var schemaVersion: Int
    /// Stable id, lowercase letters, digits and `-`. Part of every scene's composite id.
    public var id: String
    /// The name the sidebar shows as the section title, for example "NCBF".
    public var name: String
    public var summary: String?
    /// An SF Symbols name.
    public var symbol: String?
    /// Relative paths to `category.json` files, in display order.
    public var categories: [String]
    /// Relative path to the folder that holds one asset folder for each scene (`<scene id>/`).
    public var assets: String?
    /// Sidebar position: lower comes first. Libraries without it follow, by name.
    public var order: Int?

    public init(
        schemaVersion: Int = currentSchemaVersion,
        id: String,
        name: String,
        summary: String? = nil,
        symbol: String? = nil,
        categories: [String],
        assets: String? = nil,
        order: Int? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.summary = summary
        self.symbol = symbol
        self.categories = categories
        self.assets = assets
        self.order = order
    }
}

/// `category.json`: an ordered list of scenes of one media type.
public struct CategoryManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let fileName = "category.json"

    /// What the category's scenes export as.
    public enum Media: String, Codable, Sendable, CaseIterable {
        case image
        case video

        /// The scene kind that matches this media.
        public func accepts(_ kind: SceneMeta.Kind) -> Bool {
            switch self {
            case .image: kind == .still
            case .video: kind != .still
            }
        }
    }

    public var schemaVersion: Int
    public var id: String
    public var name: String
    public var summary: String?
    /// An SF Symbols name.
    public var symbol: String?
    public var media: Media
    /// Relative paths to scene files, in display order.
    public var scenes: [String]
    /// The linked copies of the category (I-APP-LINK-1): the scene id of each copy to the ref of its source, `<library>/<scene>`.
    /// nil (no key in the file) when the category has no linked copy, so the file of a category with no copy does not change.
    public var links: [String: String]?

    public init(
        schemaVersion: Int = currentSchemaVersion,
        id: String,
        name: String,
        summary: String? = nil,
        symbol: String? = nil,
        media: Media,
        scenes: [String],
        links: [String: String]? = nil
    ) {
        self.links = links
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.summary = summary
        self.symbol = symbol
        self.media = media
        self.scenes = scenes
    }
}

/// A problem found while a library loads. An error skips the item; a warning loads it.
public struct LibraryIssue: Equatable, Sendable, CustomStringConvertible {
    public enum Severity: String, Sendable {
        case error
        case warning
    }

    public var severity: Severity
    /// The file or folder the issue is about.
    public var path: String
    public var message: String

    public init(_ severity: Severity, path: String, message: String) {
        self.severity = severity
        self.path = path
        self.message = message
    }

    public var description: String { "\(severity.rawValue): \(path): \(message)" }
}

/// One scene of a loaded library.
public struct LibraryScene: Identifiable, Equatable, Sendable {
    /// `<library id>/<category id>/<scene id>`. Stable across launches.
    public let id: String
    public let libraryID: String
    public let categoryID: String
    /// The document `id`. It names the scene's asset folder.
    public let sceneID: String
    /// The scene file, for a scene that `LibraryLoader` read from a folder. nil for a scene that the store holds.
    public let fileURL: URL?
    /// `<library>/<assets>/<scene id>/`, when that folder exists.
    public let assetDirectory: URL?
    public let document: SceneDocument
    /// The scene JSON that the engine reads: the bytes of the file (`LibraryLoader`), or the canonical bytes that the store holds.
    /// The engine load, the preview fingerprint and the export read these bytes, never the file.
    public let encoded: Data
    /// The store digest of the scene (`SceneDigest.value`). nil for a scene that was read from a file.
    public let digest: String?

    public init(
        id: String,
        libraryID: String,
        categoryID: String,
        sceneID: String,
        fileURL: URL?,
        assetDirectory: URL?,
        document: SceneDocument,
        encoded: Data,
        digest: String?
    ) {
        self.id = id
        self.libraryID = libraryID
        self.categoryID = categoryID
        self.sceneID = sceneID
        self.fileURL = fileURL
        self.assetDirectory = assetDirectory
        self.document = document
        self.encoded = encoded
        self.digest = digest
    }

    public var name: String { document.displayName }
    public var kind: SceneMeta.Kind { document.renderKind }
    public var width: Int { document.canvas.width }
    public var height: Int { document.canvas.height }
    public var duration: Double { document.canvas.durationSeconds }
    public var fps: Double { document.canvas.fps }

    public static func compositeID(library: String, category: String, scene: String) -> String {
        "\(library)/\(category)/\(scene)"
    }
}

/// One category of a loaded library.
public struct LibraryCategory: Identifiable, Equatable, Sendable {
    /// `<library id>/<category id>`.
    public let id: String
    public let libraryID: String
    public let manifest: CategoryManifest
    public let scenes: [LibraryScene]

    public init(id: String, libraryID: String, manifest: CategoryManifest, scenes: [LibraryScene]) {
        self.id = id
        self.libraryID = libraryID
        self.manifest = manifest
        self.scenes = scenes
    }

    public var name: String { manifest.name }
    public var summary: String { manifest.summary ?? "" }
    public var symbol: String { manifest.symbol ?? "square.grid.2x2" }
    public var media: CategoryManifest.Media { manifest.media }
}

/// A loaded library: its manifest, its categories, and the issues found while it loaded.
public struct SceneLibrary: Identifiable, Equatable, Sendable {
    public var id: String { manifest.id }
    public let manifest: LibraryManifest
    public let folder: URL
    public let categories: [LibraryCategory]
    public let issues: [LibraryIssue]
    /// The id of the folder of design files that holds this library: the parent directory decides (`FolderManifest`).
    /// nil for a library directly under a root. It is never part of a scene address or a page key.
    public let folderID: String?

    public init(manifest: LibraryManifest, folder: URL, categories: [LibraryCategory], issues: [LibraryIssue], folderID: String? = nil) {
        self.manifest = manifest
        self.folder = folder
        self.categories = categories
        self.issues = issues
        self.folderID = folderID
    }

    public var name: String { manifest.name }
    public var sceneCount: Int { categories.reduce(0) { $0 + $1.scenes.count } }

    public func scene(id: String) -> LibraryScene? {
        for category in categories {
            if let scene = category.scenes.first(where: { $0.id == id }) { return scene }
        }
        return nil
    }
}

/// Reads and checks library folders. Nothing here throws for a bad file: each problem becomes a
/// `LibraryIssue`, and the rest of the library still loads.
public enum LibraryLoader {
    /// Finds the libraries and the folders of design files under `roots`, at two depths.
    /// - A root that holds a `library.json` is a library. A root that holds a `folder.json` is a folder, and each of its
    ///   children that holds a `library.json` is a library in it.
    /// - Else each child of a root is read: a child with a `library.json` is a library with no folder; a child with a
    ///   `folder.json` is a folder, and each of ITS children with a `library.json` is a library in it (I-APP-DB-4).
    /// A library id that was already loaded is skipped with an issue, so the first root wins; the same holds for a folder id.
    /// - Ensures: `libraries` are sorted by `order`, then name; `folders` by `order`, then name. `SceneLibrary.folderID` is the
    ///   id of the folder whose directory holds the library, else nil.
    public static func discover(in roots: [URL]) -> (libraries: [SceneLibrary], folders: [LibraryFolder], issues: [LibraryIssue]) {
        var libraries: [SceneLibrary] = []
        var folders: [LibraryFolder] = []
        var issues: [LibraryIssue] = []
        var seenDirectories = Set<String>()
        for root in roots {
            for (directory, folderID) in candidates(in: root, folders: &folders, issues: &issues) {
                let key = directory.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenDirectories.insert(key).inserted else { continue }
                let (library, found) = load(folder: directory, folderID: folderID)
                issues += found
                guard let library else { continue }
                if let first = libraries.first(where: { $0.id == library.id }) {
                    issues.append(LibraryIssue(.warning, path: directory.path,
                                               message: "Library id \(library.id) is already loaded from \(first.folder.path). This copy is skipped."))
                    continue
                }
                if folderID != nil, directory.lastPathComponent != library.id {
                    issues.append(LibraryIssue(.warning, path: directory.path,
                                               message: "the directory name does not match the library id \(library.id). Name the directory by the id."))
                }
                libraries.append(library)
            }
        }
        libraries.sort { lhs, rhs in orderedBefore(lhs.manifest.order, lhs.name, rhs.manifest.order, rhs.name) }
        folders.sort { lhs, rhs in orderedBefore(lhs.manifest.order, lhs.name, rhs.manifest.order, rhs.name) }
        return (libraries, folders, issues)
    }

    /// Lower `order` first, a missing `order` last, then the name in the Finder order.
    private static func orderedBefore(_ leftOrder: Int?, _ leftName: String, _ rightOrder: Int?, _ rightName: String) -> Bool {
        let left = leftOrder ?? Int.max, right = rightOrder ?? Int.max
        return left != right ? left < right : leftName.localizedStandardCompare(rightName) == .orderedAscending
    }

    /// The library directories of one root, each with the id of its folder, and the folders found on the way (appended to `folders`).
    private static func candidates(in root: URL, folders: inout [LibraryFolder], issues: inout [LibraryIssue]) -> [(URL, String?)] {
        if hasFile(LibraryManifest.fileName, in: root) { return [(root, parentFolderID(of: root))] }
        if let folder = readFolder(in: root, known: &folders, issues: &issues) { return libraryDirectories(in: root).map { ($0, folder.id) } }
        var found: [(URL, String?)] = []
        for child in childDirectories(of: root) {
            if hasFile(LibraryManifest.fileName, in: child) {
                found.append((child, nil))
            } else if let folder = readFolder(in: child, known: &folders, issues: &issues) {
                found += libraryDirectories(in: child).map { ($0, folder.id) }
            }
        }
        return found
    }

    private static func hasFile(_ name: String, in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
    }

    /// The children of `directory` that are folders, sorted by name, hidden files skipped.
    private static func childDirectories(of directory: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return children.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func libraryDirectories(in directory: URL) -> [URL] {
        childDirectories(of: directory).filter { hasFile(LibraryManifest.fileName, in: $0) }
    }

    /// The folder of `directory` when it holds a valid `folder.json`; nil when it holds none or a bad one (an issue says why).
    /// A folder is added to `known` once: a second folder with the same id is skipped with an issue, but its libraries still load.
    private static func readFolder(in directory: URL, known: inout [LibraryFolder], issues: inout [LibraryIssue]) -> LibraryFolder? {
        guard hasFile(FolderManifest.fileName, in: directory) else { return nil }
        guard let manifest = loadFolderManifest(in: directory, issues: &issues) else { return nil }
        let folder = LibraryFolder(manifest: manifest, folder: directory)
        if let first = known.first(where: { $0.id == manifest.id }) {
            if first.folder.resolvingSymlinksInPath().path != directory.resolvingSymlinksInPath().path {
                issues.append(LibraryIssue(.warning, path: directory.path, message: "Folder id \(manifest.id) is already loaded from \(first.folder.path). This copy is skipped."))
            }
            return first
        }
        if directory.lastPathComponent != manifest.id {
            issues.append(LibraryIssue(.warning, path: directory.path, message: "the directory name does not match the folder id \(manifest.id). Name the directory by the id."))
        }
        known.append(folder)
        return folder
    }

    /// `folder.json` of `directory`, checked as `library.json` is. nil with an issue when it cannot be used.
    public static func loadFolderManifest(in directory: URL, issues: inout [LibraryIssue]) -> FolderManifest? {
        let url = directory.appendingPathComponent(FolderManifest.fileName)
        guard let manifest: FolderManifest = decode(url, issues: &issues) else { return nil }
        guard manifest.schemaVersion == FolderManifest.currentSchemaVersion else {
            issues.append(LibraryIssue(.error, path: url.path, message: "schemaVersion \(manifest.schemaVersion) is not supported. Use 1."))
            return nil
        }
        guard isValidID(manifest.id) else {
            issues.append(LibraryIssue(.error, path: url.path, message: "id \"\(manifest.id)\" must use lowercase letters, digits and -."))
            return nil
        }
        if manifest.name.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(LibraryIssue(.warning, path: url.path, message: "name is empty. The id is shown instead."))
        }
        return manifest
    }

    /// The id of the folder that holds the library directory `directory`: the `folder.json` of its parent. nil when the parent has none or a bad one.
    private static func parentFolderID(of directory: URL) -> String? {
        var ignored: [LibraryIssue] = []
        let parent = directory.deletingLastPathComponent()
        guard hasFile(FolderManifest.fileName, in: parent) else { return nil }
        return loadFolderManifest(in: parent, issues: &ignored)?.id
    }

    /// Load one library directory. The folder of the library is the one whose directory is the parent (`SceneLibrary.folderID`).
    /// Returns nil when `library.json` cannot be used at all.
    public static func load(folder: URL) -> (library: SceneLibrary?, issues: [LibraryIssue]) {
        load(folder: folder, folderID: parentFolderID(of: folder))
    }


    static func load(folder: URL, folderID: String?) -> (library: SceneLibrary?, issues: [LibraryIssue]) {
        var issues: [LibraryIssue] = []
        let manifestURL = folder.appendingPathComponent(LibraryManifest.fileName)
        guard let manifest: LibraryManifest = decode(manifestURL, issues: &issues) else { return (nil, issues) }
        guard manifest.schemaVersion == LibraryManifest.currentSchemaVersion else {
            issues.append(LibraryIssue(.error, path: manifestURL.path,
                                       message: "schemaVersion \(manifest.schemaVersion) is not supported. Use 1."))
            return (nil, issues)
        }
        guard isValidID(manifest.id) else {
            issues.append(LibraryIssue(.error, path: manifestURL.path,
                                       message: "id \"\(manifest.id)\" must use lowercase letters, digits and -."))
            return (nil, issues)
        }
        if manifest.name.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(LibraryIssue(.warning, path: manifestURL.path, message: "name is empty. The id is shown instead."))
        }
        let assetsFolder = existingAssetsFolder(of: manifest, in: folder, manifestURL: manifestURL, issues: &issues)
        var categories: [LibraryCategory] = []
        var sceneIDs = Set<String>()
        for path in manifest.categories {
            guard let url = resolve(path, in: folder, issues: &issues, from: manifestURL) else { continue }
            guard let category = loadCategory(url, library: manifest, assets: assetsFolder, sceneIDs: &sceneIDs, issues: &issues) else { continue }
            if categories.contains(where: { $0.id == category.id }) {
                issues.append(LibraryIssue(.error, path: url.path, message: "category id \(category.manifest.id) is used twice. This one is skipped."))
                continue
            }
            categories.append(category)
        }
        if categories.isEmpty {
            issues.append(LibraryIssue(.warning, path: manifestURL.path, message: "the library has no categories that load."))
        }
        let library = SceneLibrary(manifest: manifest, folder: folder, categories: categories, issues: issues, folderID: folderID)
        return (library, issues)
    }

    /// The `assets` folder of a library when the manifest names one that exists; a missing one is a warning.
    private static func existingAssetsFolder(of manifest: LibraryManifest, in folder: URL, manifestURL: URL, issues: inout [LibraryIssue]) -> URL? {
        guard let assets = manifest.assets, let url = resolve(assets, in: folder, issues: &issues, from: manifestURL) else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            issues.append(LibraryIssue(.warning, path: manifestURL.path, message: "assets folder \(assets) does not exist."))
            return nil
        }
        return url
    }

    /// The asset folder of a scene file. A file whose own folder holds `Fonts`, `Shapes` or `Photos` (a
    /// sermon thumbnail folder) uses that folder. A file inside a library uses the nearest folder above it
    /// with a `library.json`, then its `assets` folder, then the folder named by the scene id. nil when
    /// neither applies or the folder does not exist.
    public static func assetDirectory(forSceneFile url: URL, sceneID: String) -> URL? {
        assetDirectory(forSceneFile: url, folderName: sceneID)
    }

    /// `assetDirectory(forSceneFile:sceneID:)` with the asset folder name given: `document.assets.folder ?? scene id` (I-APP-LIB-1).
    public static func assetDirectory(forSceneFile url: URL, folderName: String) -> URL? {
        var folder = url.deletingLastPathComponent()
        if ownAssetFolders.contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
            return folder
        }
        while folder.path != "/" && !folder.path.isEmpty {
            let manifestURL = folder.appendingPathComponent(LibraryManifest.fileName)
            if let data = try? Data(contentsOf: manifestURL),
               let manifest = try? JSONDecoder().decode(LibraryManifest.self, from: data) {
                guard let assets = manifest.assets else { return nil }
                let candidate = folder.appendingPathComponent(assets, isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
                return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
            }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    /// The asset kinds a scene's asset folder holds (I-APP-LIB-1).
    public static let ownAssetFolders = ["Fonts", "Shapes", "Photos"]

    /// Lowercase letters, digits and `-`, starting with a letter or digit.
    public static func isValidID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, CharacterSet.lowercaseLetters.union(.decimalDigits).contains(first) else { return false }
        return id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    // MARK: Private

    /// Each scene file decoded, by path. 192 scene files took 195 ms one after another at launch.
    /// - Ensures: the same document for each file as `SceneStore.load(from:)`, with the bytes that were read.
    private static func decodeScenes(_ urls: [URL]) -> [String: Result<(document: SceneDocument, bytes: Data), Error>] {
        var results = [Result<(document: SceneDocument, bytes: Data), Error>?](repeating: nil, count: urls.count)
        results.withUnsafeMutableBufferPointer { slots in
            let slots = slots
            // Each iteration writes only its own slot.
            DispatchQueue.concurrentPerform(iterations: urls.count) { index in
                slots[index] = Result { try readScene(urls[index]) }
            }
        }
        var byPath: [String: Result<(document: SceneDocument, bytes: Data), Error>] = [:]
        for (url, result) in zip(urls, results) {
            if let result { byPath[url.path] = result }
        }
        return byPath
    }

    private static func loadCategory(
        _ url: URL,
        library: LibraryManifest,
        assets: URL?,
        sceneIDs: inout Set<String>,
        issues: inout [LibraryIssue]
    ) -> LibraryCategory? {
        guard let manifest: CategoryManifest = decode(url, issues: &issues) else { return nil }
        guard manifest.schemaVersion == CategoryManifest.currentSchemaVersion else {
            issues.append(LibraryIssue(.error, path: url.path, message: "schemaVersion \(manifest.schemaVersion) is not supported. Use 1."))
            return nil
        }
        guard isValidID(manifest.id) else {
            issues.append(LibraryIssue(.error, path: url.path, message: "id \"\(manifest.id)\" must use lowercase letters, digits and -."))
            return nil
        }
        let folder = url.deletingLastPathComponent()
        // Read and decode the scene files on all cores first. The loop below keeps the manifest order.
        var unused: [LibraryIssue] = []
        let decoded = decodeScenes(manifest.scenes.compactMap { resolve($0, in: folder, issues: &unused, from: url) })
        var scenes: [LibraryScene] = []
        for path in manifest.scenes {
            guard let sceneURL = resolve(path, in: folder, issues: &issues, from: url) else { continue }
            let document: SceneDocument
            let bytes: Data
            do {
                (document, bytes) = try decoded[sceneURL.path]?.get() ?? readScene(sceneURL)
            } catch {
                issues.append(LibraryIssue(.error, path: sceneURL.path, message: String(describing: error)))
                continue
            }
            guard isValidID(document.id) else {
                issues.append(LibraryIssue(.error, path: sceneURL.path, message: "scene id \"\(document.id)\" must use lowercase letters, digits and -."))
                continue
            }
            guard sceneIDs.insert(document.id).inserted else {
                issues.append(LibraryIssue(.error, path: sceneURL.path,
                                           message: "scene id \(document.id) is already in library \(library.id). Scene ids name asset folders, so they must be unique."))
                continue
            }
            let stem = sceneURL.lastPathComponent.replacingOccurrences(of: ".lumen.json", with: "")
            if stem != document.id {
                issues.append(LibraryIssue(.warning, path: sceneURL.path, message: "the file name does not match the scene id \(document.id)."))
            }
            if document.meta?.name == nil {
                issues.append(LibraryIssue(.warning, path: sceneURL.path, message: "meta.name is missing. The id is shown instead."))
            }
            if !manifest.media.accepts(document.renderKind) {
                issues.append(LibraryIssue(.warning, path: sceneURL.path,
                                           message: "a \(document.renderKind.rawValue) scene is in \(manifest.media.rawValue) category \(manifest.id)."))
            }
            var assetDirectory: URL?
            if let assets {
                let candidate = assets.appendingPathComponent(document.assets.folder ?? document.id, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) { assetDirectory = candidate }
            }
            scenes.append(LibraryScene(
                id: LibraryScene.compositeID(library: library.id, category: manifest.id, scene: document.id),
                libraryID: library.id,
                categoryID: manifest.id,
                sceneID: document.id,
                fileURL: sceneURL,
                assetDirectory: assetDirectory,
                document: document,
                encoded: bytes,
                digest: nil
            ))
        }
        return LibraryCategory(id: "\(library.id)/\(manifest.id)", libraryID: library.id, manifest: manifest, scenes: scenes)
    }

    /// One scene file: its bytes and the document that `SceneStore.load(from:)` would return (same errors).
    private static func readScene(_ url: URL) throws -> (document: SceneDocument, bytes: Data) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw SceneStoreError.unreadable("Cannot read \(url.path): \(error.localizedDescription)")
        }
        do {
            return (try SceneStore.decoder().decode(SceneDocument.self, from: data), data)
        } catch let error as SceneStoreError {
            throw error
        } catch {
            throw SceneStoreError.invalid("Cannot parse \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// A relative path inside `folder`. Absolute paths and `..` are refused, so a library cannot
    /// point outside its own folder.
    private static func resolve(_ path: String, in folder: URL, issues: inout [LibraryIssue], from manifest: URL) -> URL? {
        let parts = path.split(separator: "/")
        if path.hasPrefix("/") || path.hasPrefix("~") || parts.contains("..") || parts.isEmpty {
            issues.append(LibraryIssue(.error, path: manifest.path, message: "path \(path) must be relative to the manifest and stay inside its folder."))
            return nil
        }
        let url = folder.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            issues.append(LibraryIssue(.error, path: manifest.path, message: "\(path) does not exist."))
            return nil
        }
        return url
    }

    private static func decode<T: Decodable>(_ url: URL, issues: inout [LibraryIssue]) -> T? {
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        } catch let error as DecodingError {
            issues.append(LibraryIssue(.error, path: url.path, message: "cannot decode: \(describe(error))"))
        } catch {
            issues.append(LibraryIssue(.error, path: url.path, message: "cannot read: \(error.localizedDescription)"))
        }
        return nil
    }

    private static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, _): return "missing key \(key.stringValue)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "\(path): \(context.debugDescription)"
        @unknown default: return String(describing: error)
        }
    }
}
