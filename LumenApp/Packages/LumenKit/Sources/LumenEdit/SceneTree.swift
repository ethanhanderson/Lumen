import Foundation
import LumenComponents

/// One step from a node to a node below it: into `children[i]` or into `filters[i]`.
enum TreeStep: Equatable {
    case child(Int)
    case filter(Int)
}

/// A refused operation. `SceneEditor.apply` adds the operation index and makes an `EditError.operation`.
struct OpFailure: Error {
    let issue: SceneIssue
}

extension SceneNode {
    /// The nodes of the subtree in draw order: this node, its filters, then its children.
    var subtree: [SceneNode] {
        [self] + (filters ?? []).flatMap(\.subtree) + children.flatMap(\.subtree)
    }

    /// The ids of the subtree nodes that have one, in draw order.
    var subtreeIDs: [String] {
        subtree.compactMap(\.id)
    }

    /// The steps from this node to the node `id`, in draw order; `[]` for this node; nil when there is none.
    func path(to id: String) -> [TreeStep]? {
        if self.id == id { return [] }
        for (index, filter) in (filters ?? []).enumerated() {
            if let rest = filter.path(to: id) { return [.filter(index)] + rest }
        }
        for (index, child) in children.enumerated() {
            if let rest = child.path(to: id) { return [.child(index)] + rest }
        }
        return nil
    }

    /// The node at the end of `path`, or nil when the path leaves the tree.
    func node(at path: ArraySlice<TreeStep>) -> SceneNode? {
        guard let step = path.first else { return self }
        switch step {
        case .child(let index):
            return children.indices.contains(index) ? children[index].node(at: path.dropFirst()) : nil
        case .filter(let index):
            guard let list = filters, list.indices.contains(index) else { return nil }
            return list[index].node(at: path.dropFirst())
        }
    }

    /// Runs `body` on the node at the end of `path`. nil when the path leaves the tree.
    mutating func modify<T>(at path: ArraySlice<TreeStep>, _ body: (inout SceneNode) -> T) -> T? {
        guard let step = path.first else { return body(&self) }
        switch step {
        case .child(let index):
            guard children.indices.contains(index) else { return nil }
            return children[index].modify(at: path.dropFirst(), body)
        case .filter(let index):
            guard var list = filters, list.indices.contains(index) else { return nil }
            filters = nil
            let result = list[index].modify(at: path.dropFirst(), body)
            filters = list
            return result
        }
    }

    /// Puts the nodes with an empty `filters` list into normal form (`filters == nil`), in the whole subtree.
    mutating func normalizeFilters() {
        if filters?.isEmpty == true { filters = nil }
        for index in children.indices { children[index].normalizeFilters() }
        filters = filters?.map { node in
            var copy = node
            copy.normalizeFilters()
            return copy
        }
    }
}

extension SceneDocument {
    /// Puts the document into normal form: no empty `filters`, no empty `timeline.markers`,
    /// and no `timeline` that has neither a track nor a marker.
    mutating func normalize() {
        root.normalizeFilters()
        if timeline?.markers?.isEmpty == true { timeline?.markers = nil }
        if let line = timeline, line.tracks.isEmpty, line.markers == nil { timeline = nil }
    }

    /// The path to the node `id`, or nil.
    func path(to id: String) -> [TreeStep]? {
        root.path(to: id)
    }
}

/// The first segment of a track target `<node id>.<prop>[.<field>]`.
func trackNodeID(_ target: String) -> String {
    String(target.prefix { $0 != "." })
}

/// The part of a track target after the node id, or nil when there is none.
func trackProp(_ target: String) -> String? {
    guard let dot = target.firstIndex(of: ".") else { return nil }
    let rest = target[target.index(after: dot)...]
    return rest.isEmpty ? nil : String(rest)
}
