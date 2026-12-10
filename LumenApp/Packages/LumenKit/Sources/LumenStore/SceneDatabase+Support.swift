import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Private helpers of `SceneDatabase`: fetch and save with `StoreError`, lookups, validation, and the revision step that
// `commit`, `undo`, `revert` and the import share. Nothing here is a contract of its own.

/// One new revision of a scene: the new document and what the revision record keeps. `snapshot` goes to a `RevisionBlobRecord`.
struct RevisionStep {
    var document: SceneDocument
    var digest: SceneDigest
    var label: String
    var author: EditAuthor
    var forward: Data
    var inverse: Data
    var opCount: Int
    var snapshot: Data?
}

extension SceneDatabase {
    // MARK: Fetch and save

    /// True when the context holds a change that is not saved. After every write and every read it is false. For tests.
    func hasUnsavedChanges() -> Bool { modelContext.hasChanges }

    func fetch<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> [T] {
        do {
            return try modelContext.fetch(descriptor)
        } catch {
            throw StoreError.io("Cannot read the store: \(error)")
        }
    }

    func count<T: PersistentModel>(_ descriptor: FetchDescriptor<T>) throws -> Int {
        do {
            return try modelContext.fetchCount(descriptor)
        } catch {
            throw StoreError.io("Cannot read the store: \(error)")
        }
    }

    /// Runs one write, then saves it. Compute everything that can throw (fetches, encoding, validation) before the first
    /// change in `body` where you can; whatever `body` or the save throws, the context is rolled back first, so a failed
    /// write leaves no dirty row for the next one (I-APP-DB-3).
    /// - Throws: `StoreError` only; another error becomes `.io`.
    func writing<T>(_ body: () throws -> T) throws -> T {
        do {
            let value = try body()
            do {
                try modelContext.save()
            } catch {
                throw StoreError.io("Cannot save the store: \(error)")
            }
            return value
        } catch {
            modelContext.rollback()
            throw storeError(error)
        }
    }

    // MARK: Lookups

    func sceneRecord(_ ref: SceneRef) throws -> SceneRecord {
        guard let record = try fetch(SceneRecord.byKey(ref.description)).first else { throw StoreError.notFound(ref) }
        return record
    }

    func libraryRecord(_ id: String) throws -> LibraryRecord {
        guard let record = try fetch(LibraryRecord.byID(id)).first else { throw StoreError.unknownLibrary(id) }
        return record
    }

    func categoryRecord(library: String, category: String) throws -> CategoryRecord {
        guard let record = try fetch(CategoryRecord.byKey("\(library)/\(category)")).first else {
            throw StoreError.unknownCategory(category)
        }
        return record
    }

    /// The big bytes of `record`.
    /// - Throws: `.io` when the blob is missing (the store is damaged).
    func blob(of record: SceneRecord) throws -> SceneBlobRecord {
        guard let blob = try fetch(SceneBlobRecord.byKey(record.key)).first else {
            throw StoreError.io("The document of \(record.key) is missing from the store.")
        }
        return blob
    }

    // MARK: Documents

    func canonical(_ document: SceneDocument) throws -> Data {
        do {
            return try SceneCanonical.data(document)
        } catch {
            throw StoreError.io("Cannot encode the scene: \(error)")
        }
    }

    func decodeDocument(_ data: Data) throws -> SceneDocument {
        do {
            return try SceneCanonical.decode(data)
        } catch {
            throw StoreError.io("Cannot decode the stored scene: \(error)")
        }
    }

    /// - Throws: `.invalid` with the issues of `SceneValidator`.
    func validate(_ document: SceneDocument, catalog: ComponentCatalog) throws {
        let issues = SceneValidator.issues(in: document, catalog: catalog)
        if !issues.isEmpty { throw StoreError.invalid(issues) }
    }

    func storedScene(_ record: SceneRecord, location: StoreLocation?) throws -> StoredScene {
        let document = try decodeDocument(try blob(of: record).document)
        // A linked copy uses the asset folder of its source, also in another library (I-APP-LINK-1).
        let owner = try record.linkSource.flatMap { try fetch(SceneRecord.byKey($0)).first } ?? record
        return StoredScene(
            summary: record.summaryValue, document: document,
            assetDirectory: try assetDirectory(of: owner, folderName: document.assets.folder ?? owner.sceneID, location: location)
        )
    }

