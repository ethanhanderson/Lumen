import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Private steps of `importLibrary`, one function for each decision of the table. The table is in `LibraryExchange.swift`.

/// What one import run needs from its caller.
struct ImportContext {
    var folder: URL
    var libraryID: String
    var author: EditAuthor
    var generated: [String: String]
    var catalog: ComponentCatalog
    /// True when the order of categories in `library.json` is the truth: false when the store changed the library record
    /// (its order of categories may be the store's own) or the file is in conflict.
    var followsLibraryOrder: Bool
}

struct ImportTally {
    var created = 0
    var updated = 0
    var unchanged = 0
    var issues: [String] = []
    var conflicts: [String] = []
}

/// The outcome of rules 2 to 5 for one file.
enum ImportDecision {
    /// Rule 2: the bytes are the last known bytes.
    case unchanged
    /// Rule 3: only the bytes differ.
    case setSource
    /// Rule 4: the file changed and the store did not.
    case update
    /// Rule 5: both changed.
    case conflict
}

/// Rules 2 to 5 as one pure function. `sameContent` is asked only when the bytes differ.
func decide(storedDigest: String?, storeUnchanged: Bool, fileDigest: String, sameContent: () -> Bool) -> ImportDecision {
    if storedDigest == fileDigest { return .unchanged }
    if sameContent() { return .setSource }
    return storeUnchanged ? .update : .conflict
}

/// A relative path that stays inside the library folder; nil for an absolute path, `~`, or `..`.
private func isSafeRelative(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    return !(path.hasPrefix("/") || path.hasPrefix("~") || parts.contains("..") || parts.isEmpty)
}

extension SceneDatabase {
    // MARK: Manifests

    /// - Throws: `.io` when `library.json` is missing, not JSON, of another schema version, or has a bad id.
    func readLibraryManifest(in folder: URL) throws -> (data: Data, manifest: LibraryManifest) {
        let url = folder.appendingPathComponent(LibraryManifest.fileName)
        let data: Data
        let manifest: LibraryManifest
        do {
            data = try Data(contentsOf: url)
            manifest = try JSONDecoder().decode(LibraryManifest.self, from: data)
        } catch {
            throw StoreError.io("Cannot read \(url.path): \(error.localizedDescription)")
        }
        guard manifest.schemaVersion == LibraryManifest.currentSchemaVersion, LibraryLoader.isValidID(manifest.id) else {
            throw StoreError.io("\(url.path) has an unsupported schemaVersion or a bad id.")
        }
        return (data, manifest)
    }

    /// Where a new library record says its folder is: under the seed folder or the user folder (a relative path), or, for any
    /// other folder, `external` with the absolute path.
    func placement(of folder: URL, location: StoreLocation?) throws -> (kind: String, path: String) {
        func inside(_ root: URL?) -> String? {
            guard let root else { return nil }
            let child = folder.resolvingSymlinksInPath().path
            let base = root.resolvingSymlinksInPath().path
            if child == base { return "" }
            return child.hasPrefix(base + "/") ? String(child.dropFirst(base.count + 1)) : nil
        }
        if let path = inside(try seedDirectory(location: location)) { return ("seed", path) }
        if let path = inside(location?.userLibrariesDirectory) { return ("user", path) }
        return ("external", folder.standardizedFileURL.path)
    }

    /// Points a stored library at `folder` when that folder is inside the seed root or the user root: the library moved there
    /// (for example into a folder of design files), so its assets are there too. An import from any other folder (a copy) does
    /// not change where the stored library finds its assets.
    private func follow(_ folder: URL, with record: LibraryRecord, location: StoreLocation?) throws {
        let place = try placement(of: folder, location: location)
        guard place.kind != "external", place.kind != record.rootKind || place.path != record.assetRoot else { return }
        record.rootKind = place.kind
        record.assetRoot = place.path
    }

    /// The decision for a `library.json` that the store has. The content of the file is its fields AND its list of category files
    /// in order: a file whose only change is the order of `categories` has changed, so it updates a library that the store did
    /// not change, and is a conflict for one that the store did change.
    /// - Returns: true when the order of categories in the file is the truth for the store: a new library, or one that the
    ///   store did not change and whose file is not in conflict. A category then takes the place that the file gives it.
    func importLibraryRecord(_ manifest: LibraryManifest, data: Data, folder: URL, location: StoreLocation?, tally: inout ImportTally) throws -> Bool {
        let source = SourceBytes(data)
        guard let record = try fetch(LibraryRecord.byID(manifest.id)).first else {
            let place = try placement(of: folder, location: location)
            let fields = LibraryFields(manifest, rootKind: place.kind, assetRoot: place.path)
            modelContext.insert(fields.newRecord(manifestID: manifest.id, source: source))
            return true
        }
        try follow(folder, with: record, location: location)
        let fields = LibraryFields(manifest, rootKind: record.rootKind, assetRoot: record.assetRoot)
        let storeUnchanged = record.sourceText != nil
        let sameContent = record.sourceDigest == source.digest ? true : try fields.matches(record) && storedCategoryPaths(of: manifest.id) == manifest.categories
        switch decide(storedDigest: record.sourceDigest, storeUnchanged: storeUnchanged, fileDigest: source.digest, sameContent: { sameContent }) {
        case .unchanged: break
        case .setSource: adopt(source, in: record)
        case .update:
            fields.write(to: record)
            adopt(source, in: record)
        case .conflict:
            tally.conflicts.append(LibraryManifest.fileName)
            return false
        }
        return storeUnchanged
    }

