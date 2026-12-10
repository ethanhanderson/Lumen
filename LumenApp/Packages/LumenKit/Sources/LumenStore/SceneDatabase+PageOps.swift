import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Whole-page writes: move a page (a category with every scene of it) to another library, and delete a page. Each is ONE transaction
// (`writing`): a thrown error rolls the context back and changes nothing (I-APP-DB-3). A library is a design file, a category is a
// page, a scene is a frame.

extension SceneDatabase {
    /// `(library, category)` of a page key `<library id>/<category id>`.
    /// - Throws: `.unknownCategory(key)` for a key that is not of that form.
    func splitPageKey(_ key: String) throws -> (library: String, category: String) {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, LibraryLoader.isValidID(parts[0]), LibraryLoader.isValidID(parts[1]) else { throw StoreError.unknownCategory(key) }
        return (parts[0], parts[1])
    }

    /// Moves a page, with all its frames, to another library (another design file).
    ///
    /// The category record and EVERY scene of it move. The category id, the scene ids, the order of the scenes, each document, digest,
    /// revision number, revision (with its operations and snapshots), origin and the stored bytes of each file keep. What changes is
    /// the library part of the address: a scene ref `<old>/<scene>` becomes `<new>/<scene>`, and the page key `<old>/<category>`
    /// becomes `<new>/<category>`. A folder is not part of either (I-APP-DB-4). Undo works on a moved scene: its history comes along.
    ///
    /// Files. The scene files and the `category.json` keep their paths below the library directory (`sourcePath`) and their bytes
    /// (`sourceText`), so an export of the target library writes them byte for byte at the same relative paths. The `library.json` of
    /// the target and of the old library change (their list of categories), so their `sourceText` is nil.
    ///
    /// Assets. The asset folder of a scene resolves from the library that holds it (`assetDirectory(of:)`): after the move a scene
    /// uses `<target library directory>/<assets>/<scene id or assets.folder>`, with `assets` from the `library.json` of the TARGET. The
    /// store moves no asset file: the operator moves the asset folders on disk.
    ///
    /// Changes feed. Each scene leaves `changes(after:)` as `.deleted` with its old ref and arrives as `.created` with its new ref;
    /// `ChangeSet.librariesChanged` is true. For each old ref that had a source file the store keeps a `DeletedSceneRecord`, so a later
    /// import of the old library does not create the scene again (it counts it `unchanged`, or lists a changed file in `conflicts`); a
    /// tombstone of the new ref is removed.
    ///
    /// Moving a page to the library that already holds it only changes its place among the pages of that library.
    ///
    /// - Requires: role `.writer`; `index` is nil (last) or in `0...count` of the categories of the target (a number outside is clamped).
    /// - Ensures: the page is the page of `toLibrary` at `index`; the scenes are in scene order in the result.
    /// - Throws: `.closed`; `.readOnly`; `.unknownCategory(key)` for an unknown page or a malformed key; `.unknownLibrary(toLibrary)`;
    ///   `.pageExists("<target>/<category>")` when the target has that category id (or a category with the same `sourcePath`);
    ///   `.duplicate(<new ref>)` when the target already holds one of the scene ids. In every case nothing changes.
    /// - Ensures (I-APP-LINK-1): the linked copies of each moved scene, in any library, point at its new ref (`retargetCopies`). A copy
    ///   on the page keeps its link; a copy whose new library is not the library of its source gets the asset folder of the source.
    @discardableResult
    public func movePage(_ key: String, toLibrary target: String, index: Int?) throws -> [SceneMove] {
        _ = try writeState()
        return try writing {
            let (libraryID, categoryID) = try splitPageKey(key)
            let category = try categoryRecord(library: libraryID, category: categoryID)
            let owner = try libraryRecord(libraryID)
            let destination = try libraryRecord(target)
            let siblings = try fetch(CategoryRecord.inLibrary(target)).filter { $0.key != category.key }
            if libraryID == target {
                place(category, among: siblings, at: index)
                owner.sourceText = nil
                return []
            }
            guard !siblings.contains(where: { $0.categoryID == categoryID || $0.sourcePath == category.sourcePath }) else {
                throw StoreError.pageExists("\(target)/\(categoryID)")
            }
            let scenes = try fetch(SceneRecord.inCategory(library: libraryID, category: categoryID))
            for scene in scenes {
                guard try fetch(SceneRecord.byKey("\(target)/\(scene.sceneID)")).isEmpty else {
                    throw StoreError.duplicate(SceneRef(library: target, scene: scene.sceneID))
                }
            }
            // A copy on the page whose source is on the page too follows it to the new key (I-APP-LINK-1).
            let renamed = Dictionary(uniqueKeysWithValues: scenes.map { ($0.key, "\(target)/\($0.sceneID)") })
            var moves: [SceneMove] = []
            for scene in scenes { moves.append(try copyScene(scene, toLibrary: target, renamed: renamed)) }
            for move in moves { try retargetCopies(from: move.from.description, to: move.to.description) }
            category.key = "\(target)/\(categoryID)"
            category.libraryID = target
            place(category, among: siblings, at: index)
            owner.sourceText = nil
            destination.sourceText = nil
            return moves
        }
    }

