import Foundation
import LumenEdit
import SwiftData

// The stored shapes. Relations are key strings, not `@Relationship`, so a row never faults in another row.
// A scene document is one canonical JSON blob plus summary columns; there are no node rows (I-APP-DB-1).
//
// None of these types is public (I-APP-DB-1): the public surface of this target is `SceneDatabase`, `StoreLocation`,
// `StoreLock`, `StoredEdit` and the snapshot types of `StoreTypes.swift`.
//
// Source fields (I-APP-DB-3). `LibraryRecord`, `CategoryRecord` and `SceneRecord` each remember the file they came from:
//   `sourcePath`   the path relative to the library folder (`library.json`, `categories/live/category.json`,
//                  `categories/live/scenes/welcome.lumen.json`);
//   `sourceText`   the bytes of that file at the last import or export;
//   `sourceDigest` the SHA-256 of those bytes, lowercase hex.
// `sourceText != nil` means the store has NOT changed the record since the last import or export. A store write
// (`commit`, `undo`, `revert`, `move`, `upsertLibrary`, `upsertCategory` with a changed field) sets `sourceText` to nil and keeps
// `sourceDigest`, the digest of the last file that the store knows. Import and export set both again.
// The bytes of a scene file are big, so a scene keeps them in its `SceneBlobRecord` (with the document), and the scene row
// keeps the flag `sourceKept` (true when the blob has `sourceText`). A listing reads scene rows only and never loads a document.

