import Foundation
import LumenComponents
import LumenEdit
import SwiftData

// Folders of design files and the libraries in them (I-APP-DB-4). A folder only groups libraries: a library id stays unique in the
// whole store, `SceneRef` stays `<library>/<scene>` and a page key stays `<library>/<category>`. Each write below is ONE transaction
// (`writing`): any error rolls the context back and changes nothing.

extension SceneDatabase {
    func folderRecord(_ id: String) throws -> FolderRecord {
        guard let record = try fetch(FolderRecord.byID(id)).first else { throw StoreError.unknownFolder(id) }
        return record
    }

    // MARK: Reads

    /// - Ensures: every folder, by `order`, then `id`, each with the number of libraries that name it.
    /// - Throws: `.closed`; `.io`.
    public func folders() throws -> [FolderSummary] {
        _ = try openState()
        return try fetch(FolderRecord.all()).map { record in
            record.summaryValue(libraryCount: try count(LibraryRecord.inFolder(record.id)))
        }
    }

    // MARK: Writes

    /// - Requires: role `.writer`; `manifest.id` passes `LibraryLoader.isValidID`.
    /// - Ensures: the folder exists with the fields of `manifest`. A new folder has no `sourceText` and no `sourceDigest`. An
    ///   existing folder whose fields change gets `sourceText == nil` (a store change); an upsert with equal fields changes nothing.
    /// - Ensures: a change reaches `changeSet(after:)` as `librariesChanged`.
    /// - Throws: `.closed`; `.readOnly`; `.invalidID(manifest.id)`.
    public func upsertFolder(_ manifest: FolderManifest) throws {
        _ = try writeState()
        guard LibraryLoader.isValidID(manifest.id) else { throw StoreError.invalidID(manifest.id) }
        let fields = FolderFields(manifest)
        try writing {
            if let record = try fetch(FolderRecord.byID(manifest.id)).first {
                if !fields.matches(record) {
                    fields.write(to: record)
                    record.sourceText = nil
                }
            } else {
                modelContext.insert(fields.newRecord(manifestID: manifest.id, source: nil))
            }
        }
    }

    /// - Ensures: the folder row is gone. No library, category or scene changes.
    /// - Throws: `.closed`; `.readOnly`; `.unknownFolder(id)`; `.folderInUse(folder:libraries:)` when a library still names the folder
    ///   (nothing changes; move the libraries out with `setFolder(ofLibrary:to:)` first).
    public func deleteFolder(_ id: String) throws {
        _ = try writeState()
        try writing {
            let record = try folderRecord(id)
            let members = try fetch(LibraryRecord.inFolder(id)).map(\.id)
            guard members.isEmpty else { throw StoreError.folderInUse(folder: id, libraries: members) }
            modelContext.delete(record)
        }
    }

    /// Creates an empty library. Its categories come later: `upsertCategory`, or `movePage` from another library.
    /// - Requires: `rootKind` is `seed`, `user` or `external`, and `assetRoot` is the path that goes with it (see
    ///   `LibraryRecord.rootKind`); `manifest.id` passes `LibraryLoader.isValidID`.
    /// - Ensures: the library has the fields of `manifest` (`manifest.categories` is ignored: a new library has none), `folderID == folder`,
    ///   `sourcePath == "library.json"`, no `sourceText` and no `sourceDigest`, so an export writes its `library.json`.
    /// - Throws: `.closed`; `.readOnly`; `.invalidID`; `.libraryExists(id)`; `.unknownFolder(folder)` (nothing changes); `.io` for another `rootKind`.
    @discardableResult
    public func createLibrary(_ manifest: LibraryManifest, folder: String?, rootKind: String, assetRoot: String) throws -> LibrarySummary {
        _ = try writeState()
        guard LibraryLoader.isValidID(manifest.id) else { throw StoreError.invalidID(manifest.id) }
        guard ["seed", "user", "external"].contains(rootKind) else {
            throw StoreError.io("rootKind must be seed, user or external, not \(rootKind).")
        }
        let fields = LibraryFields(manifest, rootKind: rootKind, assetRoot: assetRoot)
        return try writing {
            guard try fetch(LibraryRecord.byID(manifest.id)).isEmpty else { throw StoreError.libraryExists(manifest.id) }
            if let folder { _ = try folderRecord(folder) }
            let record = fields.newRecord(manifestID: manifest.id, source: nil)
            record.folderID = folder
            modelContext.insert(record)
            return LibrarySummary(id: record.id, name: record.name, summary: record.summary, symbol: record.symbol, order: record.order, sceneCount: 0, folderID: folder)
        }
    }