    /// The folder of the seed libraries: `location.seedLibrariesDirectory`, else the setting `seedLibrariesDirectory`
    /// (an absolute path that the app writes at launch), else nil.
    func seedDirectory(location: StoreLocation?) throws -> URL? {
        if let seed = location?.seedLibrariesDirectory { return seed }
        guard let path = try fetch(SettingRecord.byKey(SceneDatabase.seedSettingKey)).first?.value, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The folder of a stored library; nil when its root is not known (a seed library with no seed folder).
    func libraryFolder(of library: LibraryRecord, location: StoreLocation?) throws -> URL? {
        let root: URL?
        switch library.rootKind {
        case "external": return URL(fileURLWithPath: library.assetRoot, isDirectory: true)
        case "seed": root = try seedDirectory(location: location)
        default: root = location?.userLibrariesDirectory
        }
        guard let root else { return nil }
        return library.assetRoot.isEmpty ? root : root.appendingPathComponent(library.assetRoot, isDirectory: true)
    }

    /// The asset folder of a stored scene (`folderName` is `document.assets.folder ?? scene id`), from the library record and the location of the store.
    /// nil without a library record, without a known root (an in-memory store has none for `user`), or without the folder.
    func assetDirectory(of record: SceneRecord, folderName: String, location: StoreLocation?) throws -> URL? {
        guard let library = try fetch(LibraryRecord.byID(record.libraryID)).first,
              let folder = try libraryFolder(of: library, location: location) else { return nil }
        return LibraryLoader.assetDirectory(forSceneFile: folder.appendingPathComponent(record.sourcePath), folderName: folderName)
    }

    // MARK: Errors

    func storeError(_ error: any Error) -> StoreError {
        guard let edit = error as? EditError else {
            return (error as? StoreError) ?? StoreError.io("\(error)")
        }
        switch edit {
        case .conflict(let expected, let actual): return .conflict(expected: expected, actual: actual)
        case .operation(_, let issue): return .invalid([issue])
        case .invalid(let issues): return .invalid(issues)
        case .tooManyOps(let count, let limit): return .io("\(count) operations are more than the limit \(limit).")
        }
    }

    // MARK: Revisions

    func encodeOps(_ ops: [SceneOp]) throws -> Data {
        do {
            return try JSONEncoder().encode(ops)
        } catch {
            throw StoreError.io("Cannot encode the operations: \(error)")
        }
    }

    func decodeOps(_ data: Data) throws -> [SceneOp] {
        if data.isEmpty { return [] }
        do {
            return try JSONDecoder().decode([SceneOp].self, from: data)
        } catch {
            throw StoreError.io("Cannot decode the stored operations: \(error)")
        }
    }

    /// Makes `step` the newest revision of `record`: revision + 1, new columns, a `RevisionRecord`, and no `sourceText`.
    /// Everything that can throw runs before the first change.
    func apply(_ step: RevisionStep, to record: SceneRecord) throws {
        let data = try canonical(step.document)
        let blob = try blob(of: record)
        let now = Date()
        record.revision += 1
        record.assign(step.document, digest: step.digest, date: now)
        blob.document = data
        blob.sourceText = nil
        record.sourceKept = false
        modelContext.insert(RevisionRecord(
            sceneKey: record.key, revision: record.revision, digest: step.digest.value, label: step.label,
            author: step.author.rawValue, date: now, opCount: step.opCount, forward: step.forward, inverse: step.inverse,
            hasSnapshot: step.snapshot != nil
        ))
        if let snapshot = step.snapshot {
            modelContext.insert(RevisionBlobRecord(sceneKey: record.key, revision: record.revision, snapshot: snapshot))
        }
    }

    /// Records the bytes of a scene file as the last known source of `record` (rule of I-APP-DB-3), and the path they came from.
    func keepSource(_ source: SourceBytes, in record: SceneRecord, path: String? = nil) throws {
        let blob = try blob(of: record)
        blob.sourceText = source.data
        record.sourceDigest = source.digest
        record.sourceKept = true
        if let path { record.sourcePath = path }
    }

    /// Marks `record` as changed by the store: no `sourceText`, `sourceDigest` stays.
    func dropSource(of record: SceneRecord) throws {
        guard record.sourceKept else { return }
        let blob = try blob(of: record)
        blob.sourceText = nil
        record.sourceKept = false
    }

    /// - Throws: `.io` when `document` does not have the digest that the history recorded for `revision`: the history does not
    ///   lead to it, and the store would keep a document that no revision made.
    func verifyHistory(_ document: SceneDocument, isRevision revision: Int, of ref: SceneRef) throws {
        guard let recorded = try fetch(RevisionRecord.at(sceneKey: ref.description, revision: revision)).first else {
            throw StoreError.unknownRevision(ref, revision)
        }
        guard recorded.digest == SceneDigest.of(document).value else {
            throw StoreError.io("The history of \(ref) does not lead to revision \(revision): its digest is not the recorded one.")
        }
    }

    /// The snapshot of a revision that has one.
    /// - Throws: `.io` when the snapshot is missing (the store is damaged).
    func snapshotData(of revision: RevisionRecord) throws -> Data {
        guard let blob = try fetch(RevisionBlobRecord.at(sceneKey: revision.sceneKey, revision: revision.revision)).first else {
            throw StoreError.io("The snapshot of revision \(revision.revision) of \(revision.sceneKey) is missing from the store.")
        }
        return blob.snapshot
    }

    /// The document before `revision`: its snapshot, or the current document with its inverse operations applied.
    func stepBack(_ document: SceneDocument, over revision: RevisionRecord, catalog: ComponentCatalog) throws -> EditOutcome {
        if revision.revision > 1, revision.hasSnapshot {
            let before = try decodeDocument(try snapshotData(of: revision))
            return EditOutcome(document: before, digest: SceneDigest.of(before), inverse: [], changedNodes: [], impact: .structure)
        }
        let edit = SceneEdit(label: "Undo \(revision.label)", expectedDigest: nil, ops: try decodeOps(revision.inverse))
        do {
            return try SceneEditor.apply(edit, to: document, catalog: catalog)
        } catch {
            throw storeError(error)
        }
    }

    /// Marks the category manifest as changed by the store (its scene list or order differs from its file).
    func invalidateManifest(_ category: CategoryRecord) {
        if category.sourceText != nil { category.sourceText = nil }
    }

    func invalidateManifest(library: String, category: String) throws {
        if let record = try fetch(CategoryRecord.byKey("\(library)/\(category)")).first { invalidateManifest(record) }
    }

    /// - Throws: `.conflict(expected:actual:)` when the stored digest is not `expected`.
    func requireDigest(_ record: SceneRecord, _ expected: SceneDigest) throws {
        guard record.digest == expected.value else {
            throw StoreError.conflict(expected: expected, actual: SceneDigest(value: record.digest))
        }
    }

    /// The folder of the scene files of a category: next to its `category.json`, in `scenes/`.
    func sceneFilePath(in category: CategoryRecord, file: String) -> String {
        folderPrefix(of: category.sourcePath) + "scenes/" + file
    }

    /// Adds `document` at the end of its category as revision 1 with a snapshot. With `source`, the scene is a copy of that file.
    /// Everything that can throw runs before the first insert. Saves nothing.
    func insertScene(_ document: SceneDocument, library: String, category: String, author: EditAuthor, label: String, sourcePath: String, source: SourceBytes? = nil) throws -> SceneRecord {
        let now = Date()
        let data = try canonical(document)
        let noOps = try encodeOps([])
        let siblings = try fetch(SceneRecord.inCategory(library: library, category: category))
        let last = siblings.map(\.order).max()
        let record = SceneRecord.blank(
            key: "\(library)/\(document.id)", libraryID: library, categoryID: category, sceneID: document.id,
            order: (last ?? -1) + 1, sourcePath: sourcePath, now: now
        )
        record.assign(document, digest: SceneDigest.of(document), date: now)
        record.sourceDigest = source?.digest
        record.sourceKept = source != nil
        modelContext.insert(record)
        modelContext.insert(SceneBlobRecord(key: record.key, document: data, sourceText: source?.data))
        modelContext.insert(RevisionRecord(
            sceneKey: record.key, revision: 1, digest: record.digest, label: label, author: author.rawValue, date: now,
            opCount: 0, forward: noOps, inverse: noOps, hasSnapshot: true
        ))
        modelContext.insert(RevisionBlobRecord(sceneKey: record.key, revision: 1, snapshot: data))
        return record
    }

    /// The stored document stepped back through every revision after `target`.
    func document(of record: SceneRecord, atRevision target: Int, catalog: ComponentCatalog) throws -> SceneDocument {
        var document = try decodeDocument(try blob(of: record).document)
        for revision in try fetch(RevisionRecord.all(sceneKey: record.key)) where revision.revision > target {
            document = try stepBack(document, over: revision, catalog: catalog).document
        }
        return document
    }

    // MARK: History

    /// - Throws: `.io` when `token` is not a token of this store.
    func decodeToken(_ token: Data?) throws -> DefaultHistoryToken? {
        guard let token, !token.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(DefaultHistoryToken.self, from: token)
        } catch {
            throw StoreError.io("The history token is not valid: \(error)")
        }
    }

