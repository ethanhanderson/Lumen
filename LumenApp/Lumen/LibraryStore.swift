import Foundation
import Observation
import LumenComponents
import LumenStore

/// The scene libraries of the app, in memory. The page canvas draws each scene from the JSON that a library scene holds.
///
/// It reads every library folder under `AppPaths.libraryRoots` with `LibraryLoader` (LumenComponents). A bad
/// manifest or scene file does not stop the app: it becomes a `LibraryIssue`, the item is skipped, and the
/// toolbar shows a Problems button. The engine never sees a library; the app passes it one scene file and one
/// asset folder at a time.
@MainActor
@Observable
final class LibraryStore {
    private(set) var libraries: [SceneLibrary] = []
    private(set) var issues: [LibraryIssue] = []
    /// The folders of design files, in sidebar order (`order`, then name). A library names its folder by `SceneLibrary.folderID`.
    private(set) var folders: [DiscoveredFolder] = []
    // Observed: a view that looks up a category or scene redraws when the libraries reload.
    private var scenesByID: [String: LibraryScene] = [:]
    private var scenesByRef: [SceneRef: LibraryScene] = [:]
    private var categoriesByID: [String: LibraryCategory] = [:]
    /// Runs after the design files, pages or scene counts changed (a reload, an insert, a remove), not after a replace. The app model
    /// builds its `DesignIndex` from it.
    @ObservationIgnored var onStructureChange: (@MainActor () -> Void)?

    /// Read all library folders again, off the main actor. At launch this takes the read that `main()` started.
    func reload() async {
        apply(await LaunchPipeline.libraries())
    }

    /// Use the read that `main()` started. Returns false when there is none (a second call, or no `begin()`).
    func applyLaunchRead() -> Bool {
        guard let discovered = LaunchPipeline.takeLaunchLibraries() else { return false }
        apply(discovered)
        return true
    }

    private func apply(_ discovered: DiscoveredLibraries) {
        let (found, problems) = (discovered.libraries, discovered.issues)
        libraries = found
        folders = discovered.folders
        issues = problems
        reindex()
        onStructureChange?()
        let summary = found.map { "\($0.name) (\($0.id), \($0.categories.count) categories, \($0.sceneCount) scenes)" }
        NSLog("Lumen libraries: %ld loaded: %@; %ld issues", found.count, summary.joined(separator: ", "), problems.count)
        for issue in problems {
            NSLog("Lumen library %@", issue.description)
        }
    }

    private func reindex() {
        scenesByID = [:]
        scenesByRef = [:]
        categoriesByID = [:]
        for library in libraries {
            for category in library.categories {
                categoriesByID[category.id] = category
                for scene in category.scenes {
                    scenesByID[scene.id] = scene
                    scenesByRef[SceneRef(library: scene.libraryID, scene: scene.sceneID)] = scene
                }
            }
        }
    }

    // MARK: Changes from the store (an edit, a new scene, a move or a delete by an agent or by the user)

    /// Put `scene` in the place of the scene with its id: new bytes, document and digest after a stored edit.
    /// Does nothing for a scene that the store has not shown (a new scene comes through `insert`).
    func replace(_ scene: LibraryScene) {
        guard scenesByID[scene.id] != nil else { return }
        transform(category: "\(scene.libraryID)/\(scene.categoryID)") { scenes in
            scenes.map { $0.id == scene.id ? scene : $0 }
        }
    }

    /// Add `scene` to its category at `index` (clamped); an old copy of the scene (same library and scene id), in any category, goes first.
    func insert(_ scene: LibraryScene, at index: Int?) {
        if let old = self.scene(ref: SceneRef(library: scene.libraryID, scene: scene.sceneID)) { remove(id: old.id) }
        transform(category: "\(scene.libraryID)/\(scene.categoryID)") { scenes in
            var next = scenes
            next.insert(scene, at: min(max(index ?? scenes.count, 0), scenes.count))
            return next
        }
        onStructureChange?()
    }

    /// Remove the scene with composite id `id` from its category. Does nothing for an unknown id.
    func remove(id: String) {
        guard let scene = scenesByID[id] else { return }
        transform(category: "\(scene.libraryID)/\(scene.categoryID)") { scenes in
            scenes.filter { $0.id != id }
        }
        onStructureChange?()
    }

    /// The scene at store address `ref`, in any category.
    func scene(ref: SceneRef) -> LibraryScene? {
        scenesByRef[ref]
    }

    private func transform(category id: String, _ change: ([LibraryScene]) -> [LibraryScene]) {
        libraries = libraries.map { library in
            guard library.categories.contains(where: { $0.id == id }) else { return library }
            let categories = library.categories.map { category -> LibraryCategory in
                guard category.id == id else { return category }
                return LibraryCategory(id: category.id, libraryID: category.libraryID, manifest: category.manifest, scenes: change(category.scenes))
            }
            return SceneLibrary(manifest: library.manifest, folder: library.folder, categories: categories, issues: library.issues, folderID: library.folderID)
        }
        reindex()
    }

    var allCategories: [LibraryCategory] {
        libraries.flatMap(\.categories)
    }

    func category(id: String?) -> LibraryCategory? {
        id.flatMap { categoriesByID[$0] }
    }

    /// A scene by its composite id, `<library>/<category>/<scene>`.
    func scene(id: String?) -> LibraryScene? {
        id.flatMap { scenesByID[$0] }
    }

    /// The asset folder of a scene file that is not in a library, for example a saved copy of a library scene:
    /// the folder of the first library scene with the same document id.
    func assetDirectory(forDocumentID id: String) -> URL? {
        for library in libraries {
            for category in library.categories {
                if let scene = category.scenes.first(where: { $0.sceneID == id }), let folder = scene.assetDirectory {
                    return folder
                }
            }
        }
        return nil
    }
}

// MARK: Old addresses

extension LibraryStore {
    /// The page key that a stored value names today. A stored page key can name a design file that was split or renamed (the old library
    /// `ncbf` is now three files). A key that a library holds stays. A key that no library holds maps to the page with the SAME
    /// category id when exactly one library has that category id (a page that moved to another design file). Otherwise nil.
    /// - Ensures: pure, so a launch may call it off the main actor (I-APP-RUN-3).
    nonisolated static func currentPageKey(_ key: String, in libraries: [SceneLibrary]) -> String? {
        if libraries.contains(where: { $0.categories.contains { $0.id == key } }) { return key }
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let matches = libraries.flatMap(\.categories).filter { $0.manifest.id == parts[1] }
        return matches.count == 1 ? matches[0].id : nil
    }
}