    /// The category files of a stored library, as `library.json` lists them, in the stored order.
    private func storedCategoryPaths(of library: String) throws -> [String] {
        try fetch(CategoryRecord.inLibrary(library)).map(\.sourcePath)
    }

    private func adopt(_ source: SourceBytes, in record: LibraryRecord) {
        record.sourceText = source.data
        record.sourceDigest = source.digest
    }

    private func adopt(_ source: SourceBytes, in record: CategoryRecord) {
        record.sourceText = source.data
        record.sourceDigest = source.digest
    }

    // MARK: Categories

    /// Imports one `category.json` and its scenes.
    /// - Returns: the id of the category when its file was read; nil for a file that is not valid (it is an issue).
    func importCategory(path: String, index: Int, context: ImportContext, tally: inout ImportTally) throws -> String? {
        guard isSafeRelative(path) else {
            tally.issues.append("\(path): the path must be relative and stay inside the library folder.")
            return nil
        }
        let data: Data
        let manifest: CategoryManifest
        do {
            data = try Data(contentsOf: context.folder.appendingPathComponent(path))
            manifest = try JSONDecoder().decode(CategoryManifest.self, from: data)
        } catch {
            tally.issues.append("\(path): \(error.localizedDescription)")
            return nil
        }
        guard manifest.schemaVersion == CategoryManifest.currentSchemaVersion, LibraryLoader.isValidID(manifest.id) else {
            tally.issues.append("\(path): unsupported schemaVersion or a bad category id.")
            return nil
        }
        let reorder = try importCategoryRecord(manifest, path: path, index: index, source: SourceBytes(data), context: context, tally: &tally)
        var placed: [(record: SceneRecord, index: Int)] = []
        let prefix = folderPrefix(of: path)
        for (position, scenePath) in manifest.scenes.enumerated() {
            if let record = try importScene(scenePath, prefix: prefix, categoryID: manifest.id, context: context, tally: &tally) {
                placed.append((record, position))
            }
        }
        if reorder {
            for (record, position) in placed where record.order != position { record.order = position }
            // The file is the new truth for its links too (I-APP-LINK-1).
            for (record, _) in placed {
                let wanted = manifest.links?[record.sceneID]
                if record.linkSource != wanted { record.linkSource = wanted }
            }
        }
        return manifest.id
    }

    /// The linked copies of a stored category, scene id to source ref, as `category.json` lists them in `links`.
    private func storedLinks(of category: CategoryRecord) throws -> [String: String] {
        linkMap(of: try fetch(SceneRecord.inCategory(library: category.libraryID, category: category.categoryID)))
    }

    /// The scene files of a stored category, as `category.json` lists them: relative to its folder, in the stored order.
    private func listedScenePaths(of category: CategoryRecord) throws -> [String] {
        try fetch(SceneRecord.inCategory(library: category.libraryID, category: category.categoryID))
            .map { relativePath($0.sourcePath, toFolderOf: category.sourcePath) }
    }

    /// The decision for a `category.json` that the store has. The content of the file is its fields AND its list of scene files
    /// in order: a file whose only change is the order of `scenes` has changed, so it updates a category that the store did not
    /// change, and is a conflict for one that the store did change.
    /// - Returns: true when the file is the new truth for the order of the scenes (a new category, or an update).
    private func importCategoryRecord(_ manifest: CategoryManifest, path: String, index: Int, source: SourceBytes, context: ImportContext, tally: inout ImportTally) throws -> Bool {
        let fields = CategoryFields(manifest, order: index)
        guard let record = try fetch(CategoryRecord.byKey("\(context.libraryID)/\(manifest.id)")).first else {
            modelContext.insert(fields.newRecord(library: context.libraryID, categoryID: manifest.id, sourcePath: path, source: source))
            return true
        }
        let storeUnchanged = record.sourceText != nil
        let sameContent = record.sourceDigest == source.digest ? true : try fields.matches(record) && listedScenePaths(of: record) == manifest.scenes && storedLinks(of: record) == (manifest.links ?? [:])
        switch decide(storedDigest: record.sourceDigest, storeUnchanged: storeUnchanged, fileDigest: source.digest, sameContent: { sameContent }) {
        case .unchanged:
            // The file did not change, but `library.json` may have moved the category: its place there is its order.
            if context.followsLibraryOrder, record.order != index { record.order = index }
            return false
        case .setSource:
            adopt(source, in: record)
            return false
        case .update:
            fields.write(to: record)
            adopt(source, in: record)
            return true
        case .conflict:
            tally.conflicts.append(path)
            return false
        }
    }