    /// An empty token for no history yet.
    func encodeToken(_ token: DefaultHistoryToken?) throws -> Data {
        guard let token else { return Data() }
        do {
            return try JSONEncoder().encode(token)
        } catch {
            throw StoreError.io("Cannot encode the history token: \(error)")
        }
    }

    func transactions(after token: DefaultHistoryToken?) throws -> [DefaultHistoryTransaction] {
        try modelContext.fetchHistory(DefaultHistoryTransaction.after(token)).sorted { $0.token < $1.token }
    }

    /// The change of one scene row in a history transaction; nil for another model or a row that is gone.
    func sceneChange(_ change: HistoryChange) throws -> StoreChange? {
        switch change {
        case .insert(let insert):
            guard let insert = insert as? DefaultHistoryInsert<SceneRecord> else { return nil }
            return try liveChange(insert.changedPersistentIdentifier, kind: .created)
        case .update(let update):
            guard let update = update as? DefaultHistoryUpdate<SceneRecord>, let kind = updateKind(update.updatedAttributes) else { return nil }
            return try liveChange(update.changedPersistentIdentifier, kind: kind)
        case .delete(let delete):
            guard let delete = delete as? DefaultHistoryDelete<SceneRecord>,
                  let key = delete.tombstone[\SceneRecord.key] as? String, let ref = SceneRef(key) else { return nil }
            return StoreChange(ref: ref, kind: .deleted, digest: nil, revision: nil)
        @unknown default:
            return nil
        }
    }

