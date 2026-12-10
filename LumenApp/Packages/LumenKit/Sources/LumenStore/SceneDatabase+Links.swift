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
        fatalError("not implemented")
    }

    /// Ends the link of a copy. The scene stays where it is with its document, digest, revision and history; only the link goes.
    /// - Ensures: `summary(ref).link == nil`; the manifest of its category is invalidated (an export drops it from `links`); the page
    ///   digest does not change; the next `commit` of the scene works.
    /// - Ensures: an `unlink` of a scene that is not a linked copy changes nothing and returns its summary (idempotent).
    /// - Throws: `.closed`; `.readOnly`; `.notFound(ref)`; `.io`.
    public func unlink(_ ref: SceneRef) throws -> SceneSummary {
        fatalError("not implemented")
    }

    /// The linked copies of `source`, by ref. Empty when it has none or when `source` is not in the store.
    /// - Throws: `.closed`; `.io`.
    public func copies(of source: SceneRef) throws -> [SceneSummary] {
        fatalError("not implemented")
    }

    // MARK: Internal steps, called inside `writing` by the source writes listed above.

    /// Writes `SceneLink.synced(document, ...)` into each copy of `source` whose digest differs, as a new revision with the document
    /// before as its snapshot and no ops (the form of `revert`), label `Linked: <label>`, author `author`; `sourceText` of each
    /// changed copy is nil. A copy whose digest already matches gets no revision.
    /// - Requires: inside `writing`; `document` is the new document of `source`, already validated.
    /// - Ensures: the refs of the copies that changed, by ref.
    func syncCopies(of source: SceneRecord, to document: SceneDocument, label: String, author: EditAuthor) throws -> [SceneRef] {
        fatalError("not implemented")
    }

    /// The copies of the scene with key `sourceKey` become plain scenes: `linkSource` nil, document kept, the manifests of their
    /// categories invalidated. Called before the source row goes (`delete`, `deletePage`, `deleteLibrary`).
    /// - Requires: inside `writing`.
    func releaseCopies(of sourceKey: String) throws {
        fatalError("not implemented")
    }

    /// Points the copies of `oldKey` at `newKey` (`movePage` changed the ref of the source). Documents do not change.
    /// - Requires: inside `writing`.
    func retargetCopies(from oldKey: String, to newKey: String) throws {
        fatalError("not implemented")
    }

    /// Throws `.linkedCopy` when `record` is a linked copy. The guard of `commit`, `undo` and `revert`.
    func requireNotCopy(_ record: SceneRecord) throws {
        fatalError("not implemented")
    }
}
