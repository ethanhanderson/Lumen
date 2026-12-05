import Foundation
import LumenComponents
import LumenEdit
import LumenStore

// The handlers of the folder and library requests (`folder.*`, `library.create`, `library.organize`, and an import of a folder
// directory). A folder groups design files (libraries), a library is a design file, a category is a page, a scene is a frame
// (I-APP-DB-4). After each store change the canvas and the event stream hear of it: store first, then `LiveCanvas`, then the event
// (I-APP-EDIT-4).

/// The folders and libraries of the store as a whole: what a client reads again after `librariesChanged`.
struct LibraryShape: Equatable {
    var libraries: [LibrarySummary]
    var folders: [FolderSummary]
}

extension LocalSceneService {
    // MARK: Announcing

    func libraryShape() async -> LibraryShape? {
        guard let libraries = try? await store.libraries(), let folders = try? await store.folders() else { return nil }
        return LibraryShape(libraries: libraries, folders: folders)
    }

    /// Tells the canvas and the event stream that the design files changed.
    func announceLibraries() async {
        await canvas?.librariesChanged()
        emit(.librariesChanged)
    }

    /// `announceLibraries()` when the folders or the libraries differ from `before` (an import changes them only sometimes).
    func announceLibraries(since before: LibraryShape?) async {
        guard let before, let after = await libraryShape(), before != after else { return }
        await announceLibraries()
    }

    // MARK: Import of a library directory or a folder directory

    /// Imports `url`: a library directory (it has `library.json`) as `importTurn` does, or a folder directory (it has `folder.json`
    /// and no `library.json`): the folder, then each library directory in it, in the order of their names. Each library is marked
    /// with the generators of `GeneratedScenes` unless `generated` is given.
    func importPath(_ url: URL, generated: [String: String]) async throws -> LibraryResult {
        let before = await libraryShape()
        let result: LibraryResult
        if Self.isFolderDirectory(url) {
            result = .importedFolder(try await importFolderDirectory(url, generated: generated))
        } else {
            let marked = generated.isEmpty ? GeneratedScenes.generators(inLibraryFolder: url) : generated
            result = .imported(try await importTurn(folder: url, generatedScenes: marked))
        }
        await announceLibraries(since: before)
        return result
    }

    private func importFolderDirectory(_ url: URL, generated: [String: String]) async throws -> FolderImportReport {
        let conflicts = try await store.importFolder(from: url)
        var reports: [ImportReport] = []
        for directory in Self.libraryDirectories(in: url) {
            let marked = generated.isEmpty ? GeneratedScenes.generators(inLibraryFolder: directory) : generated
            reports.append(try await importTurn(folder: directory, generatedScenes: marked))
        }
        return FolderImportReport(folder: Self.folderID(in: url), libraries: reports, conflicts: conflicts)
    }

