import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Linked copies (I-APP-LINK-1). A linked copy is a scene row of its own (its own ref, page, order and history) whose document the
// store keeps equal to `SceneLink.synced` of its source. `SceneRecord.linkSource` holds the key of the source. The source is never
// itself a copy, so a link has one step: no chain and no cycle. Every write of a source document syncs its copies in the SAME
// `writing` transaction, so no reader sees a source and a copy that differ.
//
// The writes of a source that sync its copies: `commit`, `undo`, `revert`, the import update of a scene (`importLibrary`).
// The writes that end or move a link: `delete`, `deletePage`, `deleteLibrary` (the copies become plain scenes with their last
// document), `movePage` (the copies follow the new ref of the source), `unlink`.
// A copy takes no `commit`, `undo` or `revert` of its own: they throw `StoreError.linkedCopy`. It can be moved inside its library,
// moved with its page, deleted and unlinked.

extension SceneDatabase {
    /// Adds a linked copy of `source` at the end of `category` of `library`.
    /// - Requires: role `.writer`; `id` passes `LibraryLoader.isValidID`.
    /// - Ensures: a new scene `library/id` with `linkSource == source`, document `SceneLink.synced(source document, id: id, name: name,
    ///   sourceHasAssets: source has an asset folder)`, revision 1 with a snapshot, label `Link to <source>`; the rest as `create`
    ///   (end of its page, a tombstone with the same key removed, the manifest of the category invalidated).
    /// - Ensures: `library` may be another library than the library of `source`: `scene(_:)` of the copy gives the asset folder of the
    ///   source (no file is copied).
    /// - Ensures: any error rolls the context back and adds nothing.
    /// - Throws: `.closed`; `.readOnly`; `.notFound(source)`; `.unknownLibrary`; `.unknownCategory`; `.duplicate` when `library/id`
    ///   exists; `.badLink` when `source` is itself a linked copy (link to its source instead) or `library/id == source`;
    ///   `.invalid` when `SceneValidator` finds an issue; `.io`.
    public func createLink(to source: SceneRef, id: String, name: String, in library: String, category: String, author: EditAuthor) throws -> SceneSummary {
        let state = try writeState()
        return try writing {
            _ = try libraryRecord(library)
            let target = try categoryRecord(library: library, category: category)
            let ref = SceneRef(library: library, scene: id)
            guard ref != source else { throw StoreError.badLink("A scene cannot be a linked copy of itself.") }
            let origin = try sceneRecord(source)
            if let upstream = origin.linkSource {
                throw StoreError.badLink("\(source) is itself a linked copy of \(upstream). Link to \(upstream).")
            }
            guard try fetch(SceneRecord.byKey(ref.description)).isEmpty else { throw StoreError.duplicate(ref) }
            let stored = try storedScene(origin, location: state.location)
            let document = SceneLink.synced(stored.document, id: id, name: name, sourceHasAssets: stored.assetDirectory != nil)
            try validate(document, catalog: state.catalog)
            let tombstones = try fetch(DeletedSceneRecord.byKey(ref.description))
            let record = try insertScene(
                document, library: library, category: category, author: author, label: "Link to \(source)",
                sourcePath: sceneFilePath(in: target, file: "\(id).lumen.json")
            )
            record.linkSource = source.description
            for tombstone in tombstones { modelContext.delete(tombstone) }
            invalidateManifest(target)
            return record.summaryValue
        }
    }

    /// Ends the link of a copy. The scene stays where it is with its document, digest, revision and history; only the link goes.
    /// - Ensures: `summary(ref).link == nil`; the manifest of its category is invalidated (an export drops it from `links`); the page
    ///   digest does not change; the next `commit` of the scene works.
    /// - Ensures: an `unlink` of a scene that is not a linked copy changes nothing and returns its summary (idempotent).
    /// - Throws: `.closed`; `.readOnly`; `.notFound(ref)`; `.io`.
    public func unlink(_ ref: SceneRef) throws -> SceneSummary {
        _ = try writeState()
        return try writing {
            let record = try sceneRecord(ref)
            guard record.linkSource != nil else { return record.summaryValue }
            record.linkSource = nil
            try invalidateManifest(library: record.libraryID, category: record.categoryID)
            return record.summaryValue
        }
    }