/// Version 5.0.0 of the store schema: version 4 plus the optional column `SceneRecord.linkSource` (a linked copy, I-APP-LINK-1).
/// Version 4 (frozen, `SchemaV4.swift`) added the folder of design files (I-APP-DB-4): the model `FolderRecord` and the optional column
/// `LibraryRecord.folderID`. Version 3 (frozen, `SchemaV3.swift`) removed the places of frames and the digest of `canvas.json`; a
/// page layout is computed, never stored (I-APP-PAGE-1). The migrations from versions 2, 3 and 4 are lightweight (`LumenMigrationPlan`).
enum LumenSchemaV5: VersionedSchema {
    static let versionIdentifier = Schema.Version(5, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            FolderRecord.self, LibraryRecord.self, CategoryRecord.self, SceneRecord.self, SceneBlobRecord.self, RevisionRecord.self,
            RevisionBlobRecord.self, DeletedSceneRecord.self, SettingRecord.self
        ]
    }

    /// A folder of design files (`folder.json`). It holds no child row: a library names its folder in `LibraryRecord.folderID`.
    @Model
    final class FolderRecord {
        #Unique<FolderRecord>([\.id])

        var id: String
        var name: String
        var summary: String
        var symbol: String
        /// `FolderManifest.order`; `Int.max` when the manifest has none.
        var order: Int
        /// The bytes of `folder.json` at the last import or export; nil after a store change (see the source fields above).
        var sourceText: Data?
        var sourceDigest: String?

        init(id: String, name: String, summary: String, symbol: String, order: Int, sourceText: Data?, sourceDigest: String?) {
            self.id = id
            self.name = name
            self.summary = summary
            self.symbol = symbol
            self.order = order
            self.sourceText = sourceText
            self.sourceDigest = sourceDigest
        }
    }

    @Model
    final class LibraryRecord {
        #Unique<LibraryRecord>([\.id])

        var id: String
        var name: String
        var summary: String
        var symbol: String
        var order: Int
        /// `assets` of `library.json`; nil when the library has no assets.
        var assetsFolder: String?
        /// The library folder, relative to the root that `StoreLocation` resolves for `rootKind`; for `external`, the absolute folder path.
        var assetRoot: String
        /// `seed` or `user` (the folder is relative to that root of `StoreLocation`), or `external` (`assetRoot` is the absolute folder path).
        var rootKind: String
        /// `library.json`.
        var sourcePath: String
        /// The bytes of `library.json` at the last import or export; nil after a store change (see the source fields above).
        var sourceText: Data?
        var sourceDigest: String?
        /// The id of the folder of design files that holds the library; nil for a library with no folder. It is not part of
        /// `library.json` (the parent directory decides on disk), so a change of it does not clear `sourceText`.
        var folderID: String?

        init(id: String, name: String, summary: String, symbol: String, order: Int, assetsFolder: String?, assetRoot: String, rootKind: String, sourcePath: String, sourceText: Data?, sourceDigest: String?, folderID: String? = nil) {
            self.id = id
            self.name = name
            self.summary = summary
            self.symbol = symbol
            self.order = order
            self.assetsFolder = assetsFolder
            self.assetRoot = assetRoot
            self.rootKind = rootKind
            self.sourcePath = sourcePath
            self.sourceText = sourceText
            self.sourceDigest = sourceDigest
            self.folderID = folderID
        }
    }

    @Model
    final class CategoryRecord {
        #Unique<CategoryRecord>([\.key])
        #Index<CategoryRecord>([\.libraryID])

        /// `<library>/<category>`.
        var key: String
        var libraryID: String
        var categoryID: String
        var name: String
        var summary: String
        var symbol: String
        /// The raw value of `CategoryManifest.Media`.
        var media: String
        var order: Int
        /// `categories/<category id>/category.json`, or the path that `library.json` names.
        var sourcePath: String
        /// The bytes of `category.json` at the last import or export; nil after a store change.
        var sourceText: Data?
        var sourceDigest: String?

        init(key: String, libraryID: String, categoryID: String, name: String, summary: String, symbol: String, media: String, order: Int, sourcePath: String, sourceText: Data?, sourceDigest: String?) {
            self.key = key
            self.libraryID = libraryID
            self.categoryID = categoryID
            self.name = name
            self.summary = summary
            self.symbol = symbol
            self.media = media
            self.order = order
            self.sourcePath = sourcePath
            self.sourceText = sourceText
            self.sourceDigest = sourceDigest
        }
    }

    @Model
    final class SceneRecord {
        #Unique<SceneRecord>([\.key])
        #Index<SceneRecord>([\.libraryID, \.categoryID, \.order])

        /// `<library>/<scene>`.
        // Kept in the history tombstone, so `changes(after:)` can name a deleted scene.
        @Attribute(.preserveValueOnDeletion)
        var key: String
        var libraryID: String
        var categoryID: String
        var sceneID: String
        var order: Int
        var name: String
        var summary: String
        /// The raw value of `SceneMeta.Kind`.
        var kind: String
        var tags: [String]
        var width: Int
        var height: Int
        var fps: Double
        var duration: Double
        /// The generator name; nil means authored.
        var originGenerator: String?
        /// The ref (`<library>/<scene>`) of the source scene of a linked copy; nil for a scene that is not a linked copy
        /// (I-APP-LINK-1). The source is never itself a linked copy. Not in `init`: a new row is not a copy until `createLink` sets it.
        var linkSource: String? = nil
        var digest: String
        var revision: Int
        /// The path of the scene file relative to the library folder, such as `categories/live/scenes/welcome.lumen.json`.
        var sourcePath: String
        /// The SHA-256 of the bytes of the scene file at the last import or export, lowercase hex. nil for a scene that
        /// was never imported or exported. A store change keeps it.
        var sourceDigest: String?
        /// True when the store has NOT changed the scene since the last import or export: its `SceneBlobRecord` has
        /// `sourceText` (I-APP-DB-3). Every code that sets or clears `sourceText` of the blob sets this flag too.
        var sourceKept: Bool
        var componentTypes: [String]
        var nodeCount: Int
        var createdAt: Date
        var updatedAt: Date

        init(
            key: String, libraryID: String, categoryID: String, sceneID: String, order: Int, name: String, summary: String,
            kind: String, tags: [String], width: Int, height: Int, fps: Double, duration: Double, originGenerator: String?,
            digest: String, revision: Int, sourcePath: String, sourceDigest: String?, sourceKept: Bool, componentTypes: [String], nodeCount: Int,
            createdAt: Date, updatedAt: Date
        ) {
            self.key = key
            self.libraryID = libraryID
            self.categoryID = categoryID
            self.sceneID = sceneID
            self.order = order
            self.name = name
            self.summary = summary
            self.kind = kind
            self.tags = tags
            self.width = width
            self.height = height
            self.fps = fps
            self.duration = duration
            self.originGenerator = originGenerator
            self.digest = digest
            self.revision = revision
            self.sourcePath = sourcePath
            self.sourceDigest = sourceDigest
            self.sourceKept = sourceKept
            self.componentTypes = componentTypes
            self.nodeCount = nodeCount
            self.createdAt = createdAt
            self.updatedAt = updatedAt
        }
    }

    /// The big bytes of one scene, apart from its summary row, so that a listing never loads them. One blob for each scene,
    /// with the same `key`. Written with the scene row by `insertScene`; deleted with it.
    @Model
    final class SceneBlobRecord {
        #Unique<SceneBlobRecord>([\.key])

        /// `<library>/<scene>`.
        var key: String
        /// `SceneCanonical.data` of the document.
        var document: Data
        /// The bytes of the scene file at the last import or export; nil after a store change (I-APP-DB-3).
        var sourceText: Data?

        init(key: String, document: Data, sourceText: Data?) {
            self.key = key
            self.document = document
            self.sourceText = sourceText
        }
    }

    @Model
    final class RevisionRecord {
        #Unique<RevisionRecord>([\.sceneKey, \.revision])
        #Index<RevisionRecord>([\.sceneKey, \.revision])

        var sceneKey: String
        var revision: Int
        var digest: String
        var label: String
        /// The raw value of `EditAuthor`.
        var author: String
        var date: Date
        var opCount: Int
        /// JSON of `[SceneOp]`: the edit that made this revision.
        var forward: Data
        /// JSON of `[SceneOp]`: the edit that undoes it.
        var inverse: Data
        /// True when the revision has a snapshot, in its `RevisionBlobRecord`. Revision 1: the document it created. A revision
        /// that has no operation list (an import update, a `revert`, the undo of such a revision): the document BEFORE it,
        /// which is the target of its undo; its `inverse` is empty. False for a revision made by `commit` or by the undo of one.
        /// To step back through a revision: use its snapshot when it has one (and `revision > 1`), else apply its `inverse`.
        var hasSnapshot: Bool

        init(sceneKey: String, revision: Int, digest: String, label: String, author: String, date: Date, opCount: Int, forward: Data, inverse: Data, hasSnapshot: Bool) {
            self.sceneKey = sceneKey
            self.revision = revision
            self.digest = digest
            self.label = label
            self.author = author
            self.date = date
            self.opCount = opCount
            self.forward = forward
            self.inverse = inverse
            self.hasSnapshot = hasSnapshot
        }
    }

    /// The snapshot of one revision (`RevisionRecord.hasSnapshot`), apart from the revision row, so that
    /// `revisions(of:limit:)` never loads it. Measured on 10 snapshots of 1 MB: `propertiesToFetch` still grew the heap by
    /// 19.5 MB; `@Attribute(.externalStorage)` on the snapshot grew it by 1 MB, but CoreData logged "Failed to clone external
    /// data reference" during reads in parallel test runs; this model grew it by 1 to 2 MB.
    @Model
    final class RevisionBlobRecord {
        #Unique<RevisionBlobRecord>([\.sceneKey, \.revision])

        var sceneKey: String
        var revision: Int
        /// Canonical document bytes.
        var snapshot: Data

        init(sceneKey: String, revision: Int, snapshot: Data) {
            self.sceneKey = sceneKey
            self.revision = revision
            self.snapshot = snapshot
        }
    }

    /// A tombstone of a scene that the store deleted after it was imported. Import does not create the scene again: a file
    /// whose bytes still hash to `sourceDigest` counts as unchanged, and a file that changed is a conflict. Written by `delete`
    /// only for a scene that has a `sourceDigest`; removed when the scene is created again by `create`.
    @Model
    final class DeletedSceneRecord {
        #Unique<DeletedSceneRecord>([\.key])

        /// `<library>/<scene>`.
        var key: String
        /// The `sourceDigest` of the scene at its deletion.
        var sourceDigest: String
        var date: Date

        init(key: String, sourceDigest: String, date: Date) {
            self.key = key
            self.sourceDigest = sourceDigest
            self.date = date
        }
    }

    /// One value of the store that is not a scene: `seedLibrariesDirectory`, the absolute path that the app writes at launch.
    @Model
    final class SettingRecord {
        #Unique<SettingRecord>([\.key])

        var key: String
        var value: String

        init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }
}

