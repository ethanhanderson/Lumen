import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore
import Synchronization

/// The app's side of the scene store (I-APP-DB-2, I-APP-RUN-3). It owns the `SceneDatabase`, reads the libraries from it,
/// and serves the control socket. `LaunchPipeline` opens it in `main()`, off the main thread.
///
/// The store is the source of truth: the app imports the library folders ONLY into a store that has no library. After that
/// `lumen library.import` is the one way to take a changed file into the store (I-APP-DB-3).
final class SceneHost: Sendable {
    /// What a launch finds in the store, and where the store keeps its files.
    let database: SceneDatabase
    let location: StoreLocation
    let role: SceneDatabase.Role
    let catalog: ComponentCatalog

    private struct Running {
        var service: LocalSceneService?
        var server: Task<Void, Never>?
    }

    private let running = Mutex(Running())

    private init(database: SceneDatabase, location: StoreLocation, role: SceneDatabase.Role, catalog: ComponentCatalog) {
        self.database = database
        self.location = location
        self.role = role
        self.catalog = catalog
    }

    /// True when this process may write: it holds the writer lock (`.writer`).
    var canWrite: Bool { role == .writer }

    /// The service of the app: one `LocalSceneService` with one `EditGate`. nil before `start(canvas:)` and for a reader.
    var service: LocalSceneService? { running.withLock { $0.service } }

    // MARK: Opening

    /// Opens the store: the writer, or the reader when another process holds the writer lock. Imports the library folders
    /// when the store has no library.
    /// - Requires: the caller is not on the main thread (the store opens a file).
    /// - Ensures: nil only when the store cannot open at all (the app then reads the library folders as before).
    /// - Ensures: the setting `seedLibrariesDirectory` is the folder with the library folders of the app bundle (a writer).
    static func open() async -> SceneHost? {
        let roots = AppPaths.libraryRoots
        var location = StoreLocation.resolve(environment: ProcessInfo.processInfo.environment, bundleIdentifier: Bundle.main.bundleIdentifier)
        let seed = roots.first { !Self.seedUnits(in: [$0]).isEmpty }
        if location.seedLibrariesDirectory == nil { location.seedLibrariesDirectory = seed }
        guard let catalog = try? ComponentCatalog.shipped() else {
            NSLog("Lumen store: the component catalog is missing from the app, so the libraries are read from their folders.")
            return nil
        }
        guard let (database, role) = openDatabase(location, catalog: catalog) else { return nil }
        let host = SceneHost(database: database, location: location, role: role, catalog: catalog)
        LaunchProfile.mark("store opened")
        if role == .writer { await host.seed(roots: roots, seed: location.seedLibrariesDirectory) }
        return host
    }

    private static func openDatabase(_ location: StoreLocation, catalog: ComponentCatalog) -> (SceneDatabase, SceneDatabase.Role)? {
        do {
            return (try SceneDatabase.open(location, role: .writer, catalog: catalog), .writer)
        } catch StoreError.locked(let pid) {
            NSLog("Lumen store: process %d holds the store, so this app opens it read only: no control socket, and edits are not saved.", pid)
        } catch {
            NSLog("Lumen store: cannot open %@: %@. The libraries are read from their folders.", location.directory.path, "\(error)")
            return nil
        }
        do {
            return (try SceneDatabase.open(location, role: .reader, catalog: catalog), .reader)
        } catch {
            NSLog("Lumen store: cannot open %@ read only: %@. The libraries are read from their folders.", location.directory.path, "\(error)")
            return nil
        }
    }

    /// Writes the seed setting and, for a store with no library, imports every library folder of every root (seed first).
    private func seed(roots: [URL], seed: URL?) async {
        do {
            // A write saves the store file, so write only a seed folder that changed (a new build has a new bundle path).
            if let seed, try await database.setting("seedLibrariesDirectory") != seed.path {
                try await database.setSetting("seedLibrariesDirectory", seed.path)
            }
            guard try await database.libraries().isEmpty else { return }
            // The folder that `LUMEN_SEED_LIBRARIES` names comes first, so a test copy seeds from it (the first root wins).
            try await importUnits(Self.seedUnits(in: (seed.map { [$0] } ?? []) + roots))
            LaunchProfile.mark("store seeded")
        } catch {
            NSLog("Lumen store: the first import failed: %@", "\(error)")
        }
    }