    /// A category that `library.json` does not list (any more) stays in the store, with its scenes; it is noted in `issues`.
    func noteUnlistedCategories(listed paths: [String], seen: Set<String>, context: ImportContext, tally: inout ImportTally) throws {
        for category in try fetch(CategoryRecord.inLibrary(context.libraryID)) where !seen.contains(category.categoryID) && !paths.contains(category.sourcePath) {
            tally.issues.append("\(category.key): library.json does not list this category; the store keeps it.")
        }
    }

    // MARK: Scenes

    /// Imports one scene file of a category.
    /// - Returns: the record of the scene when it is in this category after this step.
    private func importScene(_ scenePath: String, prefix: String, categoryID: String, context: ImportContext, tally: inout ImportTally) throws -> SceneRecord? {
        guard isSafeRelative(scenePath) else {
            tally.issues.append("\(scenePath): the path must be relative and stay inside the library folder.")
            return nil
        }
        let sourcePath = prefix + scenePath
        guard let (source, document) = readScene(sourcePath, context: context, tally: &tally) else { return nil }
        let ref = SceneRef(library: context.libraryID, scene: document.id)
        guard let record = try fetch(SceneRecord.byKey(ref.description)).first else {
            return try importNewScene(document, source: source, path: sourcePath, categoryID: categoryID, context: context, tally: &tally)
        }
        guard record.categoryID == categoryID else {
            decideElsewhere(record, source: source, path: sourcePath, tally: &tally)
            return nil
        }
        try importExistingScene(record, document: document, source: source, path: sourcePath, context: context, tally: &tally)
        return record
    }

    /// The scene is in the store, in another category than the one that lists its file.
    /// When the store changed it (it moved it): an unchanged file stays where the store put it (`unchanged`); a changed file is a
    /// conflict. When the store did not change it, the file lists it in the wrong place: an issue.
    private func decideElsewhere(_ record: SceneRecord, source: SourceBytes, path: String, tally: inout ImportTally) {
        guard !record.sourceKept else {
            tally.issues.append("\(path): scene \(record.sceneID) is already in category \(record.categoryID).")
            return
        }
        if record.sourceDigest == source.digest {
            tally.unchanged += 1
        } else {
            tally.conflicts.append(path)
        }
    }

    /// Reads and checks one scene file; an unreadable or invalid file becomes an issue.
    private func readScene(_ path: String, context: ImportContext, tally: inout ImportTally) -> (SourceBytes, SceneDocument)? {
        let data: Data
        let document: SceneDocument
        do {
            data = try Data(contentsOf: context.folder.appendingPathComponent(path))
            document = try SceneCanonical.decode(data)
        } catch {
            tally.issues.append("\(path): \(error.localizedDescription)")
            return nil
        }
        let found = SceneValidator.issues(in: document, catalog: context.catalog)
        guard found.isEmpty else {
            tally.issues.append("\(path): " + found.map(\.description).joined(separator: "; "))
            return nil
        }
        return (SourceBytes(data), document)
    }

    /// Rule 1: the scene is not in the store. A scene that the store deleted (a tombstone) is not created again: `unchanged`
    /// when its file did not change, a conflict when it did.
    private func importNewScene(_ document: SceneDocument, source: SourceBytes, path: String, categoryID: String, context: ImportContext, tally: inout ImportTally) throws -> SceneRecord? {
        let key = "\(context.libraryID)/\(document.id)"
        if let tombstone = try fetch(DeletedSceneRecord.byKey(key)).first {
            if tombstone.sourceDigest == source.digest {
                tally.unchanged += 1
            } else {
                tally.conflicts.append(path)
            }
            return nil
        }
        let record = try insertScene(document, library: context.libraryID, category: categoryID, author: context.author, label: "Import", sourcePath: path, source: source)
        record.originGenerator = context.generated[document.id]
        tally.created += 1
        return record
    }

    /// Rules 2 to 5: the scene is in the store.
    private func importExistingScene(_ record: SceneRecord, document: SceneDocument, source: SourceBytes, path: String, context: ImportContext, tally: inout ImportTally) throws {
        let digest = SceneDigest.of(document)
        let decision = decide(storedDigest: record.sourceDigest, storeUnchanged: record.sourceKept, fileDigest: source.digest) {
            digest.value == record.digest
        }
        switch decision {
        case .unchanged:
            tally.unchanged += 1
        case .setSource:
            try keepSource(source, in: record, path: path)
            tally.unchanged += 1
        case .update:
            let noOps = try encodeOps([])
            try apply(
                RevisionStep(
                    document: document, digest: digest, label: "Import", author: context.author, forward: noOps,
                    inverse: noOps, opCount: 0, snapshot: try blob(of: record).document
                ),
                to: record
            )
            record.originGenerator = context.generated[document.id]
            try keepSource(source, in: record, path: path)
            tally.updated += 1
        case .conflict:
            tally.conflicts.append(path)
        }
    }
}