typealias FolderRecord = LumenSchemaV5.FolderRecord
typealias LibraryRecord = LumenSchemaV5.LibraryRecord
typealias CategoryRecord = LumenSchemaV5.CategoryRecord
typealias SceneRecord = LumenSchemaV5.SceneRecord
typealias RevisionRecord = LumenSchemaV5.RevisionRecord
typealias DeletedSceneRecord = LumenSchemaV5.DeletedSceneRecord
typealias SceneBlobRecord = LumenSchemaV5.SceneBlobRecord
typealias RevisionBlobRecord = LumenSchemaV5.RevisionBlobRecord
typealias SettingRecord = LumenSchemaV5.SettingRecord

/// The schema history: versions 2, 3, 4 and 5, in this order, with three lightweight stages. Version 3 removes four optional columns
/// (`frameX`, `frameY`, `canvasDigest`, `canvasText`), so the stage V2 to V3 drops their values and keeps every row. Version 4
/// adds the model `FolderRecord` and the optional column `LibraryRecord.folderID`; version 5 adds the optional column
/// `SceneRecord.linkSource`. Each of these two stages adds a column that is nil for every row; no row changes.
/// Version 1 is NOT in the plan (its file `SchemaV1.swift` is removed): the models of version 3 are the models of version 1 (version 2
/// only added those four columns), so the two versions have the same checksum, and SwiftData rejects a plan that lists both
/// ("Duplicate version checksums across stages"). No store of version 1 exists.
enum LumenMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [LumenSchemaV2.self, LumenSchemaV3.self, LumenSchemaV4.self, LumenSchemaV5.self] }
    static var stages: [MigrationStage] {
        [
            .lightweight(fromVersion: LumenSchemaV2.self, toVersion: LumenSchemaV3.self),
            .lightweight(fromVersion: LumenSchemaV3.self, toVersion: LumenSchemaV4.self),
            .lightweight(fromVersion: LumenSchemaV4.self, toVersion: LumenSchemaV5.self)
        ]
    }
}