    /// One library directory to import and the folder directory above it (nil for a library directly under a root).
    private struct SeedUnit {
        var folder: URL?
        var library: URL?
    }

    private static func has(_ file: String, in url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(file).path)
    }

    private static func subdirectories(of url: URL) -> [URL] {
        let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return children.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// What a seed import finds under `roots`, in order (what `LibraryLoader.discover` finds at both depths): a root that is a library;
    /// a child with `library.json` (a library with no folder); a child with `folder.json` (a folder: one unit for each library
    /// directory in it, or one unit with no library when it is empty).
    private static func seedUnits(in roots: [URL]) -> [SeedUnit] {
        var units: [SeedUnit] = []
        for root in roots {
            if has(LibraryManifest.fileName, in: root) {
                units.append(SeedUnit(folder: nil, library: root))
                continue
            }
            for child in subdirectories(of: root) {
                if has(LibraryManifest.fileName, in: child) {
                    units.append(SeedUnit(folder: nil, library: child))
                } else if has(FolderManifest.fileName, in: child) {
                    let inside = subdirectories(of: child).filter { has(LibraryManifest.fileName, in: $0) }
                    units += inside.isEmpty ? [SeedUnit(folder: child, library: nil)] : inside.map { SeedUnit(folder: child, library: $0) }
                }
            }
        }
        return units
    }

    /// Imports each folder once, then each library (the first library id wins).
    private func importUnits(_ units: [SeedUnit]) async throws {
        var folders = Set<String>()
        var libraries = Set<String>()
        for unit in units {
            // A folder directory is named by its id, so a second copy of it in a later root is the same folder (the first root wins).
            if let folder = unit.folder, folders.insert(folder.lastPathComponent).inserted {
                let conflicts = try await database.importFolder(from: folder)
                NSLog("Lumen store: imported folder %@: %ld conflicts", folder.lastPathComponent, conflicts.count)
            }
            guard let library = unit.library, let id = Self.libraryID(in: library), libraries.insert(id).inserted else { continue }
            let report = try await database.importLibrary(from: library, author: .importer, generatedScenes: GeneratedScenes.generators(inLibraryFolder: library))
            NSLog("Lumen store: imported library %@: %ld created, %ld issues", report.library, report.created, report.issues.count)
        }
    }

    private static func libraryID(in folder: URL) -> String? {
        let data = try? Data(contentsOf: folder.appendingPathComponent(LibraryManifest.fileName))
        return data.flatMap { try? JSONDecoder().decode(LibraryManifest.self, from: $0) }?.id
    }

    // MARK: Reading

    /// The libraries of the store as the app shows them (`LibraryScene.encoded` is the stored JSON, `digest` the store digest).
    /// - Ensures: the order of `LibraryLoader.discover`: libraries by `order` then id, categories and scenes in store order.
    /// - Ensures: no `LibraryIssue`.
    /// - Throws: `StoreError`.
    func discover() async throws -> DiscoveredLibraries {
        let libraries = try await database.libraries()
        let folders = try await database.folders().map { DiscoveredFolder(id: $0.id, name: $0.name, symbol: $0.symbol.isEmpty ? "folder" : $0.symbol, order: $0.order) }
        var categories: [String: [CategorySummary]] = [:]
        for library in libraries { categories[library.id] = try await database.categories(in: library.id) }
        let encoded = try await database.encodedScenes()
        let decoded = try await SceneDatabase.decodeAll(encoded)
        var scenes: [String: [LibraryScene]] = [:]
        for (raw, stored) in zip(encoded, decoded) {
            let scene = Self.libraryScene(summary: raw.summary, document: stored.document, encoded: raw.document, assetDirectory: raw.assetDirectory)
            scenes["\(raw.summary.ref.library)/\(raw.summary.categoryID)", default: []].append(scene)
        }
        let result = libraries.map { library in
            Self.sceneLibrary(library, categories: categories[library.id] ?? [], scenes: scenes, folder: location.directory)
        }
        return DiscoveredLibraries(libraries: result, folders: folders, issues: [])
    }

    /// One stored scene as a `LibraryScene`, read now from the store.
    /// - Throws: `StoreError.notFound`, `.io`.
    func libraryScene(_ ref: SceneRef) async throws -> LibraryScene {
        let stored = try await database.scene(ref)
        return try Self.libraryScene(stored)
    }

    /// The summary of one scene (its category and place), read now from the store.
    func summary(_ ref: SceneRef) async throws -> SceneSummary {
        try await database.summary(ref)
    }

    /// The request that warms the renderer of a focused scene: the scene of page `page` (`<library>/<category>`), read now from the
    /// store (about 2 ms), at the stage size of the last launch. nil when the size is not known or the scene is not there. The
    /// launch can start the renderer before the libraries are read.
    func warmupRequest(page: String, sceneID: String, size: (width: Int, height: Int)?) async -> WarmupRequest? {
        guard let size, let library = page.split(separator: "/").first.map(String.init) else { return nil }
        let ref = SceneRef(library: library, scene: sceneID)
        guard let stored = try? await database.scene(ref), let json = try? SceneCanonical.data(stored.document) else { return nil }
        return WarmupRequest.focusedScene(page: page, sceneID: sceneID, json: json, assetDirectory: stored.assetDirectory, width: size.width, height: size.height)
    }

    static func libraryScene(_ stored: StoredScene) throws -> LibraryScene {
        libraryScene(summary: stored.summary, document: stored.document, encoded: try SceneCanonical.data(stored.document), assetDirectory: stored.assetDirectory)
    }

    static func libraryScene(summary: SceneSummary, document: SceneDocument, encoded: Data, assetDirectory: URL?) -> LibraryScene {
        LibraryScene(
            id: LibraryScene.compositeID(library: summary.ref.library, category: summary.categoryID, scene: summary.ref.scene),
            libraryID: summary.ref.library,
            categoryID: summary.categoryID,
            sceneID: summary.ref.scene,
            fileURL: nil,
            assetDirectory: assetDirectory,
            document: document,
            encoded: encoded,
            digest: summary.digest.value)
    }

    private static func sceneLibrary(_ library: LibrarySummary, categories: [CategorySummary], scenes: [String: [LibraryScene]], folder: URL) -> SceneLibrary {
        let built = categories.map { category in
            LibraryCategory(
                id: category.id,
                libraryID: library.id,
                manifest: CategoryManifest(
                    id: category.categoryID, name: category.name, summary: category.summary.isEmpty ? nil : category.summary,
                    symbol: category.symbol.isEmpty ? nil : category.symbol, media: category.media, scenes: []),
                scenes: scenes[category.id] ?? [])
        }
        let manifest = LibraryManifest(
            id: library.id, name: library.name, summary: library.summary.isEmpty ? nil : library.summary,
            symbol: library.symbol.isEmpty ? nil : library.symbol, categories: [], order: library.order)
        return SceneLibrary(manifest: manifest, folder: folder, categories: built, issues: [], folderID: library.folderID)
    }

    // MARK: Service and socket

    /// Builds the one `EditGate` and the one `LocalSceneService`, and serves the control socket for the life of the app.
    /// A reader serves nothing: it cannot write, so it has no service.
    /// - Ensures: returns at once; the server runs in a detached task. Does nothing a second time.
    @discardableResult
    func start(canvas: any LiveCanvas) -> LocalSceneService? {
        guard canWrite else {
            NSLog("Lumen store: read only, so there is no control socket.")
            return nil
        }
        return running.withLock { running -> LocalSceneService? in
            if let service = running.service { return service }
            let service = LocalSceneService(
                store: database, catalog: catalog, canvas: canvas, renderer: AppSceneRenderer(), author: .agent,
                storePath: location.directory.path, gate: EditGate())
            running.service = service
            guard location.socketPathIsUsable else {
                NSLog("Lumen store: the socket path %@ is 104 bytes or more, so there is no control socket. Set LUMEN_STORE to a shorter folder.", location.socketURL.path)
                return service
            }
            let server = ControlServer(service: service, socket: location.socketURL)
            running.server = Task.detached(priority: .utility) {
                LaunchProfile.mark("control server started")
                do {
                    try await server.run()
                } catch {
                    NSLog("Lumen control socket stopped: %@", "\(error)")
                }
            }
            return service
        }
    }

    /// Stops the socket server and closes the database (the writer lock is released).
    /// - Ensures: blocks the caller for 0.4 s at most: the server is cancelled (it removes the socket file when it stops), the
    ///   database closes off the calling thread, and the end of the process does the rest. Every call after this one is a no-op.
    func shutdown() {
        let server = running.withLock { running -> Task<Void, Never>? in
            defer { running.server = nil }
            return running.server
        }
        server?.cancel()
        let database = database
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await server?.value
            await database.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 0.4)
    }
}
