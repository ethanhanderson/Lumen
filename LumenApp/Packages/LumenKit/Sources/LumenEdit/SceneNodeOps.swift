import Foundation
import LumenComponents

private func issue(_ code: SceneIssue.Code, _ path: String, _ message: String, _ fix: String) -> OpFailure {
    OpFailure(issue: SceneIssue(code: code, path: path, message: message, fix: fix))
}

private func unknownNode(_ id: String) -> OpFailure {
    issue(.unknownNode, id, "The scene has no node \"\(id)\".", "Read the outline and use the id of a node that exists.")
}

extension EditState {
    // MARK: Lookup and checks

    private func path(of id: String) throws(OpFailure) -> [TreeStep] {
        guard let path = document.path(to: id) else { throw unknownNode(id) }
        return path
    }

    private func node(_ id: String) throws(OpFailure) -> SceneNode {
        let steps = try path(of: id)
        guard let node = document.root.node(at: steps[...]) else { throw unknownNode(id) }
        return node
    }

    /// The id and the place of the node at `steps` in its parent. nil for the root.
    private func place(of steps: [TreeStep]) throws(OpFailure) -> (parent: String, step: TreeStep)? {
        guard let last = steps.last else { return nil }
        let parentSteps = Array(steps.dropLast())
        guard let parentID = document.root.node(at: parentSteps[...])?.id else {
            throw issue(.invalidNodeID, "root", "A parent of the node has no id.", "Give every node an id.")
        }
        return (parentID, last)
    }

    private func checkProps(_ props: [String: JSONValue], of node: SceneNode) throws(OpFailure) {
        let name = node.id ?? "?"
        guard catalog.component(node.type) != nil else {
            throw issue(.unknownType, name, "Type \"\(node.type)\" is not in the component catalog.", "Use a type from the catalog.")
        }
        for key in props.keys.sorted() {
            guard let spec = catalog.prop(key, of: node.type), let value = props[key] else {
                throw issue(.unknownProp, "\(name).\(key)", "Type \"\(node.type)\" has no prop \"\(key)\".", "Use a prop from the catalog.")
            }
            guard spec.accepts(value) else {
                let kinds = spec.acceptedKinds
                throw issue(.wrongPropType, "\(name).\(key)", "Prop \"\(key)\" takes \(kinds).", "Send a value of that kind.")
            }
        }
    }

    private func checkNewSubtree(_ root: SceneNode) throws(OpFailure) {
        var seen = Set(document.root.subtreeIDs)
        for node in root.subtree {
            guard let id = node.id, !id.isEmpty, !id.contains(".") else {
                throw issue(.invalidNodeID, node.id ?? "?", "A node id is not empty and has no \".\".", "Give the node a plain id.")
            }
            guard seen.insert(id).inserted else {
                throw issue(.duplicateNodeID, id, "The scene already has a node \"\(id)\".", "Use an id that is not in the scene.")
            }
            try checkProps(node.props, of: node)
        }
    }

    private func checkIndex(_ index: Int?, count: Int, path: String) throws(OpFailure) {
        guard let index, !(0...count).contains(index) else { return }
        throw issue(.invalidIndex, path, "Index \(index) is outside 0...\(count).", "Use an index from 0 to \(count).")
    }

    // MARK: Props