    /// `createLibrary(_:folder:rootKind:assetRoot:)` for a library whose directory is `directory`: the place (`seed`, `user` or
    /// `external`) comes from the directory as an import of that directory decides it (`importLibrary(from:...)`).
    /// - Throws: as `createLibrary(_:folder:rootKind:assetRoot:)`.
    @discardableResult
    public func createLibrary(_ manifest: LibraryManifest, folder: String?, at directory: URL) throws -> LibrarySummary {
        let state = try writeState()
        let place = try placement(of: directory, location: state.location)
        return try createLibrary(manifest, folder: folder, rootKind: place.kind, assetRoot: place.path)
    }

    /// Puts a library in a folder, or out of every folder (`folder == nil`). `library.json` does not change: the folder is the
    /// parent directory on disk, so the next `exportLibrary` and `exportFolder` decide where the files go.
    /// - Throws: `.closed`; `.readOnly`; `.unknownLibrary(id)`; `.unknownFolder(folder)` (nothing changes).
    public func setFolder(ofLibrary id: String, to folder: String?) throws {
        _ = try writeState()
        try writing {
            let record = try libraryRecord(id)
            if let folder { _ = try folderRecord(folder) }
            if record.folderID != folder { record.folderID = folder }
        }
    }

    /// - Ensures: the library row is gone.
    /// - Throws: `.closed`; `.readOnly`; `.unknownLibrary(id)`; `.libraryNotEmpty(library:categories:)` when the library still has a
    ///   category (nothing changes; move the pages out with `movePage`, or remove them with `deletePage`).
    /// - Ensures (I-APP-LINK-1): the library has no scene left, so it is the source of no copy; nothing to release.
    public func deleteLibrary(_ id: String) throws {
        _ = try writeState()
        try writing {
            let record = try libraryRecord(id)
            let categories = try count(CategoryRecord.inLibrary(id))
            guard categories == 0 else { throw StoreError.libraryNotEmpty(library: id, categories: categories) }
            modelContext.delete(record)
        }
    }

    // MARK: Files

