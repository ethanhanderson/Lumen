import Foundation
import LumenComponents
import LumenEdit

// File exchange between the store and a library folder (`library.json`, `categories/<id>/category.json`,
// `categories/<id>/scenes/<scene>.lumen.json`). The library JSON files stay the source of truth for hand-made
// scenes; the store is the working copy.
//
// I-APP-DB-3 rests on the source fields of `LibraryRecord`, `CategoryRecord` and `SceneRecord` (see `Schema.swift`):
// `sourcePath`, `sourceText`, `sourceDigest`. "The store changed the record" means `sourceText == nil`.
// Two encoders write files: `SceneCanonical` for a scene, and sorted-keys pretty-printed JSON for a manifest.

extension SceneDatabase {
    /// Reads a library folder into the store. It NEVER overwrites a store edit (I-APP-DB-3).
    ///
    /// Rules, for each scene file in the order of the manifests (a manifest file follows the same rules 2 to 5, with no
    /// revision and no tombstone: it updates the record, or lists a conflict):
    /// 1. The scene is not in the store: create it (revision 1 with a snapshot, `sourcePath`, `sourceText`, `sourceDigest`
    ///    set). If a `DeletedSceneRecord` has this key, the store deleted the scene, and the scene is NOT created again: when
    ///    the `sourceDigest` of the tombstone equals the SHA-256 of the file, the file did not change and it counts in
    ///    `unchanged`; when the file changed, its path is listed in `conflicts`. (A store `create` of the scene removes the
    ///    tombstone.)
    /// 2. The SHA-256 of the file equals `sourceDigest`: the file did not change. Nothing happens, even if the store changed
    ///    the scene (`unchanged`).
    /// 3. The file changed, and `SceneDigest.of` its document equals the stored digest: only the bytes differ. Set
    ///    `sourceText` and `sourceDigest`; no revision (`unchanged`).
    /// 4. The file changed, the stored scene did NOT change since its last import or export (`sourceText != nil`): update it.
    ///    One new revision by `author` with label `Import`, whose snapshot is the previous document, so `undo` works
    ///    (`updated`).
    /// 5. The file changed AND the store changed (`sourceText == nil`, including a scene that has no `sourceDigest`): do not
    ///    import it. Its path is listed in `conflicts`. Nothing changes.
    /// 6. The scene is in the store, in another category than the one whose `category.json` lists the file. If the store changed
    ///    it (a `move`): an unchanged file (rule 2) counts in `unchanged` and the scene stays where the store put it; a changed file is
    ///    listed in `conflicts` and nothing changes. If the store did not change it, the file is in the wrong place: an issue.
    ///
    /// Order. A new category, and a category whose `category.json` changed while the store did not change it, takes the order of its
    /// scenes from the file. The `category.json` is the file with its fields and its list of scene files in order: a file whose only
    /// change is the order of `scenes` is such a change (a conflict when the store changed the category). In the same way the
    /// `library.json` is the file with its fields and its list of category files in order. A category takes the order of its place
    /// in `library.json` also when its own file did not change, as long as the store did not change the library record
    /// (`upsertCategory` with a new category or a new order does) and `library.json` is not in conflict.
    ///
    /// A category that the store has and `library.json` no longer lists stays in the store with its scenes; a line in `issues`
    /// names it. The store never removes a category or a scene because a file is gone.
    /// A new library takes its place from `folder`: `seed` when it is inside the seed folder (`StoreLocation.seedLibrariesDirectory`,
    /// else the setting `seedLibrariesDirectory`), `user` when inside `StoreLocation.userLibrariesDirectory` (both with a path relative
    /// to that folder), else `external` with the absolute path of `folder`.
    ///
    /// Folders of design files (I-APP-DB-4). When the PARENT directory of `folder` has a `folder.json`, the import reads that file into
    /// the store by the same rules as a manifest (a new folder is created; a conflict is listed in `conflicts` as `../folder.json`)
    /// and the library takes that folder: a new library, or one with no folder yet, gets `folderID`; a library that the store put in
    /// another folder keeps it and a line in `issues` says so. A parent with no `folder.json` (the old layout) changes no `folderID`.
    /// A `folder.json` that cannot be read is an `.io` error before anything changes.
    /// - Requires: role `.writer`; `folder` has a valid `library.json`.
    ///
    /// A file `canvas.json` in the folder (an old store format that held the places of frames) is ignored: import never reads it, and
    /// no issue and no conflict names it. Frames have no stored place (I-APP-PAGE-1).
    /// - Ensures: the library, its categories, and its scenes exist in the store in the order of the manifests.
    /// - Ensures: the origin of a scene that is created or updated is `.generated(by: generatedScenes[sceneID])` when the map has the id, else `.authored`.
    /// - Ensures: a file that cannot be read or fails `SceneValidator` is listed in `issues`; the import goes on.
    /// - Ensures (I-APP-LINK-1): a scene that the `links` map of its `category.json` names is stored as a linked copy of that source
    ///   (also when the source is in a library that is not imported yet: the link waits, and the copy keeps the document of its file).
    ///   A scene that the map does not name and that the store holds as a copy is unlinked only when the `category.json` was taken
    ///   (not in conflict). After the scenes of the library are written, each copy whose source is in the store is synced
    ///   (`syncCopies`), and an updated source syncs its copies in other libraries too.
    /// - Ensures: any error rolls the context back and changes nothing.
    /// - Throws: `.closed`; `.readOnly`; `.io` when `library.json` is missing or invalid.
    public func importLibrary(from folder: URL, author: EditAuthor, generatedScenes: [String: String]) throws -> ImportReport {
        let state = try writeState()
        let (data, manifest) = try readLibraryManifest(in: folder)
        let parent = try parentFolder(of: folder)
        return try writing {
            var tally = ImportTally()
            if let parent {
                if try importFolderRecord(parent.manifest, data: parent.data) { tally.conflicts.append("../\(FolderManifest.fileName)") }
            }
            let accepted = try importLibraryRecord(manifest, data: data, folder: folder, location: state.location, tally: &tally)
            if let parent { try adoptFolder(parent.manifest.id, forLibrary: manifest.id, tally: &tally) }
            let context = ImportContext(
                folder: folder, libraryID: manifest.id, author: author, generated: generatedScenes, catalog: state.catalog,
                followsLibraryOrder: accepted
            )
            var seen = Set<String>()
            for (index, path) in manifest.categories.enumerated() {
                if let id = try importCategory(path: path, index: index, context: context, tally: &tally) { seen.insert(id) }
            }
            try noteUnlistedCategories(listed: manifest.categories, seen: seen, context: context, tally: &tally)
            try syncLinks(touching: manifest.id, author: author)
            return ImportReport(
                library: manifest.id, created: tally.created, updated: tally.updated, unchanged: tally.unchanged,
                issues: tally.issues, conflicts: tally.conflicts
            )
        }
    }