    /// True when `url` holds a `folder.json` and no `library.json`.
    static func isFolderDirectory(_ url: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: url.appendingPathComponent(FolderManifest.fileName).path)
            && !manager.fileExists(atPath: url.appendingPathComponent(LibraryManifest.fileName).path)
    }

    /// The children of a folder directory that hold a `library.json`, sorted by name.
    static func libraryDirectories(in url: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return children
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(LibraryManifest.fileName).path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func folderID(in url: URL) -> String {
        let manifest = (try? Data(contentsOf: url.appendingPathComponent(FolderManifest.fileName))).flatMap { try? JSONDecoder().decode(FolderManifest.self, from: $0) }
        return manifest?.id ?? url.lastPathComponent
    }

    // MARK: Folders, new libraries, organizing

    /// The requests `folderSet`, `folderDelete`, `folderExport`, `create` and `organize`.
    func structure(_ action: LibraryAction) async throws -> LibraryResult {
        switch action {
        case .folderSet(let manifest):
            try await store.upsertFolder(manifest)
            guard let folder = try await store.folders().first(where: { $0.id == manifest.id }) else {
                throw ControlFailure(code: .internalError, message: "The folder \(manifest.id) is not in the store after it was set.", fix: "Run the command again. If it fails again, report this message.")
            }
            await announceLibraries()
            return .folder(folder)
        case .folderDelete(let id):
            try await store.deleteFolder(id)
            await announceLibraries()
            return .folderDeleted(id)
        case .folderExport(let id, let path):
            return .exported(try await store.exportFolder(id, to: try Self.folder(path)))
        case .create(let manifest, let folder, let path):
            let summary = try await store.createLibrary(manifest, folder: folder, at: try Self.folder(path))
            await announceLibraries()
            return .created(summary)
        case .organize(let what):
            return .organized(try await organizeLibraries(what))
        default:
            throw ControlFailure(code: .internalError, message: "The request has no handler.", fix: "Report this message.")
        }
    }

    private func organizeLibraries(_ what: LibraryOrganize) async throws -> LibraryOrganized {
        switch what {
        case .movePage(let key, let target, let index):
            return try await movePageTurn(key, to: target, index: index)
        case .deletePage(let key):
            return try await deletePageTurn(key)
        case .deleteLibrary(let id):
            try await store.deleteLibrary(id)
            await announceLibraries()
            return LibraryOrganized(action: "delete", subject: id, destination: nil, scenes: 0)
        case .setFolder(let id, let folder):
            try await store.setFolder(ofLibrary: id, to: folder)
            await announceLibraries()
            return LibraryOrganized(action: "setFolder", subject: id, destination: folder, scenes: 0)
        }
    }

    /// In the page turn of the old page key and of the new one (the gate keys, in order): `store.movePage`, then `canvas.closed` for
    /// each old ref, then `store.page` and `canvas.pageChanged` for the page at its new key, then `canvas.librariesChanged`, then the
    /// events `.pageChanged` and `.librariesChanged`. No scene event is sent for the moved scenes.
    private func movePageTurn(_ key: String, to target: String, index: Int?) async throws -> LibraryOrganized {
        guard let parts = PageKey.parse(key) else { throw PageKey.malformed(key) }
        if let index, index < 0 {
            throw ControlFailure(code: .badRequest, message: "index is \(index); it must be 0 or more.", fix: "Send `index` as 0 or more, or leave it out to put the page last.")
        }
        let newKey = "\(target)/\(parts.category)"
        return try await inPageTurns([key, newKey]) {
            let moves = try await self.onPage(key) { try await self.store.movePage(key, toLibrary: target, index: index) }
            for move in moves { await self.canvas?.closed(move.from) }
            let page = await self.announcePage(newKey)
            await self.canvas?.librariesChanged()
            self.emitPageChanged(page.map { [$0] } ?? [])
            self.emit(.librariesChanged)
            return LibraryOrganized(action: "movePage", subject: key, destination: newKey, scenes: moves.count)
        }
    }

    /// In the page turn of the page: `store.deletePage`, then `canvas.closed` for each removed scene, then `canvas.librariesChanged`,
    /// then the event `.librariesChanged`.
    private func deletePageTurn(_ key: String) async throws -> LibraryOrganized {
        guard PageKey.parse(key) != nil else { throw PageKey.malformed(key) }
        return try await inPageTurns([key]) {
            let removed = try await self.onPage(key) { try await self.store.deletePage(key) }
            for ref in removed { await self.canvas?.closed(ref) }
            await self.announceLibraries()
            return LibraryOrganized(action: "deletePage", subject: key, destination: nil, scenes: removed.count)
        }
    }

    /// Runs a store call on a page and gives an unknown page, and a scene id that the target already holds, a `fix` that fits a page.
    private func onPage<T>(_ key: String, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch StoreError.unknownCategory(_) {
            throw ControlFailure(code: .notFound, message: "No page \"\(key)\".", fix: "Call page.get with no key to list the pages, then send one of their keys.")
        } catch StoreError.duplicate(let ref) {
            throw ControlFailure(code: .invalid, message: "The target library has the scene \(ref) already, so the page cannot move.", fix: "Delete or rename that scene in the target library with scene.organize or scene.edit, then move the page again. Nothing changed.")
        }
    }
}