    /// True when a history change is a change of a library, category or folder row (the place of a design file, a page or a folder).
    func touchesLibraries(_ change: HistoryChange) -> Bool {
        let identifier: PersistentIdentifier
        switch change {
        case .insert(let insert): identifier = insert.changedPersistentIdentifier
        case .update(let update): identifier = update.changedPersistentIdentifier
        case .delete(let delete): identifier = delete.changedPersistentIdentifier
        @unknown default: return false
        }
        return ["LibraryRecord", "CategoryRecord", "FolderRecord"].contains(identifier.entityName)
    }

    /// `.moved` for a category change, or an update of the order column only; else `.changed`.
    private func updateKind(_ attributes: [any PartialKeyPath<SceneRecord> & Sendable]) -> StoreChange.Kind? {
        let keys = attributes.map { ($0 as PartialKeyPath<SceneRecord>) }
        guard !keys.isEmpty else { return .changed }
        if keys.contains(\SceneRecord.categoryID) { return .moved }
        let orderOnly = keys.allSatisfy { $0 == (\SceneRecord.order as PartialKeyPath<SceneRecord>) }
        return orderOnly ? .moved : .changed
    }

    private func liveChange(_ id: PersistentIdentifier, kind: StoreChange.Kind) throws -> StoreChange? {
        guard let record = try fetch(SceneRecord.byPersistentID(id)).first else { return nil }
        return StoreChange(ref: record.ref, kind: kind, digest: SceneDigest(value: record.digest), revision: record.revision)
    }
}
