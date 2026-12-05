import Foundation

enum AppPaths {
    static var scenesDirectory: URL {
        applicationSupport.appendingPathComponent("Scenes", isDirectory: true)
    }

    /// Photos. `~/Pictures/Lumen/`.
    static var imageExportDirectory: URL {
        pictures.appendingPathComponent("Lumen", isDirectory: true)
    }

    /// Videos. `~/Movies/Lumen/`.
    static var videoExportDirectory: URL {
        movies.appendingPathComponent("Lumen", isDirectory: true)
    }

    static func exportDirectory(for kind: ExportKind) -> URL {
        switch kind {
        case .still: imageExportDirectory
        case .video: videoExportDirectory
        }
    }

    /// Audio analysis files (`AudioAnalyzer.cachedAnalysis`).
    /// - Ensures: the folder exists.
    static func audioCacheDirectory() throws -> URL {
        let url = applicationSupport.appendingPathComponent("AudioCache", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `~/Library/Application Support/Lumen/Subtitles`: transcribed `.srt` files, one per scene id.
    static var subtitlesDirectory: URL {
        applicationSupport.appendingPathComponent("Subtitles", isDirectory: true)
    }

    static var sdfCacheDirectory: URL {
        applicationSupport.appendingPathComponent("SDFCache", isDirectory: true)
    }

    /// Pictures that the old preview renderer and the old preview store wrote. Nothing reads them now (I-APP-RUN-4: no stored
    /// picture stands in for a scene), so a launch removes them.
    private static var legacyPreviewDirectories: [URL] {
        ["Previews", "ScenePreviews"].map { applicationSupport.appendingPathComponent($0, isDirectory: true) }
    }

    /// Scene libraries the app finds, in order. The first library with a given id wins (`LibraryLoader.discover`).
    ///
    /// 1. The app bundle's resources. The project copies each library folder of `Libraries/` into the bundle
    ///    as an opaque folder (`opaque-folders` in `project.xcproj`), so the loader finds `<id>/library.json`.
    /// 2. `Libraries/` beside the app source folder (`LumenApp/Libraries`). The path comes
    ///    from this source file. It is a fallback for a build that has no bundled copy.
    /// 3. `~/Library/Application Support/Lumen/Libraries/`, the user's own libraries.
    static var libraryRoots: [URL] {
        var roots: [URL] = []
        let manager = FileManager.default
        if let bundled = Bundle.main.resourceURL {
            roots.append(bundled)
        }
        // The source copy is only a fallback. With a bundled copy, it would load twice and warn.
        let bundledHasLibraries = (roots.first.flatMap { try? manager.contentsOfDirectory(atPath: $0.path) } ?? [])
            .contains { manager.fileExists(atPath: roots[0].appendingPathComponent($0).appendingPathComponent("library.json").path) }
        if !bundledHasLibraries {
            roots.append(developmentLibraries)
        }
        roots.append(userLibrariesDirectory)
        return roots
    }

    /// `Libraries/` in the source checkout. It sits outside the app target folder on purpose: a synchronized
    /// folder copies resources flat, so the many `category.json` files and per-scene font copies would clash.
    /// The project lists `Libraries` with `opaque-folders`, which keeps each library folder whole.
    static let developmentLibraries: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Libraries", isDirectory: true)

    /// User libraries: each subfolder with a `library.json`.
    static var userLibrariesDirectory: URL {
        applicationSupport.appendingPathComponent("Libraries", isDirectory: true)
    }

    static func ensureDirectories() {
        let manager = FileManager.default
        for url in [scenesDirectory, imageExportDirectory, videoExportDirectory, sdfCacheDirectory, userLibrariesDirectory] {
            try? manager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for folder in legacyPreviewDirectories { try? manager.removeItem(at: folder) }
    }

    private static var applicationSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Lumen", isDirectory: true)
    }

    private static var movies: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
    }

    private static var pictures: URL {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
    }
}
