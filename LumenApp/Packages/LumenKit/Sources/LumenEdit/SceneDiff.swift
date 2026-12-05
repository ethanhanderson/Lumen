import Foundation
import LumenComponents

public enum SceneDiff {
    /// The operations that turn `old` into `new`, for the edits that the app UI makes: prop values, timeline
    /// tracks and markers, canvas, meta, export, audio, assets.
    /// - Requires: both documents have no `SceneValidator` issue.
    /// - Ensures: nil when the node trees differ in shape (a node added, removed, moved, renamed, or of another
    ///   type, in children or filters; also another `fallback` or `drivers` of a node). Else
    ///   `SceneEditor.apply(SceneEdit(label:, expectedDigest: nil, ops: result), to: old, catalog:)`
    ///   gives a document `==` to `new` in normal form, EXCEPT the ORDER of `timeline.tracks`: `setTrack` replaces a
    ///   track in place and appends a new one, so the result has the kept tracks of `old` in the order of `old`,
    ///   then the added tracks in the order of `new`. A change of track order alone gives no operation.
    /// - Ensures: an empty array when the documents are equal in normal form, or differ only in track order.
    /// - Ensures: at most one `setProps` and one `removeProps` per node, in document order; then one `setTrack`
    ///   per changed, added or removed target (old order first, then new targets in `new` order); then
    ///   `setMarkers`, `setCanvas`, `setMeta`, `setExport`, `setAudio`, `setAssets`, each only when that part changed.
    /// - Ensures: `subtitles`, `schemaVersion` and the scene `id` are not covered by any `SceneOp`: when
    ///   they differ the result is nil.
    public static func ops(from old: SceneDocument, to new: SceneDocument) -> [SceneOp]? {
        var old = old
        var new = new
        old.normalize()
        new.normalize()
        guard old.id == new.id, old.schemaVersion == new.schemaVersion, old.subtitles == new.subtitles,
              sameShape(old.root, new.root), let meta = new.meta else { return nil }
        var ops = propOps(old.root, new.root)
        ops += trackOps(old.timeline?.tracks ?? [], new.timeline?.tracks ?? [])
        if (old.timeline?.markers ?? []) != (new.timeline?.markers ?? []) { ops.append(.setMarkers(new.timeline?.markers ?? [])) }
        if old.canvas != new.canvas { ops.append(.setCanvas(new.canvas)) }
        if old.meta != new.meta { ops.append(.setMeta(meta)) }
        if old.export != new.export { ops.append(.setExport(new.export)) }
        if old.audio != new.audio { ops.append(.setAudio(new.audio)) }
        if old.assets != new.assets { ops.append(.setAssets(new.assets)) }
        return ops
    }

    /// Whether the trees have the same nodes in the same places: ids, types, `fallback`, `drivers`, and the
    /// number of children and filters, at every depth.
    private static func sameShape(_ old: SceneNode, _ new: SceneNode) -> Bool {
        guard old.id == new.id, old.type == new.type, old.fallback == new.fallback, old.drivers == new.drivers,
              old.children.count == new.children.count, (old.filters ?? []).count == (new.filters ?? []).count else { return false }
        let filters = zip(old.filters ?? [], new.filters ?? []).allSatisfy { sameShape($0, $1) }
        return filters && zip(old.children, new.children).allSatisfy { sameShape($0, $1) }
    }

    /// One `setProps` and one `removeProps` for each node whose props differ, in draw order.
    private static func propOps(_ old: SceneNode, _ new: SceneNode) -> [SceneOp] {
        var ops: [SceneOp] = []
        for (before, after) in zip(old.subtree, new.subtree) {
            guard let id = after.id else { continue }
            let changed = after.props.filter { before.props[$0.key] != $0.value }
            let removed = before.props.keys.filter { after.props[$0] == nil }.sorted()
            if !changed.isEmpty { ops.append(.setProps(node: id, props: changed)) }
            if !removed.isEmpty { ops.append(.removeProps(node: id, names: removed)) }
        }
        return ops
    }

    /// Changed or removed tracks in the order of `old`, then added tracks in the order of `new`.
    private static func trackOps(_ old: [TimelineTrack], _ new: [TimelineTrack]) -> [SceneOp] {
        var ops: [SceneOp] = []
        for track in old {
            let now = new.first { $0.target == track.target }
            if now != track { ops.append(.setTrack(target: track.target, track: now)) }
        }
        let known = Set(old.map(\.target))
        for track in new where !known.contains(track.target) {
            ops.append(.setTrack(target: track.target, track: track))
        }
        return ops
    }
}