    /// - Returns: the `FolderManifest` of `directory` with the bytes that were read; nil when the directory has no `folder.json`.
    /// - Throws: `.io` when `folder.json` is not JSON, has another `schemaVersion` or a bad id.
    func readFolderManifest(in directory: URL) throws -> (data: Data, manifest: FolderManifest)? {
        let url = directory.appendingPathComponent(FolderManifest.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data: Data
        let manifest: FolderManifest
        do {
            data = try Data(contentsOf: url)
            manifest = try JSONDecoder().decode(FolderManifest.self, from: data)
        } catch {
            throw StoreError.io("Cannot read \(url.path): \(error.localizedDescription)")
        }
        guard manifest.schemaVersion == FolderManifest.currentSchemaVersion, LibraryLoader.isValidID(manifest.id) else {
            throw StoreError.io("\(url.path) has an unsupported schemaVersion or a bad id.")
        }
        return (data, manifest)
    }

    /// Reads a `folder.json` into the store by the rules of the manifests (I-APP-DB-3): a new folder is created with its bytes; a file
    /// whose bytes equal `sourceDigest` changes nothing; a file that changed while the store did not change the folder updates it;
    /// a file that changed while the store changed the folder is a conflict (nothing changes).
    /// - Returns: true when the file is a conflict.
    func importFolderRecord(_ manifest: FolderManifest, data: Data) throws -> Bool {
        let source = SourceBytes(data)
        let fields = FolderFields(manifest)
        guard let record = try fetch(FolderRecord.byID(manifest.id)).first else {
            modelContext.insert(fields.newRecord(manifestID: manifest.id, source: source))
            return false
        }
        let sameContent = record.sourceDigest == source.digest ? true : fields.matches(record)
        switch decide(storedDigest: record.sourceDigest, storeUnchanged: record.sourceText != nil, fileDigest: source.digest, sameContent: { sameContent }) {
        case .unchanged: return false
        case .setSource:
            record.sourceText = source.data
            record.sourceDigest = source.digest
            return false
        case .update:
            fields.write(to: record)
            record.sourceText = source.data
            record.sourceDigest = source.digest
            return false
        case .conflict: return true
        }
    }

    /// Reads the `folder.json` of a folder directory into the store. It does not read the libraries below it: import each of them with
    /// `importLibrary(from:author:generatedScenes:)`, which also reads the `folder.json` of its parent.
    /// - Requires: role `.writer`; `directory` has a valid `folder.json`.
    /// - Ensures: the folder exists with the fields of the file (the rules of `importFolderRecord`); the libraries are not touched.
    /// - Returns: `["folder.json"]` when the file is a conflict (the store changed the folder and the file changed too; the store keeps
    ///   its version), else `[]`.
    /// - Throws: `.closed`; `.readOnly`; `.io` when `folder.json` is missing or invalid.
    public func importFolder(from directory: URL) throws -> [String] {
        _ = try writeState()
        guard let (data, manifest) = try readFolderManifest(in: directory) else {
            throw StoreError.io("Cannot read \(directory.appendingPathComponent(FolderManifest.fileName).path): the file does not exist.")
        }
        return try writing { try importFolderRecord(manifest, data: data) ? [FolderManifest.fileName] : [] }
    }

    /// Writes the `folder.json` of a folder to a directory.
    /// - Requires: `id` names a stored folder.
    /// - Ensures (I-APP-DB-3): a folder that did not change since its last import or export (`sourceText != nil`) writes its
    ///   `sourceText`, byte for byte; a changed or new folder is written by the canonical manifest encoder (sorted keys, pretty
    ///   printed, as `library.json`), and then `sourceText` and `sourceDigest` are set to the bytes written. The libraries of the folder
    ///   are not written: export each with `exportLibrary(_:to:)` into `<directory>/<library id>`.
    /// - Ensures: a file whose bytes on disk equal the bytes to write is skipped: an import then an export writes no file and returns `[]`.
    /// - Ensures: a reader writes the file and changes no row.
    /// - Returns: `["folder.json"]` when it wrote the file, else `[]`.
    /// - Throws: `.closed`; `.unknownFolder(id)`; `.io` when the file cannot be written.
    public func exportFolder(_ id: String, to directory: URL) throws -> [String] {
        let state = try openState()
        var written: [String] = []
        if state.role == .writer {
            try writing { try exportFolderFile(try folderRecord(id), to: directory, updatesSource: true, written: &written) }
        } else {
            try exportFolderFile(try folderRecord(id), to: directory, updatesSource: false, written: &written)
        }
        return written
    }

    private func exportFolderFile(_ record: FolderRecord, to directory: URL, updatesSource: Bool, written: inout [String]) throws {
        let bytes = try record.sourceText ?? encodeManifest(record.manifest)
        try writeIfChanged(bytes, path: FolderManifest.fileName, folder: directory, written: &written)
        if updatesSource, record.sourceText == nil {
            record.sourceText = bytes
            record.sourceDigest = sha256Hex(bytes)
        }
    }

    /// The folder that a library directory belongs to by its place on disk: the `folder.json` of its parent. Sets `folderID` of the
    /// library `id` from it, as an import does: a new library, or one with no folder yet, takes the folder; a library that the store
    /// put in another folder keeps it and the import notes it in `tally.issues`.
    func adoptFolder(_ folderID: String, forLibrary id: String, tally: inout ImportTally) throws {
        guard let record = try fetch(LibraryRecord.byID(id)).first else { return }
        if record.folderID == nil {
            record.folderID = folderID
        } else if record.folderID != folderID {
            tally.issues.append("library \(id) is in folder \(record.folderID ?? "") in the store and in folder \(folderID) on disk; the store keeps its folder.")
        }
    }
}

extension SceneDatabase {
    /// The `folder.json` in the parent directory of a library directory, or nil when the parent has none.
    /// - Throws: `.io` for a `folder.json` that cannot be used.
    func parentFolder(of libraryDirectory: URL) throws -> (data: Data, manifest: FolderManifest)? {
        try readFolderManifest(in: libraryDirectory.deletingLastPathComponent())
    }
}
