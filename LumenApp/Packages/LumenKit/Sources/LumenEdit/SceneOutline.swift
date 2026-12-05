import Foundation
import LumenComponents

/// How much of each node an outline carries.
public enum OutlineDetail: String, Codable, Sendable {
    /// id, type, place, and a one-line summary.
    case concise
    /// Also every prop whose value differs from the catalog default.
    case detailed
}

/// One node in an outline: enough to pick the node for an edit without the scene file.
public struct OutlineNode: Codable, Equatable, Sendable {
    public enum Slot: String, Codable, Sendable { case root, child, filter }

    public var id: String
    public var type: String
    public var parent: String?
    public var slot: Slot
    /// 0 for the first node of the outline; a child or a filter is one deeper than its parent.
    public var depth: Int
    /// The content a person names the node by: the `text` prop of a Text or TextTexture, the file name of an
    /// ImageTexture, the `color` prop of a SolidColor. nil for other types. Cut to 80 characters.
    public var summary: String?
    /// Props that the scene sets to a value other than the catalog default (a set prop with no catalog
    /// default always counts). nil in a concise outline.
    public var props: [String: JSONValue]?
    /// Prop paths that a timeline track drives, such as `opacity` or `transform.offsetX`.
    public var animated: [String]

    public init(id: String, type: String, parent: String?, slot: Slot, depth: Int, summary: String?, props: [String: JSONValue]?, animated: [String]) {
        self.id = id
        self.type = type
        self.parent = parent
        self.slot = slot
        self.depth = depth
        self.summary = summary
        self.props = props
        self.animated = animated
    }
}

/// The component list of a scene, in draw order, for the agent tools.
public struct SceneOutline: Codable, Equatable, Sendable {
    public var sceneID: String
    public var name: String
    public var kind: SceneMeta.Kind
    public var canvas: CanvasSettings
    /// The digest of the whole scene, also when `nodes` is cut.
    public var digest: SceneDigest
    /// The number of nodes in the whole scene.
    public var nodeCount: Int
    public var nodes: [OutlineNode]
    /// True only when a node INSIDE the requested subtree (the whole scene when `under` is nil) was left out
    /// by `limit` or `depth`. A node outside the subtree never counts.
    public var truncated: Bool
    public var markers: [TimelineMarker]

    public init(sceneID: String, name: String, kind: SceneMeta.Kind, canvas: CanvasSettings, digest: SceneDigest, nodeCount: Int, nodes: [OutlineNode], truncated: Bool, markers: [TimelineMarker]) {
        self.sceneID = sceneID
        self.name = name
        self.kind = kind
        self.canvas = canvas
        self.digest = digest
        self.nodeCount = nodeCount
        self.nodes = nodes
        self.truncated = truncated
        self.markers = markers
    }
}

/// One prop of a node with its catalog facts.
public struct NodeProp: Codable, Equatable, Sendable {
    public var spec: PropSpec
    /// The value in the scene, or the default when the scene does not set the prop.
    public var value: JSONValue?
    public var isSet: Bool
    public var isAnimated: Bool

    public init(spec: PropSpec, value: JSONValue?, isSet: Bool, isAnimated: Bool) {
        self.spec = spec
        self.value = value
        self.isSet = isSet
        self.isAnimated = isAnimated
    }
}

/// Everything about one node: every prop it can take, its children, its filters, its tracks.
public struct NodeDetail: Codable, Equatable, Sendable {
    public var node: OutlineNode
    public var props: [NodeProp]
    public var children: [String]
    public var filters: [String]
    public var tracks: [TimelineTrack]

    public init(node: OutlineNode, props: [NodeProp], children: [String], filters: [String], tracks: [TimelineTrack]) {
        self.node = node
        self.props = props
        self.children = children
        self.filters = filters
        self.tracks = tracks
    }
}

public enum SceneOutliner {
    /// Lists the nodes of `document` in draw order (a node, then its filters, then its children).
    /// - Ensures: `limit` is clamped to `1...2000` and a negative `depth` to 0; no input traps.
    /// - Ensures: `digest` and `nodeCount` describe the whole scene.
    /// - Ensures: `truncated` is true only when a node inside the requested subtree was left out (by `limit` or `depth`);
    ///   with `under`, nodes outside that subtree are not "left out".
    /// - Ensures: with `depth`, a node deeper than `depth` (counted from the first node of the list) is left out.
    /// - Ensures: with `under`, the list starts at that node; an unknown `under` gives an empty list and `truncated == false`.
    public static func outline(of document: SceneDocument, catalog: ComponentCatalog, detail: OutlineDetail, under: String?, depth: Int?, limit: Int) -> SceneOutline {
        let limit = min(max(limit, 1), 2000)
        let depth = depth.map { max($0, 0) }
        let all = OutlineEntry.flatten(document.root)
        let subtree = OutlineEntry.subtree(of: all, under: under)
        let inDepth = subtree.filter { depth == nil || $0.depth <= depth ?? 0 }
        let shown = inDepth.prefix(limit)
        let tracks = document.timeline?.tracks ?? []
        return SceneOutline(
            sceneID: document.id,
            name: document.displayName,
            kind: document.renderKind,
            canvas: document.canvas,
            digest: SceneDigest.of(document),
            nodeCount: all.count,
            nodes: shown.map { $0.outlineNode(catalog: catalog, detail: detail, tracks: tracks) },
            truncated: shown.count < subtree.count,
            markers: document.timeline?.markers ?? [])
    }