    /// The linked copies of `source`, by ref. Empty when it has none or when `source` is not in the store.
    /// - Throws: `.closed`; `.io`.
    public func copies(of source: SceneRef) throws -> [SceneSummary] {
        _ = try openState()
        return try fetch(SceneRecord.linkedTo(source.description)).map(\.summaryValue)
    }

    // MARK: Internal steps, called inside `writing` by the source writes listed above.

    /// Writes `SceneLink.synced(document, ...)` into each copy of `source` whose digest differs, as a new revision with the document
    /// before as its snapshot and no ops (the form of `revert`), label `Linked: <label>`, author `author`; `sourceText` of each
    /// changed copy is nil. A copy whose digest already matches gets no revision.
    /// - Requires: inside `writing`; `document` is the new document of `source`, already validated.
    /// - Ensures: the refs of the copies that changed, by ref.
    func syncCopies(of source: SceneRecord, to document: SceneDocument, label: String, author: EditAuthor) throws -> [SceneRef] {
        let copies = try fetch(SceneRecord.linkedTo(source.key))
        guard !copies.isEmpty else { return [] }
        let state = try openState()
        let sourceAssets = try assetDirectory(of: source, folderName: document.assets.folder ?? source.sceneID, location: state.location) != nil
        let noOps = try encodeOps([])
        var changed: [SceneRef] = []
        for copy in copies {
            let before = try blob(of: copy).document
            let name = try decodeDocument(before).meta?.name
            let synced = SceneLink.synced(document, id: copy.sceneID, name: name, sourceHasAssets: sourceAssets)
            let digest = SceneDigest.of(synced)
            guard digest.value != copy.digest else { continue }
            try apply(
                RevisionStep(
                    document: synced, digest: digest, label: "Linked: \(label)", author: author,
                    forward: noOps, inverse: noOps, opCount: 0, snapshot: before
                ),
                to: copy
            )
            changed.append(copy.ref)
        }
        return changed
    }

    /// The copies of the scene with key `sourceKey` become plain scenes: `linkSource` nil, document kept, the manifests of their
    /// categories invalidated. Called before the source row goes (`delete`, `deletePage`, `deleteLibrary`).
    /// - Requires: inside `writing`.
    func releaseCopies(of sourceKey: String) throws {
        for copy in try fetch(SceneRecord.linkedTo(sourceKey)) {
            copy.linkSource = nil
            try invalidateManifest(library: copy.libraryID, category: copy.categoryID)
        }
    }

    /// Points the copies of `oldKey` at `newKey` (`movePage` changed the ref of the source). Documents do not change.
    /// - Requires: inside `writing`.
    func retargetCopies(from oldKey: String, to newKey: String) throws {
        guard oldKey != newKey else { return }
        for copy in try fetch(SceneRecord.linkedTo(oldKey)) {
            copy.linkSource = newKey
            try invalidateManifest(library: copy.libraryID, category: copy.categoryID)
        }
    }

    /// Throws `.linkedCopy` when `record` is a linked copy. The guard of `commit`, `undo` and `revert`.
    func requireNotCopy(_ record: SceneRecord) throws {
        guard let source = record.linkSource else { return }
        throw StoreError.linkedCopy(record.ref, source: SceneRef(source) ?? record.ref)
    }
}

extension SceneDatabase {
    /// The last step of `importLibrary` (I-APP-LINK-1): syncs every link that has its source or its copy in `library`, so a copy whose
    /// source is in the store shows it, and an imported source update reaches its copies in other libraries. A link whose source is
    /// not in the store waits: the copy keeps the document of its file.
    /// - Requires: inside `writing`.
    func syncLinks(touching library: String, author: EditAuthor) throws {
        var sources = Set<String>()
        for copy in try fetch(SceneRecord.allLinked()) {
            guard let source = copy.linkSource else { continue }
            if copy.libraryID == library || source.hasPrefix(library + "/") { sources.insert(source) }
        }
        for key in sources.sorted() {
            guard let source = try fetch(SceneRecord.byKey(key)).first else { continue }
            _ = try syncCopies(of: source, to: try decodeDocument(try blob(of: source).document), label: "Import", author: author)
        }
    }
}