    /// Puts `category` among `siblings` (the other categories of its library, in order) at `index`, and numbers all of them again.
    private func place(_ category: CategoryRecord, among siblings: [CategoryRecord], at index: Int?) {
        var ordered = siblings
        ordered.insert(category, at: min(max(index ?? siblings.count, 0), siblings.count))
        for (position, record) in ordered.enumerated() where record.order != position { record.order = position }
    }

    /// Copies the rows of one scene (the scene row, its blob, its revisions and their snapshots) under a key in `target`, then removes
    /// the rows of the old key (with a tombstone, as `delete` leaves one). The new rows hold the same values, so nothing but the key
    /// and `libraryID` differs. Saves nothing.
    private func copyScene(_ old: SceneRecord, toLibrary target: String, renamed: [String: String]) throws -> SceneMove {
        let from = old.ref
        let to = SceneRef(library: target, scene: old.sceneID)
        let blob = try blob(of: old)
        let revisions = try fetch(RevisionRecord.all(sceneKey: old.key))
        let snapshots = try fetch(RevisionBlobRecord.all(sceneKey: old.key))
        let tombstones = try fetch(DeletedSceneRecord.byKey(to.description))
        let record = SceneRecord(
            key: to.description, libraryID: target, categoryID: old.categoryID, sceneID: old.sceneID, order: old.order, name: old.name,
            summary: old.summary, kind: old.kind, tags: old.tags, width: old.width, height: old.height, fps: old.fps, duration: old.duration,
            originGenerator: old.originGenerator, digest: old.digest, revision: old.revision, sourcePath: old.sourcePath,
            sourceDigest: old.sourceDigest, sourceKept: old.sourceKept, componentTypes: old.componentTypes, nodeCount: old.nodeCount,
            createdAt: old.createdAt, updatedAt: old.updatedAt
        )
        record.linkSource = old.linkSource.map { renamed[$0] ?? $0 }
        modelContext.insert(record)
        modelContext.insert(SceneBlobRecord(key: to.description, document: blob.document, sourceText: blob.sourceText))
        for revision in revisions {
            modelContext.insert(RevisionRecord(
                sceneKey: to.description, revision: revision.revision, digest: revision.digest, label: revision.label, author: revision.author,
                date: revision.date, opCount: revision.opCount, forward: revision.forward, inverse: revision.inverse, hasSnapshot: revision.hasSnapshot
            ))
        }
        for snapshot in snapshots {
            modelContext.insert(RevisionBlobRecord(sceneKey: to.description, revision: snapshot.revision, snapshot: snapshot.snapshot))
        }
        for tombstone in tombstones { modelContext.delete(tombstone) }
        try removeScene(old, revisions: revisions, snapshots: snapshots, blob: blob)
        return SceneMove(from: from, to: to)
    }

    /// Removes a page: the category and every scene of it, each with its blob, its revisions and their snapshots. A scene that has a
    /// `sourceDigest` leaves a `DeletedSceneRecord`, as `delete(_:)` writes it.
    /// - Ensures: the library keeps its other categories; the `sourceText` of its `library.json` is nil (its list of categories changed).
    ///   The scene files of the page stay on disk until the operator removes them: an export writes no file for a scene the store does not hold.
    /// - Ensures: `changes(after:)` reports each scene as `.deleted`, and `librariesChanged` is true.
    /// - Returns: the refs of the scenes that were removed, in scene order.
    /// - Throws: `.closed`; `.readOnly`; `.unknownCategory(key)` for an unknown page or a malformed key. Nothing changes on a throw.
    /// - Ensures (I-APP-LINK-1): the linked copies of each removed scene on other pages become plain scenes (`releaseCopies`).
    @discardableResult
    public func deletePage(_ key: String) throws -> [SceneRef] {
        _ = try writeState()
        return try writing {
            let (libraryID, categoryID) = try splitPageKey(key)
            let category = try categoryRecord(library: libraryID, category: categoryID)
            let owner = try libraryRecord(libraryID)
            var removed: [SceneRef] = []
            for scene in try fetch(SceneRecord.inCategory(library: libraryID, category: categoryID)) {
                removed.append(scene.ref)
                try releaseCopies(of: scene.key)
                try removeScene(scene)
            }
            modelContext.delete(category)
            owner.sourceText = nil
            return removed
        }
    }

    /// Deletes the rows of one scene and leaves the tombstone that its `sourceDigest` calls for. Saves nothing.
    func removeScene(_ record: SceneRecord) throws {
        try removeScene(
            record, revisions: try fetch(RevisionRecord.all(sceneKey: record.key)),
            snapshots: try fetch(RevisionBlobRecord.all(sceneKey: record.key)), blob: try blob(of: record)
        )
    }

    private func removeScene(_ record: SceneRecord, revisions: [RevisionRecord], snapshots: [RevisionBlobRecord], blob: SceneBlobRecord) throws {
        if let digest = record.sourceDigest {
            if let tombstone = try fetch(DeletedSceneRecord.byKey(record.key)).first {
                tombstone.sourceDigest = digest
                tombstone.date = Date()
            } else {
                modelContext.insert(DeletedSceneRecord(key: record.key, sourceDigest: digest, date: Date()))
            }
        }
        for revision in revisions { modelContext.delete(revision) }
        for snapshot in snapshots { modelContext.delete(snapshot) }
        modelContext.delete(blob)
        modelContext.delete(record)
    }
}