// MARK: Named fetches. Only this target writes a `#Predicate` (I-APP-DB-1).

extension SceneRecord {
    /// Ensures: every linked copy (`linkSource != nil`), by `key`.
    static func allLinked() -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(predicate: #Predicate { $0.linkSource != nil }, sortBy: [SortDescriptor(\.key)])
    }

    /// Ensures: the linked copies of the scene with key `source` (`linkSource == source`), by `key`.
    static func linkedTo(_ source: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(predicate: #Predicate { $0.linkSource == source }, sortBy: [SortDescriptor(\.key)])
    }

    /// Ensures: matches the one scene with `key`, or none; at most one row (the key is unique).
    static func byKey(_ key: String) -> FetchDescriptor<SceneRecord> {
        var descriptor = FetchDescriptor<SceneRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return descriptor
    }

    /// Ensures: matches the scene row with this persistent identifier (a history change names rows this way), or none.
    static func byPersistentID(_ id: PersistentIdentifier) -> FetchDescriptor<SceneRecord> {
        var descriptor = FetchDescriptor<SceneRecord>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return descriptor
    }

    /// Ensures: the scenes of one category that have `kind` (the raw value of `SceneMeta.Kind`), by `order`, then `sceneID`.
    static func inCategory(library: String, category: String, kind: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(
            predicate: #Predicate { $0.libraryID == library && $0.categoryID == category && $0.kind == kind },
            sortBy: [SortDescriptor(\.order), SortDescriptor(\.sceneID)]
        )
    }

    /// Ensures: the scenes of one category, by `order`, then `sceneID`.
    static func inCategory(library: String, category: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(
            predicate: #Predicate { $0.libraryID == library && $0.categoryID == category },
            sortBy: [SortDescriptor(\.order), SortDescriptor(\.sceneID)]
        )
    }

    /// Ensures: every scene of one library, for `fetchCount` (no order).
    static func countInLibrary(_ library: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(predicate: #Predicate { $0.libraryID == library })
    }

    /// Ensures: every scene of one library, by `categoryID`, `order`, then `sceneID`.
    static func inLibrary(_ library: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(
            predicate: #Predicate { $0.libraryID == library },
            sortBy: [SortDescriptor(\.categoryID), SortDescriptor(\.order), SortDescriptor(\.sceneID)]
        )
    }


    /// Ensures: the scenes of one library that have `kind`, by `categoryID`, `order`, then `sceneID`.
    static func inLibrary(_ library: String, kind: String) -> FetchDescriptor<SceneRecord> {
        FetchDescriptor<SceneRecord>(
            predicate: #Predicate { $0.libraryID == library && $0.kind == kind },
            sortBy: [SortDescriptor(\.categoryID), SortDescriptor(\.order), SortDescriptor(\.sceneID)]
        )
    }
}

extension SceneBlobRecord {
    /// Ensures: matches the one blob with `key`, or none.
    static func byKey(_ key: String) -> FetchDescriptor<SceneBlobRecord> {
        var descriptor = FetchDescriptor<SceneBlobRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return descriptor
    }

    /// Ensures: every blob, with only `key` and `document` loaded (not `sourceText`, the bytes of the scene file).
    static func documents() -> FetchDescriptor<SceneBlobRecord> {
        var descriptor = FetchDescriptor<SceneBlobRecord>()
        descriptor.propertiesToFetch = [\.key, \.document]
        return descriptor
    }
}

extension RevisionBlobRecord {
    /// Ensures: matches the snapshot of revision `revision` of the scene, or none.
    static func at(sceneKey: String, revision: Int) -> FetchDescriptor<RevisionBlobRecord> {
        var descriptor = FetchDescriptor<RevisionBlobRecord>(predicate: #Predicate { $0.sceneKey == sceneKey && $0.revision == revision })
        descriptor.fetchLimit = 1
        return descriptor
    }

    /// Ensures: every snapshot of the scene.
    static func all(sceneKey: String) -> FetchDescriptor<RevisionBlobRecord> {
        FetchDescriptor<RevisionBlobRecord>(predicate: #Predicate { $0.sceneKey == sceneKey })
    }
}

extension SettingRecord {
    /// Ensures: matches the one setting with `key`, or none.
    static func byKey(_ key: String) -> FetchDescriptor<SettingRecord> {
        var descriptor = FetchDescriptor<SettingRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return descriptor
    }
}

extension RevisionRecord {
    /// Requires: `limit >= 1`.
    /// Ensures: at most `limit` revisions of the scene, highest `revision` first. A revision row has no snapshot.
    static func newestFirst(sceneKey: String, limit: Int) -> FetchDescriptor<RevisionRecord> {
        var descriptor = FetchDescriptor<RevisionRecord>(
            predicate: #Predicate { $0.sceneKey == sceneKey },
            sortBy: [SortDescriptor(\.revision, order: .reverse)]
        )
        descriptor.fetchLimit = max(limit, 1)
        return descriptor
    }

    /// Ensures: every revision of the scene, highest `revision` first.
    static func all(sceneKey: String) -> FetchDescriptor<RevisionRecord> {
        FetchDescriptor<RevisionRecord>(
            predicate: #Predicate { $0.sceneKey == sceneKey },
            sortBy: [SortDescriptor(\.revision, order: .reverse)]
        )
    }

    /// Ensures: matches the one revision `revision` of the scene, or none.
    static func at(sceneKey: String, revision: Int) -> FetchDescriptor<RevisionRecord> {
        var descriptor = FetchDescriptor<RevisionRecord>(
            predicate: #Predicate { $0.sceneKey == sceneKey && $0.revision == revision }
        )
        descriptor.fetchLimit = 1
        return descriptor
    }
}

extension DeletedSceneRecord {
    /// Ensures: matches the one tombstone with `key`, or none.
    static func byKey(_ key: String) -> FetchDescriptor<DeletedSceneRecord> {
        var descriptor = FetchDescriptor<DeletedSceneRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return descriptor
    }
}

extension FolderRecord {
    /// Ensures: every folder, by `order`, then `id`.
    static func all() -> FetchDescriptor<FolderRecord> {
        FetchDescriptor<FolderRecord>(sortBy: [SortDescriptor(\.order), SortDescriptor(\.id)])
    }

    /// Ensures: matches the one folder with `id`, or none.
    static func byID(_ id: String) -> FetchDescriptor<FolderRecord> {
        var descriptor = FetchDescriptor<FolderRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return descriptor
    }
}

extension LibraryRecord {
    /// Ensures: the libraries whose `folderID` is `folder`, by `order`, then `id`.
    static func inFolder(_ folder: String) -> FetchDescriptor<LibraryRecord> {
        FetchDescriptor<LibraryRecord>(predicate: #Predicate { $0.folderID == folder }, sortBy: [SortDescriptor(\.order), SortDescriptor(\.id)])
    }

    /// Ensures: every library, by `order`, then `id`.
    static func all() -> FetchDescriptor<LibraryRecord> {
        FetchDescriptor<LibraryRecord>(sortBy: [SortDescriptor(\.order), SortDescriptor(\.id)])
    }

    /// Ensures: matches the one library with `id`, or none.
    static func byID(_ id: String) -> FetchDescriptor<LibraryRecord> {
        var descriptor = FetchDescriptor<LibraryRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return descriptor
    }
}

extension DefaultHistoryTransaction {
    /// Ensures: the transactions that the store wrote before `date`.
    static func before(_ date: Date) -> HistoryDescriptor<DefaultHistoryTransaction> {
        HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.timestamp < date })
    }

    /// Ensures: the transactions after `token`, or all of them when `token` is nil.
    static func after(_ token: DefaultHistoryToken?) -> HistoryDescriptor<DefaultHistoryTransaction> {
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let token { descriptor.predicate = #Predicate { $0.token > token } }
        return descriptor
    }
}

extension CategoryRecord {
    /// Ensures: the categories of one library, by `order`, then `categoryID`.
    static func inLibrary(_ library: String) -> FetchDescriptor<CategoryRecord> {
        FetchDescriptor<CategoryRecord>(
            predicate: #Predicate { $0.libraryID == library },
            sortBy: [SortDescriptor(\.order), SortDescriptor(\.categoryID)]
        )
    }

    /// Ensures: matches the one category with `key` (`<library>/<category>`), or none.
    static func byKey(_ key: String) -> FetchDescriptor<CategoryRecord> {
        var descriptor = FetchDescriptor<CategoryRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return descriptor
    }
}
