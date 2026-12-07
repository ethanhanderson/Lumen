import Foundation

extension SceneDocument {
    /// The scene with its bare file names turned into paths in `folder`, the scene's own asset folder
    /// (`Photos/`, `Shapes/`, `Fonts/`). A `.bin` shape name also finds the `.svg` of the same stem.
    /// Absolute paths stay as they are. Text nodes get `fontDirectory`, the `Fonts/` folder.
    public func resolvingFiles(in folder: URL) -> SceneDocument {
        var copy = self
        copy.root = Self.resolve(root, in: folder)
        return copy
    }

    private static func resolve(_ node: SceneNode, in folder: URL) -> SceneNode {
        var node = node
        if var props = node.props {
            for key in ["shapeSdfUrl", "url"] {
                if case .string(let name)? = props[key], let path = file(name, in: folder) { props[key] = .string(path) }
            }
            // The `svgUrl` of a Glass `shape` object is a shape source too (I-VEC-LIVE).
            if case .object(var shape)? = props["shape"], case .string(let name)? = shape["svgUrl"], let path = file(name, in: folder) {
                shape["svgUrl"] = .string(path)
                props["shape"] = .object(shape)
            }
            if node.type == "Text" { props["fontDirectory"] = .string(folder.appendingPathComponent("Fonts").path) }
            node.props = props
        }
        node.children = node.children?.map { resolve($0, in: folder) }
        node.filters = node.filters?.map { resolve($0, in: folder) }
        return node
    }

    private static func file(_ name: String, in folder: URL) -> String? {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix("file:") else { return nil }
        let stem = (name as NSString).deletingPathExtension
        let names = (name as NSString).pathExtension.lowercased() == "bin" ? [stem + ".svg", name] : [name]
        for sub in ["Shapes", "Photos", ""] {
            for candidate in names {
                let url = folder.appendingPathComponent(sub).appendingPathComponent(candidate)
                if FileManager.default.fileExists(atPath: url.path) { return url.path }
            }
        }
        return nil
    }
}
