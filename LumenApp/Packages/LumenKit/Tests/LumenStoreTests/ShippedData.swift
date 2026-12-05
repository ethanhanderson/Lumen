import Foundation
import LumenComponents

// The shipped `Libraries/` seen through the loader, for every test that reads it. The tests find the libraries and the folders of
// design files with `LibraryLoader.discover(in:)`, so they hold for the old layout (`Libraries/<library>/`) and for the layout of
// the split (`Libraries/<folder>/<library>/`, I-APP-DB-4). Nothing here writes below `Libraries/`.

enum ShippedData {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let librariesRoot = repoRoot.appendingPathComponent("Libraries", isDirectory: true)

    /// One library as the loader finds it: its id, its directory, and the id of its folder (nil in the old layout).
    struct Library {
        var id: String
        var directory: URL
        var folderID: String?
    }

    /// Every library below `Libraries/`, by `order`, then name.
    static var libraries: [Library] {
        LibraryLoader.discover(in: [librariesRoot]).libraries.map { Library(id: $0.id, directory: $0.folder, folderID: $0.folderID) }
    }

    /// Every folder of design files below `Libraries/`: its id and its directory.
    static var folders: [(id: String, directory: URL)] {
        LibraryLoader.discover(in: [librariesRoot]).folders.map { ($0.id, $0.folder) }
    }

    /// The paths of the files below `folder` that end with `suffix`, relative to it, sorted.
    static func files(in folder: URL, suffix: String) -> [String] {
        let walker = FileManager.default.enumerator(atPath: folder.path)
        return (walker?.compactMap { $0 as? String } ?? []).filter { $0.hasSuffix(suffix) }.sorted()
    }

    /// The number of scene files below `Libraries/`: what every shipped library holds together (98 after the split of 2026-12-03).
    static var sceneFileCount: Int { files(in: librariesRoot, suffix: ".lumen.json").count }
}