    /// The full detail of one node, or nil when no node has `id`.
    /// - Ensures: `props` has one entry for each catalog prop of the node type and each common prop.
    public static func node(_ id: String, in document: SceneDocument, catalog: ComponentCatalog) -> NodeDetail? {
        guard let entry = OutlineEntry.flatten(document.root).first(where: { $0.node.id == id }) else { return nil }
        let tracks = (document.timeline?.tracks ?? []).filter { trackNodeID($0.target) == id }
        let own = catalog.component(entry.node.type)?.props ?? []
        let specs = own + catalog.common.filter { common in !own.contains { $0.name == common.name } }
        let props = specs.map { spec in
            NodeProp(
                spec: spec,
                value: entry.node.props[spec.name] ?? spec.defaultValue,
                isSet: entry.node.props[spec.name] != nil,
                isAnimated: tracks.contains { isDriven(spec.name, by: $0.target) })
        }
        return NodeDetail(
            node: entry.outlineNode(catalog: catalog, detail: .detailed, tracks: tracks),
            props: props,
            children: entry.node.children.compactMap(\.id),
            filters: (entry.node.filters ?? []).compactMap(\.id),
            tracks: tracks)
    }

    /// Whether the track `target` (`<id>.<prop>[.<field>]`) drives the prop `name`.
    private static func isDriven(_ name: String, by target: String) -> Bool {
        guard let prop = trackProp(target) else { return false }
        return prop == name || prop.hasPrefix(name + ".")
    }
}

/// One node of the scene with the place it has in the outline.
private struct OutlineEntry {
    let node: SceneNode
    let parent: String?
    let slot: OutlineNode.Slot
    let depth: Int

    /// Every node of the tree in draw order, with depth counted from `root`.
    static func flatten(_ root: SceneNode) -> [OutlineEntry] {
        var entries: [OutlineEntry] = []
        append(root, parent: nil, slot: .root, depth: 0, to: &entries)
        return entries
    }

    private static func append(_ node: SceneNode, parent: String?, slot: OutlineNode.Slot, depth: Int, to entries: inout [OutlineEntry]) {
        entries.append(OutlineEntry(node: node, parent: parent, slot: slot, depth: depth))
        for filter in node.filters ?? [] { append(filter, parent: node.id, slot: .filter, depth: depth + 1, to: &entries) }
        for child in node.children { append(child, parent: node.id, slot: .child, depth: depth + 1, to: &entries) }
    }

    /// The entries of the subtree that starts at `under` (all entries when nil), with depth counted from its first node.
    static func subtree(of all: [OutlineEntry], under: String?) -> [OutlineEntry] {
        guard let under else { return all }
        guard let start = all.firstIndex(where: { $0.node.id == under }) else { return [] }
        let base = all[start].depth
        let rest = all[(start + 1)...].prefix { $0.depth > base }
        return ([all[start]] + rest).map { OutlineEntry(node: $0.node, parent: $0.parent, slot: $0.slot, depth: $0.depth - base) }
    }

    func outlineNode(catalog: ComponentCatalog, detail: OutlineDetail, tracks: [TimelineTrack]) -> OutlineNode {
        let id = node.id ?? ""
        let animated = tracks.filter { trackNodeID($0.target) == id }.compactMap { trackProp($0.target) }
        return OutlineNode(
            id: id,
            type: node.type,
            parent: parent,
            slot: slot,
            depth: depth,
            summary: summary(),
            props: detail == .detailed ? changedProps(catalog: catalog) : nil,
            animated: animated)
    }

    /// The props whose value differs from the catalog default; a prop without a default always counts.
    private func changedProps(catalog: ComponentCatalog) -> [String: JSONValue] {
        node.props.filter { catalog.prop($0.key, of: node.type)?.defaultValue != $0.value }
    }

    private func summary() -> String? {
        let text: String?
        switch node.type {
        case "Text", "TextTexture": text = node.props["text"]?.string
        case "ImageTexture": text = node.props["url"]?.string.map { ($0 as NSString).lastPathComponent }
        case "SolidColor": text = node.props["color"]?.string
        default: text = nil
        }
        return text.map { String($0.replacingOccurrences(of: "\n", with: " ").prefix(80)) }
    }
}
