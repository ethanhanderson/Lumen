import Foundation
import LumenComponents
import LumenEdit
import Synchronization
import SwiftData

/// The scene database. An actor, so that no caller reads or writes on the main thread (I-APP-RUN-3: the app
/// must not read the store on the main thread at launch; the CLI and socket handlers also run off it).
/// Only the `Sendable` snapshot types of `StoreTypes.swift` leave it; no `@Model` object does (I-APP-DB-1).
/// Every method below throws `StoreError` unless its contract says another error.
/// After `close()` every method except `close()` throws `StoreError.closed`.
@ModelActor
public actor SceneDatabase {
    public enum Role: Sendable, Equatable {
        /// Takes the writer lock (I-APP-DB-2) and may write.
        case writer
        /// Opens with `allowsSave: false`; every write throws `StoreError.readOnly`.
        case reader
    }

    /// What `@ModelActor` cannot take in its init: role, catalog, and lock. `open` and `inMemory` fill it once,
    /// before they return the database. The default is the value `.unset`; no method runs before the fill.
    private let settings = SettingsBox()

    /// The name of the setting that holds the absolute path of the seed libraries (`setting(_:)`).
    static let seedSettingKey = "seedLibrariesDirectory"

    /// How long the store history stays: 7 days.
    static let historyRetention: TimeInterval = 7 * 24 * 60 * 60

    /// Deletes the history transactions that were written before `date`, in a context of its own.
    static func pruneHistory(in container: ModelContainer, before date: Date) throws {
        let context = ModelContext(container)
        do {
            try context.deleteHistory(DefaultHistoryTransaction.before(date))
        } catch {
            throw StoreError.io("Cannot delete the old store history: \(error)")
        }
    }

    /// Deletes the history transactions that were written before `date`.
    /// - Throws: `.closed`; `.readOnly`; `.io`.
    func pruneHistory(before date: Date) throws {
        _ = try writeState()
        try Self.pruneHistory(in: modelContainer, before: date)
    }

    final class SettingsBox: Sendable {
        struct Value: Sendable {
            var role: Role
            var catalog: ComponentCatalog
            var lock: StoreLock?
            /// Where the store lives; nil for an in-memory store.
            var location: StoreLocation?
            var closed = false
        }

        let value = Mutex<Value?>(nil)
    }

    /// The settings of an open database.
    /// - Throws: `.closed` after `close()`.
    func openState() throws -> SettingsBox.Value {
        guard let state = settings.value.withLock({ $0 }), !state.closed else { throw StoreError.closed }
        return state
    }

    /// The settings of an open database that may write.
    /// - Throws: `.closed`; `.readOnly` for a reader.
    func writeState() throws -> SettingsBox.Value {
        let state = try openState()
        guard state.role == .writer else { throw StoreError.readOnly }
        return state
    }

    private static func make(_ container: ModelContainer, _ value: SettingsBox.Value) -> SceneDatabase {
        let database = SceneDatabase(modelContainer: container)
        database.settings.value.withLock { $0 = value }
        return database
    }

    private static func makeContainer(_ configuration: (Schema) -> ModelConfiguration) throws -> ModelContainer {
        let schema = Schema(versionedSchema: LumenSchemaV5.self)
        do {
            return try ModelContainer(for: schema, migrationPlan: LumenMigrationPlan.self, configurations: configuration(schema))
        } catch {
            throw StoreError.io("Cannot open the store: \(error)")
        }
    }

    // MARK: Opening

    /// Opens the store file of `location`. It is synchronous and does file work: call it off the main thread.
    /// The app calls it in `LaunchPipeline.begin()` (I-APP-RUN-3); the CLI calls it per request (`ServiceConnector`).
    /// (A `dispatchPrecondition(condition: .notOnQueue(.main))` check is the intended guard; it is stated here in prose only.)
    /// - Requires: `location.directory` exists or can be created; the caller is not on the main thread.
    /// - Ensures: `.writer` holds `StoreLock` on `location.lockURL` until `close()` or the deinit of the database,
    ///   whichever comes first; `.reader` holds none.
    /// - Ensures: a second container on the same file sees every write of this one after its `save()`.
    /// - Ensures: a `.writer` deletes the history transactions that are older than 7 days (`historyRetention`).
    /// - Throws: `StoreError.locked(pid:)` for a second `.writer`; `StoreError.io` when the file cannot be opened.
    public static func open(_ location: StoreLocation, role: Role, catalog: ComponentCatalog) throws -> SceneDatabase {
        do {
            try FileManager.default.createDirectory(at: location.directory, withIntermediateDirectories: true)
        } catch {
            throw StoreError.io("Cannot create \(location.directory.path): \(error.localizedDescription)")
        }
        let lock = role == .writer ? try StoreLock.acquire(at: location.lockURL) : nil
        do {
            let container = try makeContainer { schema in
                ModelConfiguration(schema: schema, url: location.storeURL, allowsSave: role == .writer)
            }
            // A writer drops the history that is older than `historyRetention`. A failed prune is not fatal: the history only
            // serves `changes(after:)`, and a reader whose token expired reloads everything (`changeSet(after:)`).
            if role == .writer { try? pruneHistory(in: container, before: Date().addingTimeInterval(-historyRetention)) }
            return make(container, SettingsBox.Value(role: role, catalog: catalog, lock: lock, location: location))
        } catch {
            lock?.release()
            throw error
        }
    }

    /// Releases the writer lock and ends the database.
    /// - Ensures: the lock (if any) is released, so another `open(_, role: .writer, ...)` on the same location succeeds
    ///   at once. The lock is also released by the deinit of the database, but a caller that wants the lock free at a
    ///   known point calls `close()`.
    /// - Ensures: every later call (a read or a write) throws `StoreError.closed`. Calling `close()` twice is safe.
    /// - Ensures: no unsaved change is lost: each write saved before it returned.
    public func close() {
        settings.value.withLock { state in
            state?.closed = true
            state?.lock?.release()
            state?.lock = nil
        }
    }

    /// An empty store in memory, always a writer. For tests.
    public static func inMemory(catalog: ComponentCatalog) throws -> SceneDatabase {
        let container = try makeContainer { schema in ModelConfiguration(schema: schema, isStoredInMemoryOnly: true) }
        return make(container, SettingsBox.Value(role: .writer, catalog: catalog, lock: nil, location: nil))
    }

    // MARK: Reads

    /// - Ensures: every library, by `order`, then `id`, each with its scene count (one `fetchCount` for each library) and its
    ///   `folderID` (nil for a library with no folder).
    /// - Throws: `.closed`; `.io` when a fetch fails.
    public func libraries() throws -> [LibrarySummary] {
        _ = try openState()
        return try fetch(LibraryRecord.all()).map { record in
            LibrarySummary(
                id: record.id, name: record.name, summary: record.summary, symbol: record.symbol, order: record.order,
                sceneCount: try count(SceneRecord.countInLibrary(record.id)), folderID: record.folderID
            )
        }
    }

    /// - Ensures: the categories of `library`, by `order`, then `categoryID`, each with its scene count (one `fetchCount` for each category).
    /// - Throws: `.closed`; `.unknownLibrary(library)`; `.io` when a fetch fails.
    public func categories(in library: String) throws -> [CategorySummary] {
        _ = try openState()
        _ = try libraryRecord(library)
        return try fetch(CategoryRecord.inLibrary(library)).map { record in
            record.summaryValue(sceneCount: try count(SceneRecord.inCategory(library: record.libraryID, category: record.categoryID)))
        }
    }

    /// - Requires: `query.limit` in `1...500` and `query.offset >= 0`.
    /// - Ensures: the scenes that match every set field, by library order, category order, scene order;
    ///   at most `limit`, after `offset`. `total` counts every match.
    /// - Ensures: `library`, `category` and `kind` are in the fetch predicate. With none of `text`, `tag` and `usesComponent`
    ///   set, `total` comes from `fetchCount` and the page from `fetchOffset` and `fetchLimit` of each category, so only the rows
    ///   of the page load; when a whole library is on the page (no offset left, and it fits), its rows load in one fetch.
    ///   No document is loaded: a scene row has none (see `SceneBlobRecord`).
    /// - Throws: `.closed`; `.badQuery(text)` when `limit` or `offset` is out of range; `text` names the field and the range; `.io`.
    public func scenes(matching query: SceneQuery) throws -> (scenes: [SceneSummary], total: Int) {
        _ = try openState()
        guard (1...500).contains(query.limit) else { throw StoreError.badQuery("limit must be in 1...500, not \(query.limit).") }
        guard query.offset >= 0 else { throw StoreError.badQuery("offset must be 0 or more, not \(query.offset).") }
        let words = (query.text ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var page = ScenePage(skip: query.offset, limit: query.limit)
        for (library, categories) in try listedCategories(matching: query) {
            try list(library: library, categories: categories, query: query, words: words, into: &page)
        }
        return (page.items, page.total)
    }

    /// The libraries that a query looks in, by order, each with its category ids, by order.
    private func listedCategories(matching query: SceneQuery) throws -> [(library: String, categories: [String])] {
        let libraries = try query.library.map { try fetch(LibraryRecord.byID($0)) } ?? fetch(LibraryRecord.all())
        return try libraries.map { library in
            let categories = try fetch(CategoryRecord.inLibrary(library.id)).map(\.categoryID)
            return (library.id, categories.filter { query.category == nil || $0 == query.category })
        }
    }

    /// Adds the matches of one library to `page`: in one fetch when the page needs the rest of the library, else category by category.
    private func list(library: String, categories: [String], query: SceneQuery, words: [String], into page: inout ScenePage) throws {
        let inMemory = query.tag != nil || query.usesComponent != nil || !words.isEmpty
        let whole = query.kind.map { SceneRecord.inLibrary(library, kind: $0.rawValue) } ?? SceneRecord.inLibrary(library)
        if query.category == nil, try inMemory || page.fits(count(whole)) {
            let byCategory = Dictionary(grouping: try fetch(whole), by: \.categoryID)
            page.add(categories.flatMap { byCategory[$0, default: []] }.filter { $0.matches(query, words: words) }.map(\.summaryValue))
            return
        }
        for category in categories {
            let descriptor = query.kind.map { SceneRecord.inCategory(library: library, category: category, kind: $0.rawValue) }
                ?? SceneRecord.inCategory(library: library, category: category)
            if inMemory {
                page.add(try fetch(descriptor).filter { $0.matches(query, words: words) }.map(\.summaryValue))
            } else if let window = page.window(count: try count(descriptor)) {
                var windowed = descriptor
                windowed.fetchOffset = window.offset
                windowed.fetchLimit = window.length
                page.items += try fetch(windowed).map(\.summaryValue)
            }
        }
    }

    /// - Ensures: the document decodes to the document that `commit` or `create` last stored, and
    ///   `summary.digest == SceneDigest.of(document)`.
    /// - Ensures: for a linked copy whose source is in the store, `assetDirectory` is the asset folder of the source (also in another
    ///   library, I-APP-LIB-1, I-APP-LINK-1), and `summary.link` names the source.
    /// - Throws: `.notFound(ref)`.
    public func scene(_ ref: SceneRef) throws -> StoredScene {
        let state = try openState()
        return try storedScene(try sceneRecord(ref), location: state.location)
    }

    /// - Throws: `.notFound(ref)`.
    public func summary(_ ref: SceneRef) throws -> SceneSummary {
        _ = try openState()
        return try sceneRecord(ref).summaryValue
    }

    /// - Requires: `limit >= 1`.
    /// - Ensures: at most `limit` revisions of the scene, newest first. Only those rows load, and no snapshot (see `RevisionBlobRecord`).
    /// - Throws: `.notFound(ref)`.
    public func revisions(of ref: SceneRef, limit: Int) throws -> [RevisionSummary] {
        _ = try openState()
        _ = try sceneRecord(ref)
        return try fetch(RevisionRecord.newestFirst(sceneKey: ref.description, limit: limit)).map { record in
            RevisionSummary(
                revision: record.revision, digest: SceneDigest(value: record.digest), label: record.label,
                author: EditAuthor(rawValue: record.author) ?? .user, date: record.date, opCount: record.opCount
            )
        }
    }

    /// Reads what other writers changed, from the SwiftData history. A token that expired (see `changeSet(after:)`) gives
    /// no change and a fresh token; a caller that must notice that uses `changeSet(after:)`.
    /// - Requires: `token` is nil or a token that this method returned for this store.
    /// - Ensures: the changes after `token` (all history when nil), and a token that, passed back, returns only newer changes.
    ///   Uses `HistoryDescriptor<DefaultHistoryTransaction>` with `#Predicate { $0.token > t }`.
    /// - Throws: `StoreError` only; `.io` for a token that is not valid or a history that cannot be read.
    public func changes(after token: Data?) throws -> (changes: [StoreChange], token: Data) {
        let set = try changeSet(after: token)
        return (set.changes, set.token)
    }

    /// Reads what other writers changed, as `changes(after:)`, and tells when the token expired.
    /// - Ensures: when the store dropped the part of its history that `token` points into (`SwiftDataError.historyTokenExpired`;
    ///   a writer drops history that is older than 7 days), the result has `reset == true`, no change, and the newest token: the
    ///   caller reloads everything and goes on from that token. Else `reset == false`.
    /// - Throws: `StoreError` only; `.io` for a token that is not valid or a history that cannot be read.
    public func changeSet(after token: Data?) throws -> ChangeSet {
        _ = try openState()
        let previous = try decodeToken(token)
        let found: [DefaultHistoryTransaction]
        do {
            found = try transactions(after: previous)
        } catch let error as SwiftDataError where error == .historyTokenExpired {
            return try resetChangeSet()
        } catch {
            throw StoreError.io("Cannot read the store history: \(error)")
        }
        let changes = try found.flatMap(\.changes).compactMap { try sceneChange($0) }
        let structure = found.flatMap(\.changes).contains { touchesLibraries($0) }
        // With no history yet, an empty token means "from the start".
        return ChangeSet(changes: changes, token: try encodeToken(found.last?.token ?? previous), reset: false, librariesChanged: structure)
    }

    /// The answer for an expired token: no change, the newest token, `reset`.
    func resetChangeSet() throws -> ChangeSet {
        let newest: DefaultHistoryToken?
        do {
            newest = try transactions(after: nil).last?.token
        } catch {
            throw StoreError.io("Cannot read the store history: \(error)")
        }
        return ChangeSet(changes: [], token: try encodeToken(newest), reset: true)
    }

    /// The value of a setting; nil when it is not set. The app writes `seedLibrariesDirectory` at launch.
    /// - Throws: `.closed`; `.io`.
    public func setting(_ key: String) throws -> String? {
        _ = try openState()
        return try fetch(SettingRecord.byKey(key)).first?.value
    }

    /// Sets a setting, or removes it when `value` is nil.
    /// - Throws: `.closed`; `.readOnly`; `.io`.
    public func setSetting(_ key: String, _ value: String?) throws {
        _ = try writeState()
        try writing {
            let existing = try fetch(SettingRecord.byKey(key)).first
            switch (existing, value) {
            case (let record?, let value?): record.value = value
            case (let record?, nil): modelContext.delete(record)
            case (nil, let value?): modelContext.insert(SettingRecord(key: key, value: value))
            case (nil, nil): break
            }
        }
    }

    // MARK: Writes
    //
    // Every write runs in `writing`: it computes what can throw first, changes the rows, saves, and on ANY error rolls the
    // context back, so a failed write leaves no dirty row for the next one.

    /// Stores an edit.
    /// - Requires: role `.writer`; `outcome` came from `SceneEditor.apply` on the stored document.
    /// - Ensures: the stored document is `outcome.document`; `digest` is `outcome.digest`; `revision` rises by 1;
    ///   one `RevisionRecord` is added with `forward` and `outcome.inverse`; `sourceText` is nil (`sourceDigest` stays);
    ///   `modelContext.save()` ran before return, so the next read, also from a second container, sees it.
    /// - Ensures: the summary columns (`name`, `summary`, `kind`, `tags`, canvas size, `componentTypes`, `nodeCount`,
    ///   `digest`, `updatedAt`) are recomputed from the stored document, so a `setMeta` that renames the scene changes
    ///   `summary(_:).name`.
    /// - Ensures (pages): a change of the canvas size changes the frame size, so it changes the page digest and the computed layout
    ///   (`PageLayout.automatic`). Nothing else about the page changes: no place is stored.
    /// - Ensures: any error rolls the context back and changes nothing: the next write works and has the next revision number.
    /// - Ensures: the linked copies of the scene are synced in the same save (`syncCopies`, I-APP-LINK-1).
    /// - Throws: `.linkedCopy` when the scene is a linked copy (nothing changes).
    /// - Throws: `.closed`; `.readOnly`; `.notFound`; `.conflict(expected:actual:)` when the stored digest is not `expecting`
    ///   (nothing changes); `.invalid` when `outcome.document.id` is not `ref.scene`, when `SceneValidator` finds an issue in
    ///   `outcome.document`, or when `outcome.digest != SceneDigest.of(outcome.document)`; `.io`.
    public func commit(_ outcome: EditOutcome, forward: [SceneOp], label: String, author: EditAuthor, to ref: SceneRef, expecting: SceneDigest) throws -> SceneSummary {
        let state = try writeState()
        return try writing {
            guard outcome.document.id == ref.scene else {
                throw StoreError.invalid([SceneIssue(code: .invalidSceneID, path: ref.description, message: "The outcome is for scene \(outcome.document.id), not for \(ref.scene).", fix: "Use the outcome of SceneEditor.apply on the scene that you commit to.")])
            }
            let record = try sceneRecord(ref)
            try requireNotCopy(record)
            try requireDigest(record, expecting)
            try validate(outcome.document, catalog: state.catalog)
            guard outcome.digest == SceneDigest.of(outcome.document) else {
                throw StoreError.invalid([SceneIssue(code: .unsortedKeys, path: ref.description, message: "The digest of the outcome is not the digest of its document.", fix: "Use the outcome of SceneEditor.apply as it is.")])
            }
            try apply(
                RevisionStep(
                    document: outcome.document, digest: outcome.digest, label: label, author: author,
                    forward: try encodeOps(forward), inverse: try encodeOps(outcome.inverse), opCount: forward.count, snapshot: nil
                ),
                to: record
            )
            _ = try syncCopies(of: record, to: outcome.document, label: label, author: author)
            return record.summaryValue
        }
    }

    /// Adds a scene at the end of its category.
    /// - Requires: role `.writer`; `document.id` passes `LibraryLoader.isValidID`.
    /// - Ensures: it fetches by key FIRST: a second `create` of the same ref throws `.duplicate`; it never updates (no upsert).
    /// - Ensures: revision 1 with a snapshot; `originGenerator` from `origin`; `sourcePath` is `scenes/<id>.lumen.json` in the
    ///   folder of the `category.json` of the category (`categories/<category>/scenes/<id>.lumen.json` for
    ///   `categories/<category>/category.json`); no `sourceText` and no `sourceDigest`; a tombstone with the same key is removed.
    /// - Ensures: the summary columns are computed from the stored document (see `commit`).
    /// - Ensures (pages): the new frame is the last frame of its page; the layout is computed (`PageLayout.automatic`), so the page
    ///   digest changes and no place is stored.
    /// - Ensures: any error rolls the context back and adds nothing.
    /// - Throws: `.closed`; `.readOnly`; `.unknownLibrary`; `.unknownCategory`; `.duplicate(ref)` when the scene exists;
    ///   `.invalid` when `SceneValidator` finds an issue; `.io`.
    public func create(_ document: SceneDocument, in library: String, category: String, origin: SceneOrigin, author: EditAuthor) throws -> SceneSummary {
        let state = try writeState()
        return try writing {
            _ = try libraryRecord(library)
            let target = try categoryRecord(library: library, category: category)
            let ref = SceneRef(library: library, scene: document.id)
            guard try fetch(SceneRecord.byKey(ref.description)).isEmpty else { throw StoreError.duplicate(ref) }
            try validate(document, catalog: state.catalog)
            let tombstones = try fetch(DeletedSceneRecord.byKey(ref.description))
            let record = try insertScene(
                document, library: library, category: category, author: author, label: "Create",
                sourcePath: sceneFilePath(in: target, file: "\(document.id).lumen.json")
            )
            if case .generated(let generator) = origin { record.originGenerator = generator }
            for tombstone in tombstones { modelContext.delete(tombstone) }
            invalidateManifest(target)
            return record.summaryValue
        }
    }

    /// - Ensures: the scene and all its revisions are gone; the other scenes of the category keep their relative order.
    /// - Ensures (pages): the frame of the scene is gone from its page; the layout of the page is computed again, so its digest changes.
    /// - Ensures: a scene that has a `sourceDigest` leaves a `DeletedSceneRecord` (key, that digest, now), so a later
    ///   `importLibrary` does not create it again: it counts the scene as `unchanged` when its file did not change, and lists
    ///   it in `conflicts` when its file changed. A scene with no `sourceDigest` leaves none. `create` removes the tombstone.
    /// - Ensures: the linked copies of the scene become plain scenes with their last document (`releaseCopies`, I-APP-LINK-1).
    /// - Throws: `.closed`; `.readOnly`; `.notFound`; `.io`.
    public func delete(_ ref: SceneRef) throws {
        _ = try writeState()
        try writing {
            let record = try sceneRecord(ref)
            try invalidateManifest(library: record.libraryID, category: record.categoryID)
            try releaseCopies(of: record.key)
            try removeScene(record)
        }
    }

    /// - Requires: `index` is nil (end) or in `0...count` of the target category.
    /// - Ensures: the scene is in `toCategory` at `index`; its document, digest, and revision do not change.
    /// - Ensures (pages): the scene is a frame of `toCategory` at `index`, and no longer a frame of its old page. A move inside one
    ///   category changes the order of its frames.
    /// - Ensures: `sourcePath` points into the folder of the `category.json` of the new category (`scenes/<file>` next to it)
    ///   and `sourceText` is nil, so an export writes the scene at the new path in the canonical form; `sourceDigest` stays.
    /// - Ensures: any error rolls the context back and changes nothing.
    /// - Throws: `.closed`; `.readOnly`; `.notFound`; `.unknownCategory(toCategory)`; `.io`.
    public func move(_ ref: SceneRef, toCategory: String, index: Int?) throws {
        _ = try writeState()
        try writing {
            let record = try sceneRecord(ref)
            let target = try categoryRecord(library: ref.library, category: toCategory)
            let from = record.categoryID
            let others = try fetch(SceneRecord.inCategory(library: ref.library, category: toCategory)).filter { $0.key != record.key }
            var ordered = others
            ordered.insert(record, at: min(max(index ?? others.count, 0), others.count))
            if from != toCategory {
                let file = record.sourcePath.split(separator: "/").last.map(String.init) ?? "\(ref.scene).lumen.json"
                try dropSource(of: record)
                try invalidateManifest(library: ref.library, category: from)
                record.categoryID = toCategory
                record.sourcePath = sceneFilePath(in: target, file: file)
            }
            for (position, scene) in ordered.enumerated() where scene.order != position { scene.order = position }
            invalidateManifest(target)
        }
    }

    /// Reverses the newest revision as a NEW revision.
    /// - Requires: role `.writer`.
    /// - Ensures: the document equals the one before the newest revision (stepped back as `RevisionBlobRecord`
    ///   says), and its digest is the one that the history recorded for the revision before; revision + 1; label
    ///   `Undo <label>`; `sourceText` is nil. The new revision holds the original `forward`
    ///   as its `inverse` and the original `inverse` as its `forward`, or, when the undone revision has a snapshot, the
    ///   document before the undo as its snapshot.
    /// - Ensures: the result `outcome` is what `SceneEditor.apply` would return for that change (document, digest,
    ///   `inverse`, `changedNodes`, `impact`), so the service can fill an `EditReport` and show the change live.
    ///   `outcome.digest == scene.summary.digest`. The summary columns are recomputed (see `commit`).
    /// - Ensures: any error rolls the context back and changes nothing.
    /// - Ensures: the linked copies of the scene are synced in the same save (I-APP-LINK-1).
    /// - Throws: `.linkedCopy` when the scene is a linked copy (nothing changes).
    /// - Throws: `.closed`; `.readOnly`; `.notFound`; `.conflict(expected:actual:)` when the stored digest is not
    ///   `expecting` (nothing changes, as in `commit`); `.unknownRevision(ref, 1)` at revision 1; `.io` (also when the history
    ///   does not lead to the digest that it recorded).
    public func undo(_ ref: SceneRef, author: EditAuthor, expecting: SceneDigest) throws -> StoredEdit {
        let state = try writeState()
        return try writing {
            let record = try sceneRecord(ref)
            try requireNotCopy(record)
            try requireDigest(record, expecting)
            guard record.revision > 1 else { throw StoreError.unknownRevision(ref, 1) }
            guard let newest = try fetch(RevisionRecord.at(sceneKey: ref.description, revision: record.revision)).first else {
                throw StoreError.unknownRevision(ref, record.revision)
            }
            let before = try blob(of: record).document
            let outcome = try stepBack(try decodeDocument(before), over: newest, catalog: state.catalog)
            try verifyHistory(outcome.document, isRevision: record.revision - 1, of: ref)
            let usedSnapshot = newest.hasSnapshot
            try apply(
                RevisionStep(
                    document: outcome.document, digest: outcome.digest, label: "Undo \(newest.label)", author: author,
                    forward: newest.inverse, inverse: newest.forward, opCount: usedSnapshot ? 0 : newest.opCount,
                    snapshot: usedSnapshot ? before : nil
                ),
                to: record
            )
            _ = try syncCopies(of: record, to: outcome.document, label: "Undo \(newest.label)", author: author)
            return StoredEdit(scene: try storedScene(record, location: state.location), outcome: outcome)
        }
    }

    /// Makes the document of an earlier revision current, as a NEW revision.
    /// - Requires: role `.writer`.
    /// - Ensures: the document equals the document at `toRevision` (the stored document stepped back through each newer
    ///   revision, as `undo` steps back), and its digest is the one that the history recorded for `toRevision`; revision + 1;
    ///   label `Revert to <toRevision>`; history is kept. The new
    ///   revision stores the document before the revert as its snapshot, and its `inverse` is empty, so `undo` works.
    /// - Ensures: `outcome.inverse` is empty and `outcome.impact == .structure` (see `StoredEdit`).
    /// - Ensures: the summary columns are recomputed; any error rolls the context back and changes nothing.
    /// - Ensures: the linked copies of the scene are synced in the same save (I-APP-LINK-1).
    /// - Throws: `.linkedCopy` when the scene is a linked copy (nothing changes).
    /// - Throws: `.closed`; `.readOnly`; `.notFound`; `.conflict(expected:actual:)` when the stored digest is not
    ///   `expecting` (nothing changes); `.unknownRevision(ref, toRevision)`; `.io` (also when the history does not lead to the
    ///   digest that it recorded).
    public func revert(_ ref: SceneRef, toRevision: Int, author: EditAuthor, expecting: SceneDigest) throws -> StoredEdit {
        let state = try writeState()
        return try writing {
            let record = try sceneRecord(ref)
            try requireNotCopy(record)
            try requireDigest(record, expecting)
            guard toRevision >= 1, toRevision <= record.revision else { throw StoreError.unknownRevision(ref, toRevision) }
            let before = try blob(of: record).document
            let target = try document(of: record, atRevision: toRevision, catalog: state.catalog)
            try verifyHistory(target, isRevision: toRevision, of: ref)
            let digest = SceneDigest.of(target)
            let noOps = try encodeOps([])
            try apply(
                RevisionStep(
                    document: target, digest: digest, label: "Revert to \(toRevision)", author: author,
                    forward: noOps, inverse: noOps, opCount: 0, snapshot: before
                ),
                to: record
            )
            _ = try syncCopies(of: record, to: target, label: "Revert to \(toRevision)", author: author)
            let outcome = EditOutcome(document: target, digest: digest, inverse: [], changedNodes: [], impact: .structure)
            return StoredEdit(scene: try storedScene(record, location: state.location), outcome: outcome)
        }
    }

    /// - Requires: `rootKind` is `seed`, `user` or `external` (see `LibraryRecord.rootKind`).
    /// - Ensures: the library exists with the fields of `manifest`; the categories and scenes are not touched.
    /// - Ensures: a new library has `sourcePath == "library.json"`, no `sourceText` and no `sourceDigest`. An existing
    ///   library whose fields change gets `sourceText == nil` (a store change); an upsert with equal fields changes nothing.
    /// - Throws: `.closed`; `.readOnly`; `.io` for another `rootKind`.
    public func upsertLibrary(_ manifest: LibraryManifest, rootKind: String, assetRoot: String) throws {
        _ = try writeState()
        guard ["seed", "user", "external"].contains(rootKind) else {
            throw StoreError.io("rootKind must be seed, user or external, not \(rootKind).")
        }
        let fields = LibraryFields(manifest, rootKind: rootKind, assetRoot: assetRoot)
        try writing {
            if let record = try fetch(LibraryRecord.byID(manifest.id)).first {
                if !fields.matches(record) {
                    fields.write(to: record)
                    record.sourceText = nil
                }
            } else {
                modelContext.insert(fields.newRecord(manifestID: manifest.id, source: nil))
            }
        }
    }

    /// - Ensures: the category exists in `library` at `order` with the fields of `manifest`.
    /// - Ensures: a new category has `sourcePath == "categories/<manifest.id>/category.json"`, no `sourceText` and no
    ///   `sourceDigest`. An existing category whose fields or order change gets `sourceText == nil`; an upsert with equal
    ///   fields changes nothing. A new category, or a changed order, also sets the `sourceText` of the library to nil: the list
    ///   of categories in `library.json` changed.
    /// - Throws: `.closed`; `.readOnly`; `.unknownLibrary(library)`.
    public func upsertCategory(_ manifest: CategoryManifest, library: String, order: Int) throws {
        _ = try writeState()
        let fields = CategoryFields(manifest, order: order)
        try writing {
            let owner = try libraryRecord(library)
            if let record = try fetch(CategoryRecord.byKey("\(library)/\(manifest.id)")).first {
                if !fields.matches(record) {
                    if record.order != order { owner.sourceText = nil }
                    fields.write(to: record)
                    record.sourceText = nil
                }
            } else {
                modelContext.insert(fields.newRecord(library: library, categoryID: manifest.id, sourcePath: "categories/\(manifest.id)/category.json", source: nil))
                owner.sourceText = nil
            }
        }
    }
}

/// The page of `scenes(matching:)` while it walks the categories in order.
struct ScenePage {
    /// Matches still to skip (the offset), then 0.
    var skip: Int
    let limit: Int
    var items: [SceneSummary] = []
    /// Every match so far.
    var total = 0

    init(skip: Int, limit: Int) {
        self.skip = skip
        self.limit = limit
    }

    private var wanted: Int { limit - items.count }

    /// True when a group of `count` matches is all on the page: nothing is skipped and it fits in the room that is left.
    func fits(_ count: Int) -> Bool { skip == 0 && count <= wanted }

    /// Adds the matches of one category that are all in memory.
    mutating func add(_ matches: [SceneSummary]) {
        total += matches.count
        items += matches.dropFirst(skip).prefix(wanted)
        skip = max(skip - matches.count, 0)
    }

    /// Counts a category that has `count` matches in the store.
    /// - Returns: the rows of the page that are in this category (the fetch offset and length), or nil when it has none.
    mutating func window(count: Int) -> (offset: Int, length: Int)? {
        total += count
        defer { skip = max(skip - count, 0) }
        guard wanted > 0, skip < count else { return nil }
        return (skip, min(wanted, count - skip))
    }
}
