import Foundation
import LumenComponents
import LumenEngine
import LumenStore
import Metal
import Synchronization

/// A folder of design files as the sidebar needs it: plain values (I-APP-DB-4).
struct DiscoveredFolder: Sendable, Equatable, Identifiable {
    var id: String
    var name: String
    var symbol: String
    var order: Int
}

/// What a library read returns, as one `Sendable` value that crosses to the main actor.
struct DiscoveredLibraries: Sendable {
    var libraries: [SceneLibrary]
    var folders: [DiscoveredFolder] = []
    var issues: [LibraryIssue]
}

/// The first view of a launch, read off the main thread: the page (or the focused frame) and the snapshot of its page.
struct LaunchPage: Sendable {
    var view: CanvasView
    var snapshot: PageSnapshot
}

/// The work a GUI launch starts in `main()`, before AppKit builds the window. It runs off the main thread, in parallel
/// with the window:
/// 1. the scene store opens (`SceneHost.open`); when the stored view is a focused frame, the renderer of that scene starts through
///    `SceneWarmup` (I-APP-RUN-4) as soon as that one scene is read from the store,
/// 2. the libraries are read from the store (I-APP-RUN-3). When the store cannot open, they are read from the library
///    folders as before,
/// 3. the stored view (`PageModel.storedView()`) is resolved against the libraries, and the snapshot of its page is read.
enum LaunchPipeline {
    /// Start the work. Call once, first in `LumenMain.main()`, in GUI mode only.
    /// - Ensures: returns in under 1 ms; reads no scene and creates no Metal object on the caller.
    static func begin() {
        LaunchProfile.mark("pipeline begin")
        launch.withLock { $0.began = true }
        launchDone.enter()
        Task.detached(priority: .userInitiated) {
            async let device = StubRenderer.forcesStub ? nil : MTLCreateSystemDefaultDevice()
            let host = await SceneHost.open()
            let stored = PageModel.storedView()
            if let host, let stored, case .focused(let key, let sceneID) = stored, let device = await device,
               let request = await host.warmupRequest(page: key, sceneID: sceneID, size: LaunchSizes.stage()) {
                SceneWarmup.shared.start(request, device: device)
            }
            let found = await read(host)
            let page = await firstPage(host, stored: stored, libraries: found)
            launch.withLock {
                $0.host = host
                $0.read = found
                $0.page = page
            }
            // The launch wait ends here: the main thread needs the libraries and the page snapshot, not the pictures (I-APP-RUN-3).
            // The pre-render and the compositor warm-up go on in the background (`FramePrewarm` hands them to the canvas).
            launchDone.leave()
            if let page, case .page = page.view, let canvas = LaunchSizes.canvas(), let device = await device {
                startFrames(of: page.snapshot, libraries: found, canvas: canvas, device: device)
            }
        }
    }

    /// Starts the pictures of the first page at the canvas size of the last launch (`FramePrewarm`).
    private static func startFrames(of page: PageSnapshot, libraries found: DiscoveredLibraries, canvas: (size: CGSize, scale: Double), device: MTLDevice) {
        let scenes = found.libraries.flatMap(\.categories).first { $0.id == page.category.id }?.scenes ?? []
        let sources = Dictionary(scenes.map { (SceneRef(library: $0.libraryID, scene: $0.sceneID), PageSceneSource(json: $0.encoded, assetDirectory: $0.assetDirectory)) },
                                 uniquingKeysWith: { first, _ in first })
        FramePrewarm.shared.start(page: page, scenes: sources, viewSize: canvas.size, scale: canvas.scale, device: device)
    }

    /// The view to open and the snapshot of its page. A stored page whose library is gone maps to the page with the same category id
    /// (`LibraryStore.currentPageKey`). A stored page that no library has falls back to `ncbf-live/live`, then to the first page.
    /// A stored focused frame that its page no longer has falls back to its page.
    private static func firstPage(_ host: SceneHost?, stored: CanvasView?, libraries found: DiscoveredLibraries) async -> LaunchPage? {
        guard let host else { return nil }
        let categories = found.libraries.flatMap(\.categories)
        let storedKey = stored.flatMap { LibraryStore.currentPageKey($0.page, in: found.libraries) }
        let key = [storedKey, "ncbf-live/live"].compactMap { $0 }.first { id in categories.contains { $0.id == id } } ?? categories.first?.id
        guard let key, let snapshot = try? await host.database.page(key) else { return nil }
        LaunchProfile.mark("page snapshot read")
        var view = CanvasView.page(key)
        if case .focused(_, let sceneID)? = stored, storedKey == key, snapshot.frames.contains(where: { $0.ref.scene == sceneID }) {
            view = .focused(page: key, sceneID: sceneID)
        }
        return LaunchPage(view: view, snapshot: snapshot)
    }

    /// The libraries that `begin()` started to read, one time. nil without `begin()` and on every later call.
    /// It waits on the calling thread when the read still runs. `AppModel.start()` calls it on the main
    /// thread on purpose: an `await` there is resumed only after AppKit has put the window on screen
    /// (about 300 ms later, measured 2026-11-29), and the window then shows a blank canvas first. The wait is
    /// the rest of a read that started in `main()`. The main thread reads no store and no file here.
    static func takeLaunchLibraries() -> DiscoveredLibraries? {
        let began = launch.withLock { state -> Bool in
            defer { state.began = false }
            return state.began
        }
        guard began else { return nil }
        launchDone.wait()
        return launch.withLock { state in
            defer { state.read = nil }
            return state.read
        }
    }

    /// The first page of this launch, one time. Valid after `takeLaunchLibraries()` returned. nil without a store.
    static func takeLaunchPage() -> LaunchPage? {
        launch.withLock { state in
            defer { state.page = nil }
            return state.page
        }
    }

    /// The scene store of this process, nil when it did not open. Valid after `takeLaunchLibraries()` returned.
    static var host: SceneHost? {
        launch.withLock { $0.host }
    }

    /// Read the libraries now, off the main actor (Reload Libraries): from the store, or from the folders without one.
    static func libraries() async -> DiscoveredLibraries {
        let host = launch.withLock { $0.host }
        return await Task.detached(priority: .userInitiated) { await read(host) }.value
    }

    private struct LaunchRead {
        var began = false
        var read: DiscoveredLibraries?
        var host: SceneHost?
        var page: LaunchPage?
    }

    private static let launch = Mutex(LaunchRead())
    private static let launchDone = DispatchGroup()

    private static func read(_ host: SceneHost?) async -> DiscoveredLibraries {
        var found: DiscoveredLibraries?
        if let host {
            do {
                found = try await host.discover()
                if found?.libraries.isEmpty == true {
                    NSLog("Lumen store: the store has no library (%@), so the libraries are read from their folders.", host.canWrite ? "writer" : "reader")
                    found = nil
                }
            } catch {
                NSLog("Lumen store: cannot read the libraries: %@. They are read from their folders.", "\(error)")
            }
        }
        let result = found ?? discoverFolders()
        LaunchProfile.mark("libraries read")
        return result
    }

    private static func discoverFolders() -> DiscoveredLibraries {
        let found = LibraryLoader.discover(in: AppPaths.libraryRoots)
        let folders = found.folders.map {
            DiscoveredFolder(id: $0.id, name: $0.name, symbol: $0.manifest.symbol ?? "folder", order: $0.manifest.order ?? Int.max)
        }
        return DiscoveredLibraries(libraries: found.libraries, folders: folders, issues: found.issues)
    }
}
