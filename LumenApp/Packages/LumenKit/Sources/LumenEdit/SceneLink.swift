import Foundation
import LumenComponents

/// The content rule of a linked copy (I-APP-LINK-1): a copy shows its source, under its own id and its own name.
/// Pure: the store (`SceneDatabase+Links.swift`) applies it at each write of a source.
public enum SceneLink {
    /// The document that a linked copy holds while its source is `source`.
    /// - Requires: `id` passes `LibraryLoader.isValidID`.
    /// - Ensures: `result.id == id`; `result.meta?.name == name` (a source with no `meta` gives a `meta` with only `name` and the
    ///   kind of the source canvas, so the scene stays valid); every other field equals the field of `source`, except
    ///   `assets.folder`: when `sourceHasAssets` is true it is `source.assets.folder ?? source.id`, so a copy in the library of the
    ///   source finds the same asset folder through `LibraryLoader` (I-APP-LIB-1). With `sourceHasAssets` false it is
    ///   `source.assets.folder`.
    /// - Ensures: `SceneValidator.issues(in: result, catalog:)` is empty when it is empty for `source` (no node, track or hide id
    ///   changes).
    /// - Ensures: idempotent: `synced(synced(s, id: i, name: n, ...), id: i, name: n, ...)` equals `synced(s, id: i, name: n, ...)`
    ///   when the source id is unchanged.
    public static func synced(_ source: SceneDocument, id: String, name: String?, sourceHasAssets: Bool) -> SceneDocument {
        var copy = source
        copy.id = id
        if let name {
            var meta = source.meta ?? SceneMeta(kind: source.renderKind)
            meta.name = name
            copy.meta = meta
        }
        if sourceHasAssets { copy.assets.folder = source.assets.folder ?? source.id }
        return copy
    }
}
