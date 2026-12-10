import Foundation
import LumenComponents

// The fields that a manifest file and its record share, with the compare and write that upsert and import use, and the
// reverse step for export: a record back into a manifest. Manifests use the one canonical encoder of the scenes
// (`SceneStore.encoder()`: sorted keys, pretty printed).

/// The bytes of a file at the last import or export, and their SHA-256.
struct SourceBytes {
    var data: Data
    var digest: String

    init(_ data: Data) {
        self.data = data
        self.digest = sha256Hex(data)
    }
}

/// A library without an `order` sorts after the others (`Int.max`).
private let noOrder = Int.max

struct LibraryFields {
    var name: String
    var summary: String
    var symbol: String
    var order: Int
    var assetsFolder: String?
    var rootKind: String
    var assetRoot: String

    init(_ manifest: LibraryManifest, rootKind: String, assetRoot: String) {
        name = manifest.name
        summary = manifest.summary ?? ""
        symbol = manifest.symbol ?? ""
        order = manifest.order ?? noOrder
        assetsFolder = manifest.assets
        self.rootKind = rootKind
        self.assetRoot = assetRoot
    }

    func matches(_ record: LibraryRecord) -> Bool {
        record.name == name && record.summary == summary && record.symbol == symbol && record.order == order
            && record.assetsFolder == assetsFolder && record.rootKind == rootKind && record.assetRoot == assetRoot
    }

    func write(to record: LibraryRecord) {
        record.name = name
        record.summary = summary
        record.symbol = symbol
        record.order = order
        record.assetsFolder = assetsFolder
        record.rootKind = rootKind
        record.assetRoot = assetRoot
    }

    func newRecord(manifestID: String, source: SourceBytes?) -> LibraryRecord {
        LibraryRecord(
            id: manifestID, name: name, summary: summary, symbol: symbol, order: order, assetsFolder: assetsFolder,
            assetRoot: assetRoot, rootKind: rootKind, sourcePath: LibraryManifest.fileName, sourceText: source?.data,
            sourceDigest: source?.digest
        )
    }
}

struct CategoryFields {
    var name: String
    var summary: String
    var symbol: String
    var media: String
    var order: Int

    init(_ manifest: CategoryManifest, order: Int) {
        name = manifest.name
        summary = manifest.summary ?? ""
        symbol = manifest.symbol ?? ""
        media = manifest.media.rawValue
        self.order = order
    }

    func matches(_ record: CategoryRecord) -> Bool {
        record.name == name && record.summary == summary && record.symbol == symbol && record.media == media && record.order == order
    }

    func write(to record: CategoryRecord) {
        record.name = name
        record.summary = summary
        record.symbol = symbol
        record.media = media
        record.order = order
    }

    func newRecord(library: String, categoryID: String, sourcePath: String, source: SourceBytes?) -> CategoryRecord {
        CategoryRecord(
            key: "\(library)/\(categoryID)", libraryID: library, categoryID: categoryID, name: name, summary: summary,
            symbol: symbol, media: media, order: order, sourcePath: sourcePath, sourceText: source?.data, sourceDigest: source?.digest
        )
    }
}

extension LibraryRecord {
    /// The manifest of this record; `categoryPaths` are the `sourcePath` values of its categories, in order.
    func manifest(categoryPaths: [String]) -> LibraryManifest {
        LibraryManifest(
            id: id, name: name, summary: summary.isEmpty ? nil : summary, symbol: symbol.isEmpty ? nil : symbol,
            categories: categoryPaths, assets: assetsFolder, order: order == noOrder ? nil : order
        )
    }
}

extension CategoryRecord {
    /// The manifest of this record; `scenePaths` are the scene files relative to the folder of `category.json`, in order.
    /// `links`: the linked copies of the category, scene id to source ref (I-APP-LINK-1); an empty map writes no `links` key.
    func manifest(scenePaths: [String], links: [String: String] = [:]) -> CategoryManifest {
        CategoryManifest(
            id: categoryID, name: name, summary: summary.isEmpty ? nil : summary, symbol: symbol.isEmpty ? nil : symbol,
            media: CategoryManifest.Media(rawValue: media) ?? .image, scenes: scenePaths, links: links.isEmpty ? nil : links
        )
    }
}

/// `path` relative to the folder that holds `file`, when it is inside that folder; else `path` itself.
func relativePath(_ path: String, toFolderOf file: String) -> String {
    let prefix = file.split(separator: "/").dropLast().joined(separator: "/")
    guard !prefix.isEmpty, path.hasPrefix(prefix + "/") else { return path }
    return String(path.dropFirst(prefix.count + 1))
}

/// The folder of `file`, as a path prefix with its slash ("categories/live/"), or "" at the top.
func folderPrefix(of file: String) -> String {
    let parts = file.split(separator: "/").dropLast()
    return parts.isEmpty ? "" : parts.joined(separator: "/") + "/"
}

/// The fields that `folder.json` and a `FolderRecord` share (the same compare, write and new-record steps as `LibraryFields`).
struct FolderFields {
    var name: String
    var summary: String
    var symbol: String
    var order: Int

    init(_ manifest: FolderManifest) {
        name = manifest.name
        summary = manifest.summary ?? ""
        symbol = manifest.symbol ?? ""
        order = manifest.order ?? noOrder
    }

    func matches(_ record: FolderRecord) -> Bool {
        record.name == name && record.summary == summary && record.symbol == symbol && record.order == order
    }

    func write(to record: FolderRecord) {
        record.name = name
        record.summary = summary
        record.symbol = symbol
        record.order = order
    }

    func newRecord(manifestID: String, source: SourceBytes?) -> FolderRecord {
        FolderRecord(id: manifestID, name: name, summary: summary, symbol: symbol, order: order, sourceText: source?.data, sourceDigest: source?.digest)
    }
}

extension FolderRecord {
    /// The manifest of this record.
    var manifest: FolderManifest {
        FolderManifest(id: id, name: name, summary: summary.isEmpty ? nil : summary, symbol: symbol.isEmpty ? nil : symbol, order: order == noOrder ? nil : order)
    }

    /// The `Sendable` snapshot of this row, with the library count that the caller already knows.
    func summaryValue(libraryCount: Int) -> FolderSummary {
        FolderSummary(id: id, name: name, summary: summary, symbol: symbol, order: order, libraryCount: libraryCount)
    }
}
