import Foundation
import LumenComponents

/// Which scenes of the shipped libraries the `scenelib` tool builds (I-APP-SCN-5).
public enum GeneratedScenes {
    /// Scene id -> generator name, for the scenes of one library folder that `scenelib` builds (I-APP-SCN-5).
    /// Reads only `library.json` and each `category.json`. The library folder is the directory of the library; a folder of design
    /// files above it does not matter (I-APP-DB-4).
    /// - Ensures: library `examples`: every scene -> "examples". Library `ncbf-live`: category `overlays` -> "lower-thirds".
    ///   Any other scene of any other library is not in the map (the thumbnail, playlist, sermon-video and series-callout tools were
    ///   removed on 2026-12-03).
    /// - Ensures: an unreadable folder gives an empty map.
    public static func generators(inLibraryFolder folder: URL) -> [String: String] {
        guard let manifest = read(LibraryManifest.self, folder.appendingPathComponent(LibraryManifest.fileName)) else { return [:] }
        var result: [String: String] = [:]
        for path in manifest.categories {
            let file = folder.appendingPathComponent(path)
            guard let category = read(CategoryManifest.self, file) else { continue }
            for scenePath in category.scenes {
                let id = sceneID(of: scenePath)
                if let name = generator(library: manifest.id, category: category.id) { result[id] = name }
            }
        }
        return result
    }

    private static func generator(library: String, category: String) -> String? {
        switch (library, category) {
        case ("examples", _): return "examples"
        case ("ncbf-live", "overlays"): return "lower-thirds"
        default: return nil
        }
    }

    private static func sceneID(of path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.hasSuffix(".lumen.json") ? String(name.dropLast(".lumen.json".count)) : (name as NSString).deletingPathExtension
    }

    private static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