    /// Writes a library from the store to a folder.
    /// - Requires: `id` names a stored library.
    /// - Ensures: writes `library.json`, each `category.json`, and each `*.lumen.json` at the record's `sourcePath`; returns the
    ///   paths, relative to `folder`, of the files that it wrote.
    /// - Ensures (I-APP-DB-3): a record whose content did not change since the last import or export (`sourceText != nil`)
    ///   writes its `sourceText` bytes, byte for byte. A record that changed or is new (`sourceText == nil`) is written by
    ///   the ONE canonical encoder (`SceneCanonical.data` for a scene; sorted-keys pretty-printed JSON for a manifest),
    ///   and then `sourceText` and `sourceDigest` are set to the bytes that were written.
    /// - Ensures: it never writes, changes or deletes a `canvas.json` (frames have no stored place, I-APP-PAGE-1).
    /// - Ensures: a file is skipped (not written, not listed) when its bytes on disk already equal the bytes to write.
    ///   A library that was imported and not edited writes NO file and returns `[]`.
    /// - Ensures: a reader writes the files but changes no row: it sets no source field (it could not save them).
    /// - Ensures: a failed `save()` of the updated source fields rolls the context back and throws `.io`.
    /// - Ensures (I-APP-LINK-1): each `category.json` has `links` (copy scene id to source ref) for the linked copies of the category,
    ///   and no `links` key when it has none, so the bytes of a library with no copy do not change. A copy is also written as its
    ///   full scene file, so a tool that reads files without the store still renders it.
    /// - Throws: `.closed`; `.unknownLibrary(id)`; `.io` when a file cannot be written.
    public func exportLibrary(_ id: String, to folder: URL) throws -> [String] {
        try exportLibrary(id, to: folder, canonical: false)
    }

    /// Writes a library from the store to a folder, as `exportLibrary(_:to:)`, with one option.
    /// - Requires: `id` names a stored library.
    /// - Ensures: with `canonical == true` every scene file is written by `SceneCanonical.data` (pretty, sorted keys, as
    ///   `SceneStore.save` writes), even when its `sourceText` is known. Manifests are written as in the normal export.
    /// - Ensures: with `canonical == true`, and for a reader, the call changes no row: no `sourceText` and no `sourceDigest` is set.
    ///   It is a read-only verification export. With `false` it is the two-argument method.
    /// - Throws: `.closed`; `.unknownLibrary(id)`; `.io` when a file cannot be written.
    public func exportLibrary(_ id: String, to folder: URL, canonical: Bool) throws -> [String] {
        let state = try openState()
        let library = try libraryRecord(id)
        var written: [String] = []
        if state.role == .writer, !canonical {
            try writing { try exportRecords(of: library, to: folder, canonical: false, updatesSource: true, written: &written) }
        } else {
            try exportRecords(of: library, to: folder, canonical: canonical, updatesSource: false, written: &written)
        }
        return written
    }

    /// Compares a library in the store with its folder.
    /// - Requires: `id` names a stored library.
    /// - Ensures: a `canvas.json` in the folder is ignored (no entry).
    /// - Ensures: one `LibraryDrift` for each file that exists on one side only, or whose scene digest differs;
    ///   sorted by `path`. Empty after an import with no edit. Changes no file and no row.
    /// - Throws: `.closed`; `.unknownLibrary(id)`.
    public func drift(of id: String, against folder: URL) throws -> [LibraryDrift] {
        _ = try openState()
        let library = try libraryRecord(id)
        var drifts: [LibraryDrift] = []
        var known = Set<String>()
        for expectation in try expectedFiles(of: library) {
            known.insert(expectation.path)
            if let kind = driftKind(of: expectation, in: folder) {
                drifts.append(LibraryDrift(path: expectation.path, kind: kind))
            }
        }
        for path in libraryFilePaths(in: folder) where !known.contains(path) {
            drifts.append(LibraryDrift(path: path, kind: .onlyInFolder))
        }
        return drifts.sorted { $0.path < $1.path }
    }
}