    mutating func setProps(_ id: String, _ props: [String: JSONValue]) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: id)
        let old = try node(id).props
        try checkProps(props, of: try node(id))
        _ = document.root.modify(at: steps[...]) { node in node.props.merge(props) { _, new in new } }
        touch([id])
        let restored = old.filter { props[$0.key] != nil }
        let added = props.keys.filter { old[$0] == nil }.sorted()
        var inverse: [SceneOp] = []
        if !restored.isEmpty { inverse.append(.setProps(node: id, props: restored)) }
        if !added.isEmpty { inverse.append(.removeProps(node: id, names: added)) }
        return inverse
    }

    mutating func removeProps(_ id: String, _ names: [String]) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: id)
        let old = try node(id).props
        let removed = old.filter { names.contains($0.key) }
        _ = document.root.modify(at: steps[...]) { node in
            for name in names { node.props[name] = nil }
        }
        touch([id])
        return removed.isEmpty ? [] : [.setProps(node: id, props: removed)]
    }

    // MARK: Add, remove, move, rename

    mutating func addNode(_ parentID: String, _ index: Int?, _ new: SceneNode, _ asFilter: Bool) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: parentID)
        let parent = try node(parentID)
        try checkNewSubtree(new)
        let count = asFilter ? (parent.filters ?? []).count : parent.children.count
        try checkIndex(index, count: count, path: parentID)
        _ = document.root.modify(at: steps[...]) { target in
            if asFilter {
                var list = target.filters ?? []
                list.insert(new, at: index ?? list.count)
                target.filters = list
            } else {
                target.children.insert(new, at: index ?? target.children.count)
            }
        }
        touch(new.subtreeIDs + [parentID])
        return [.removeNode(node: new.id ?? "")]
    }

    mutating func removeNode(_ id: String) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: id)
        let removed = try node(id)
        guard let (parentID, step) = try place(of: steps) else {
            throw issue(.invalidMove, id, "The root cannot be removed.", "Remove another node.")
        }
        let tracksBefore = document.timeline?.tracks ?? []
        let exportBefore = document.export
        cut(at: steps)
        let gone = Set(removed.subtreeIDs)
        document.timeline?.tracks.removeAll { gone.contains(trackNodeID($0.target)) }
        rewriteHide { $0.filter { !gone.contains($0) } }
        touch([parentID])
        var inverse = [restore(removed, parentID, step)]
        inverse += restoreTracks(before: tracksBefore, after: document.timeline?.tracks ?? [])
        if document.export != exportBefore { inverse.append(.setExport(exportBefore)) }
        return inverse
    }

    /// Takes the node at `steps` out of its parent.
    private mutating func cut(at steps: [TreeStep]) {
        guard let last = steps.last else { return }
        _ = document.root.modify(at: steps.dropLast()[...]) { parent in
            switch last {
            case .child(let index): parent.children.remove(at: index)
            case .filter(let index): parent.filters?.remove(at: index)
            }
        }
    }

    private func restore(_ node: SceneNode, _ parentID: String, _ step: TreeStep) -> SceneOp {
        switch step {
        case .child(let index): return .addNode(parent: parentID, index: index, node: node, asFilter: false)
        case .filter(let index): return .addNode(parent: parentID, index: index, node: node, asFilter: true)
        }
    }

    /// Operations that put the tracks that left `before` back at their old places.
    private func restoreTracks(before: [TimelineTrack], after: [TimelineTrack]) -> [SceneOp] {
        let kept = Set(after.map(\.target))
        guard let first = before.firstIndex(where: { !kept.contains($0.target) }) else { return [] }
        let tail = before[first...]
        let clear = tail.filter { kept.contains($0.target) }.map { SceneOp.setTrack(target: $0.target, track: nil) }
        return clear + tail.map { SceneOp.setTrack(target: $0.target, track: $0) }
    }

    mutating func moveNode(_ id: String, _ parentID: String, _ index: Int?) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: id)
        let moved = try node(id)
        let targetSteps = try path(of: parentID)
        guard let (oldParent, step) = try place(of: steps), case .child(let oldIndex) = step else {
            throw issue(.invalidMove, id, "Only a child node can move.", "Move a child node, not the root or a filter.")
        }
        guard !(targetSteps.starts(with: steps)) else {
            throw issue(.invalidMove, id, "A node cannot move into its own subtree.", "Pick a parent outside the node.")
        }
        cut(at: steps)
        guard let newSteps = document.path(to: parentID), let parent = document.root.node(at: newSteps[...]) else {
            throw unknownNode(parentID)
        }
        try checkIndex(index, count: parent.children.count, path: parentID)
        _ = document.root.modify(at: newSteps[...]) { $0.children.insert(moved, at: index ?? $0.children.count) }
        touch([id])
        return [.moveNode(node: id, parent: oldParent, index: oldIndex)]
    }

    mutating func renameNode(_ id: String, _ newID: String) throws(OpFailure) -> [SceneOp] {
        let steps = try path(of: id)
        guard !newID.isEmpty, !newID.contains(".") else {
            throw issue(.invalidNodeID, newID, "A node id is not empty and has no \".\".", "Use a plain id.")
        }
        if newID == id { return [] }
        guard !document.root.subtreeIDs.contains(newID) else {
            throw issue(.duplicateNodeID, newID, "The scene already has a node \"\(newID)\".", "Use an id that is not in the scene.")
        }
        _ = document.root.modify(at: steps[...]) { $0.id = newID }
        rewriteReferences(from: id, to: newID)
        changed = changed.map { $0 == id ? newID : $0 }
        touch([newID])
        return [.renameNode(node: newID, to: id)]
    }

    /// Points each track target and `export.*.hide` entry that names node `old` at node `new`.
    private mutating func rewriteReferences(from old: String, to new: String) {
        let tracks = document.timeline?.tracks ?? []
        for (index, track) in tracks.enumerated() where trackNodeID(track.target) == old {
            document.timeline?.tracks[index].target = new + track.target.dropFirst(old.count)
        }
        rewriteHide { $0.map { $0 == old ? new : $0 } }
    }

    /// Applies `transform` to the `hide` list of the still and the video export, when they have one.
    private mutating func rewriteHide(_ transform: ([String]) -> [String]) {
        var export = document.export
        if let hide = export.still?.hide { export.still?.hide = transform(hide) }
        if let hide = export.video?.hide { export.video?.hide = transform(hide) }
        document.export = export
    }

    // MARK: Tracks

    mutating func setTrack(_ target: String, _ track: TimelineTrack?) throws(OpFailure) -> [SceneOp] {
        try checkTrackTarget(target, track)
        let before = document.timeline?.tracks ?? []
        var tracks = before
        let existing = tracks.firstIndex { $0.target == target }
        if let track {
            if let existing { tracks[existing] = track } else { tracks.append(track) }
        } else if let existing {
            tracks.remove(at: existing)
        }
        var line = document.timeline ?? SceneTimeline()
        line.tracks = tracks
        document.timeline = line
        return setTrackInverse(target, existing, track, before: before, after: tracks)
    }

    private func checkTrackTarget(_ target: String, _ track: TimelineTrack?) throws(OpFailure) {
        let resolves = trackProp(target) != nil && document.path(to: trackNodeID(target)) != nil
        let sameTarget = track.map { $0.target == target } ?? true
        guard resolves, sameTarget else {
            throw issue(.unresolvedTarget, target, "Track target \"\(target)\" names no node prop, or the track has another target.", "Use `<node id>.<prop>` and a track with the same target.")
        }
    }

    private func setTrackInverse(_ target: String, _ existing: Int?, _ track: TimelineTrack?, before: [TimelineTrack], after: [TimelineTrack]) -> [SceneOp] {
        switch (existing, track) {
        case (let index?, _?): return [.setTrack(target: target, track: before[index])]
        case (_?, nil): return restoreTracks(before: before, after: after)
        case (nil, _?): return [.setTrack(target: target, track: nil)]
        case (nil, nil): return []
        }
    }
}
