import Foundation

/// Where the store, its lock, and its socket live. A test copy of the app has another bundle id, so it never
/// shares the user's store or socket (I-APP-RUN-3).
public struct StoreLocation: Sendable, Equatable {
    public var directory: URL
    /// The folder of the seed libraries inside the app bundle, or nil.
    public var seedLibrariesDirectory: URL?

    public init(directory: URL, seedLibrariesDirectory: URL? = nil) {
        self.directory = directory
        self.seedLibrariesDirectory = seedLibrariesDirectory
    }

    public var storeURL: URL { directory.appendingPathComponent("scenes.store") }
    public var lockURL: URL { directory.appendingPathComponent("writer.lock") }
    /// A Unix socket path must be shorter than 104 bytes; check `socketPathIsUsable` before you bind.
    public var socketURL: URL { directory.appendingPathComponent("control.sock") }
    public var userLibrariesDirectory: URL { directory.appendingPathComponent("Libraries") }

    /// True when `socketURL.path` has fewer than 104 UTF-8 bytes (the `sockaddr_un.sun_path` limit on macOS).
    public var socketPathIsUsable: Bool { socketURL.path.utf8.count < 104 }

    /// The bundle identifier that names the default folder.
    static let defaultBundleIdentifier = "org.ncbf.Lumen"

    /// Picks the store directory.
    /// - Ensures: `environment["LUMEN_STORE"]` (a directory path), when set and not empty, is the directory. A leading `~` is
    ///   the home folder; a relative path is made absolute against the current directory; the path is standardized.
    /// - Ensures: otherwise `~/Library/Application Support/<bundle id>/Store`, where the bundle id is `bundleIdentifier` with
    ///   every character outside `A-Z a-z 0-9 . -` replaced by `-`. `defaultBundleIdentifier` (`org.ncbf.Lumen`) replaces a bundle id that is
    ///   nil, empty, or only dots.
    /// - Ensures: `environment["LUMEN_SEED_LIBRARIES"]`, when set and not empty, is `seedLibrariesDirectory`, resolved as `LUMEN_STORE`.
    /// - Ensures: touches no file.
    public static func resolve(environment: [String: String], bundleIdentifier: String?) -> StoreLocation {
        let directory: URL
        if let path = environment["LUMEN_STORE"], !path.isEmpty {
            directory = absoluteDirectory(path)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            directory = support
                .appendingPathComponent(sanitizedBundleIdentifier(bundleIdentifier), isDirectory: true)
                .appendingPathComponent("Store", isDirectory: true)
        }
        var seed: URL?
        if let path = environment["LUMEN_SEED_LIBRARIES"], !path.isEmpty {
            seed = absoluteDirectory(path)
        }
        return StoreLocation(directory: directory, seedLibrariesDirectory: seed)
    }

    /// `path` with a leading `~` expanded, made absolute against the current directory, and standardized.
    private static func absoluteDirectory(_ path: String) -> URL {
        let expanded = path == "~" || path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return URL(fileURLWithPath: expanded, isDirectory: true, relativeTo: base).standardizedFileURL
    }

    /// A folder name from a bundle identifier: only `A-Z a-z 0-9 . -`; the default for an empty one or one of only dots.
    static func sanitizedBundleIdentifier(_ identifier: String?) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-")
        let clean = String(String.UnicodeScalarView((identifier ?? "").unicodeScalars.map { allowed.contains($0) ? $0 : "-" }))
        return clean.allSatisfy { $0 == "." } ? defaultBundleIdentifier : clean
    }
}
