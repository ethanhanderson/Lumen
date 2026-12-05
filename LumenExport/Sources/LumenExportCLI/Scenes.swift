import Foundation
import LumenExport

/// The scene of `--scene`, with its asset folder (`--assets`, else the library folder of the file) and its defaults.
func sceneSource(_ args: Arguments, command: String) -> (source: SceneSource, defaults: SceneDefaults, url: URL) {
    guard let url = args.url("scene") else { fail("\(command) needs --scene <file>", code: 1) }
    let probe = SceneSource.file(url, assetDirectory: nil)
    do {
        let defaults = try probe.defaults()
        let id = try probe.document().id ?? ""
        let assets = args.url("assets") ?? libraryAssetDirectory(forSceneFile: url, sceneID: id)
        return (.file(url, assetDirectory: assets), defaults, url)
    } catch {
        fail("cannot read scene \(url.path): \(error)", code: 1)
    }
}

/// `<library>/<assets>/<scene id>/` for a scene file inside a library folder, when that folder exists.
/// A small reader on purpose: the app's `LibraryLoader` holds the full library rules (I-APP-LIB-1 in Lumen).
func libraryAssetDirectory(forSceneFile url: URL, sceneID: String) -> URL? {
    guard !sceneID.isEmpty else { return nil }
    let own = url.deletingLastPathComponent()
    if ["Fonts", "Shapes", "Photos"].contains(where: { FileManager.default.fileExists(atPath: own.appendingPathComponent($0).path) }) {
        return own
    }
    var folder = own
    while folder.path != "/", !folder.path.isEmpty {
        if let data = try? Data(contentsOf: folder.appendingPathComponent("library.json")),
           let library = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard let assets = library["assets"] as? String else { return nil }
            let candidate = folder.appendingPathComponent(assets).appendingPathComponent(sceneID)
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
        folder = folder.deletingLastPathComponent()
    }
    return nil
}

/// The scene file's `export.video.hide` list. A video export hides these nodes; `--hide` adds to them.
func sceneVideoHides(_ url: URL) -> [String] {
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let video = (root["export"] as? [String: Any])?["video"] as? [String: Any],
          let ids = video["hide"] as? [String] else { return [] }
    return ids
}
