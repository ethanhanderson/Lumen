import Foundation

/// The engine test fixtures (`LumenEngine/Tests/LumenEngineTests/Fixtures`), copied from the app's NCBF libraries.
///
/// The engine holds no scenes, so its tests load scene files like any host does. The fixtures are copies of a few app
/// scene files (scene graphs unchanged) and their asset folders, with each photo scaled down to a long edge of 384 px
/// (`sips`, quality 70), so the folder stays small:
///
///     Fixtures/scenes/<id>.lumen.json             copies of Libraries/*/*/categories/*/scenes/<id>.lumen.json
///     Fixtures/assets/<id>/{Fonts,Shapes,Photos}  the scene's asset folder (photos scaled down, no OFL.txt)
///
/// `Fixtures/examples/` holds two old example files without `meta` (the old-format check). Their source files are gone,
/// so this job does not touch them.
public enum Fixtures {
    static let scenes = ["welcome", "supper", "youtube"]

    public static func folder(_ folders: AppFolders) -> URL {
        folders.engine.appending(path: "Tests/LumenEngineTests/Fixtures")
    }

    /// Builds the fixture folders in `staging`: `scenes/` and `assets/`.
    static func stage(_ folders: AppFolders, into staging: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: staging.appending(path: "scenes"), withIntermediateDirectories: true)
        for id in scenes {
            guard let (libraryAssets, source) = folders.findScene(id: id) else {
                throw ToolError("no library has the scene \(id)")
            }
            try manager.copyItem(at: source, to: staging.appending(path: "scenes/\(source.lastPathComponent)"))
            let assets = staging.appending(path: "assets/\(id)")
            try manager.createDirectory(at: assets.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: libraryAssets.appending(path: id), to: assets)
            for url in files(in: assets) where url.lastPathComponent == "OFL.txt" || url.lastPathComponent == ".DS_Store" {
                try manager.removeItem(at: url)
            }
            for photo in files(in: assets.appending(path: "Photos")) {
                try sips(["-Z", "384", "-s", "formatOptions", "70", photo.path])
            }
        }
    }

    static func sips(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ToolError("sips failed on \(arguments.last ?? "")") }
    }

    /// Every file under `folder`, as relative paths are sorted.
    static func files(in folder: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.path < $1.path }
    }

    static func relativeFiles(in folder: URL) -> [String: URL] {
        let base = folder.resolvingSymlinksInPath().path + "/"
        return Dictionary(uniqueKeysWithValues: files(in: folder).map {
            (String($0.resolvingSymlinksInPath().path.dropFirst(base.count)), $0)
        })
    }

    /// The fixture files that differ from a fresh copy, as relative paths. Empty means up to date.
    public static func differences(_ folders: AppFolders) throws -> [String] {
        try withStaging(folders) { staging in
            var differences: [String] = []
            for part in ["scenes", "assets"] {
                let fresh = relativeFiles(in: staging.appending(path: part))
                let current = relativeFiles(in: folder(folders).appending(path: part))
                for name in Set(fresh.keys).union(current.keys).sorted() where !name.hasSuffix(".DS_Store") {
                    let a = fresh[name].flatMap { try? Data(contentsOf: $0) }
                    let b = current[name].flatMap { try? Data(contentsOf: $0) }
                    if a != b { differences.append("\(part)/\(name)") }
                }
            }
            return differences
        }
    }

    /// Replaces `scenes/` and `assets/` with a fresh copy. Returns the size of the fixture folder in bytes.
    @discardableResult
    public static func write(_ folders: AppFolders) throws -> Int {
        try withStaging(folders) { staging in
            let manager = FileManager.default
            let target = folder(folders)
            for part in ["scenes", "assets"] {
                let destination = target.appending(path: part)
                if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
                try manager.moveItem(at: staging.appending(path: part), to: destination)
            }
            return try files(in: target).reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        }
    }

    static func withStaging<T>(_ folders: AppFolders, _ body: (URL) throws -> T) throws -> T {
        let staging = FileManager.default.temporaryDirectory.appending(path: "scenelib-fixtures-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try stage(folders, into: staging)
        return try body(staging)
    }
}
