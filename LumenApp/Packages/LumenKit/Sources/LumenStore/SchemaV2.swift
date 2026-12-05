import Foundation
import SwiftData

// FROZEN. The shapes of the store schema version 2.0.0, kept so that a store file written by version 2 opens and migrates to
// version 3 (`LumenMigrationPlan`). Do not edit a model here: a change is a new `VersionedSchema` in `Schema.swift`.
// Only `LumenMigrationPlan` and the migration test use these types. Version 3 removed `SceneRecord.frameX`, `frameY`,
// `LibraryRecord.canvasDigest` and `canvasText`: frames have no stored place (I-APP-PAGE-1).

/// Version 2.0.0 of the store schema: version 1 plus the places of frames and the digest of `canvas.json`.
enum LumenSchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            LibraryRecord.self, CategoryRecord.self, SceneRecord.self, SceneBlobRecord.self, RevisionRecord.self,
            RevisionBlobRecord.self, DeletedSceneRecord.self, SettingRecord.self
        ]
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
        /// The SHA-256 of the bytes of `canvas.json` at the last import or export, lowercase hex; nil when the library had no
        /// such file then (I-APP-DB-3). A place change does not touch it. The store counts its places as unchanged since then
        /// when the SHA-256 of `LibraryCanvasManifest.encoded()` of its places equals it (the export writes that form).
        var canvasDigest: String?
        /// The bytes of `canvas.json` at the last import or export; nil when the library had no such file then. The export writes
        /// them again while the stored places still equal what they decode to (byte identity for a hand-formatted file).
        var canvasText: Data?

        init(id: String, name: String, summary: String, symbol: String, order: Int, assetsFolder: String?, assetRoot: String, rootKind: String, sourcePath: String, sourceText: Data?, sourceDigest: String?) {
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
        /// The stored place of the frame on its page: the top-left corner, in scene pixels (I-APP-PAGE-2: a page has a place
        /// for every scene, or for none). Both nil, or both set. nil: the page has no stored place (`PageLayout.automatic`).
        var frameX: Double?
        var frameY: Double?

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
