import Foundation
import LumenComponents

/// One typed change to a scene. Nodes are named by id (I-APP-SCN-4: ids are unique in a scene).
///
/// Wire form (agents, CLI, socket): ONE flat JSON object per operation, with an `op` discriminator that is the case
/// name. Keys that are not listed for a case are an error. Optional keys can be left out.
/// ```
/// {"op":"setProps",    "node":"title", "props":{"text":"Hi","size":64}}
/// {"op":"removeProps", "node":"title", "names":["size"]}
/// {"op":"addNode",     "parent":"card", "index":0, "node":{<SceneNode>}, "asFilter":false}   // index, asFilter optional (nil, false)
/// {"op":"removeNode",  "node":"card"}
/// {"op":"moveNode",    "node":"label", "parent":"root", "index":0}                           // index optional (nil = last)
/// {"op":"renameNode",  "node":"title", "to":"headline"}
/// {"op":"setTrack",    "target":"title.opacity", "track":{<TimelineTrack>}}                  // track null or missing removes it
/// {"op":"setMarkers",  "markers":[{"name":"in","t":0}]}
/// {"op":"setCanvas",   "canvas":{<CanvasSettings>}}
/// {"op":"setMeta",     "meta":{<SceneMeta>}}
/// {"op":"setExport",   "export":{<ExportBlock>}}
/// {"op":"setAudio",    "audio":{<SceneAudio>}}                                               // audio null or missing clears it
/// {"op":"setAssets",   "assets":{<SceneAssets>}}                                             // replaces the whole assets block
/// ```
/// `init(from:)` throws `DecodingError` for an unknown `op`, a missing required key, or an unknown key.
/// `encode(to:)` writes the form above with `index` and `asFilter` left out when they are nil or false.
public enum SceneOp: Codable, Equatable, Sendable {
    /// Sets each prop in `props` on the node. Props that are not named keep their value.
    case setProps(node: String, props: [String: JSONValue])
    /// Removes props from the node, so the engine default applies.
    case removeProps(node: String, names: [String])
    /// Adds `node` (with its subtree) under `parent`, as a child or, with `asFilter`, as a filter.
    /// `index` is the place in the target list (the children, or the filters when `asFilter`); nil appends.
    /// A given `index` must be in `0...count` of that list (`invalidIndex` otherwise).
    case addNode(parent: String, index: Int?, node: SceneNode, asFilter: Bool)
    /// Removes the node and its subtree, and each track and `export.hide` entry that names a removed node.
    /// A filter node can be removed; the root cannot (`invalidMove`).
    case removeNode(node: String)
    /// Moves a CHILD node under `parent` at `index` (nil = last). `index` is the place in the children of `parent`
    /// AFTER the node is taken out, so it is in `0...count` of that list. A node cannot move into its own subtree.
    /// A filter node or the root cannot move: the result is `.operation` with `invalidMove`.
    case moveNode(node: String, parent: String, index: Int?)
    /// Changes a node id, and each track target and `export.hide` entry that names it.
    case renameNode(node: String, to: String)
    /// Sets or removes (`track == nil`) the timeline track of one target `<node id>.<prop>[.<field>]`.
    /// A new target adds the track at the END of `timeline.tracks`; an existing target is replaced IN PLACE.
    case setTrack(target: String, track: TimelineTrack?)
    /// Replaces the timeline markers. `setMarkers([])` gives `markers == nil` (normal form).
    case setMarkers([TimelineMarker])
    case setCanvas(CanvasSettings)
    case setMeta(SceneMeta)
    case setExport(ExportBlock)
    case setAudio(SceneAudio?)
    /// Replaces the whole `assets` block (photos, fonts, sdf, and `folder`). The inverse is the old block.
    case setAssets(SceneAssets)

    /// Reads the flat wire form described on the type.
    public init(from decoder: Decoder) throws {
        self = try SceneOpWire.decode(decoder)
    }

    /// Writes the flat wire form described on the type.
    public func encode(to encoder: Encoder) throws {
        try SceneOpWire.encode(self, to: encoder)
    }
}

/// One atomic batch of operations: all apply, or none (the `editor.scene.edit` model of Godot Editor MCP).
public struct SceneEdit: Codable, Equatable, Sendable {
    public static let maxOps = 128

    /// The name of the undo step, shown in the Edit menu and in the scene history.
    public var label: String
    /// The digest that the caller read. nil skips the check (the app's own UI edits).
    public var expectedDigest: SceneDigest?
    public var ops: [SceneOp]

    public init(label: String, expectedDigest: SceneDigest?, ops: [SceneOp]) {
        self.label = label
        self.expectedDigest = expectedDigest
        self.ops = ops
    }
}

/// How much of the live canvas an edit touches. The canvas picks the cheapest way to show it.
public enum EditImpact: Int, Codable, Sendable, Comparable {
    case none
    /// Prop values, the meta block, or the export block.
    case props
    /// Tracks or markers.
    case timeline
    /// Nodes added, removed, moved or renamed, or the canvas, audio or assets block changed.
    case structure

    public static func < (lhs: EditImpact, rhs: EditImpact) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The result of an applied edit.
public struct EditOutcome: Equatable, Sendable {
    public var document: SceneDocument
    public var digest: SceneDigest
    /// Operations that turn `document` back into the scene before the edit, in apply order.
    /// Empty for the outcome of a `revert` or an import update (`SceneDatabase`): no operation list describes them,
    /// and their undo uses the stored snapshot. Then `impact` is `.structure`.
    public var inverse: [SceneOp]
    /// Ids of nodes that were added, changed, moved or renamed (new ids), in the order of the result document.
    /// A removed node is not listed; its parent is.
    public var changedNodes: [String]
    public var impact: EditImpact

    public init(document: SceneDocument, digest: SceneDigest, inverse: [SceneOp], changedNodes: [String], impact: EditImpact) {
        self.document = document
        self.digest = digest
        self.inverse = inverse
        self.changedNodes = changedNodes
        self.impact = impact
    }
}

public enum EditError: Error, Equatable, Sendable {
    /// The scene changed after the caller read it. Read the scene again and send the edit again.
    case conflict(expected: SceneDigest, actual: SceneDigest)
    case tooManyOps(count: Int, limit: Int)
    /// Operation `index` cannot apply. `issue.code` is `unknownNode`, `invalidIndex`, `invalidMove`,
    /// `duplicateNodeID` or `invalidNodeID` (an added or renamed id), `unknownType`, `unknownProp`,
    /// `wrongPropType` (the node or props of that operation: one unknown prop in a `setProps` is `unknownProp` here,
    /// not `.invalid`), or `unresolvedTarget` (a `setTrack` target).
    case operation(index: Int, issue: SceneIssue)
    /// Every operation applied, but the whole result breaks the scene format in a way that no single
    /// operation shows (for example `unknownHideID` after `setExport`).
    case invalid([SceneIssue])
}

public enum SceneEditor {
    /// Applies `edit` to `document`.
    ///
    /// Normal form (I-APP-EDIT-2 holds for it): `timeline` is nil when it has no track and no marker; `timeline.markers`
    /// is nil when empty; `SceneNode.filters` is nil when empty. After every edit the result is in normal form.
    /// - Requires: `document` has no `SceneValidator` issue.
    /// - Normalizes: `document` into normal form BEFORE the first operation, and the result says so: the
    ///   `.conflict` check compares `expectedDigest` with the digest of `document` AS GIVEN, but `inverse` restores the
    ///   NORMALIZED input (equal to the input when it was in normal form).
    /// - Ensures: on success the result has no `SceneValidator` issue, `digest == SceneDigest.of(document)`,
    ///   and applying `inverse` to the result gives a document `==` to the input in normal form (I-APP-EDIT-2).
    /// - Ensures: an edit with no operation returns the input in normal form with `impact == .none`.
    /// - Ensures: `impact` is the largest impact of the operations.
    /// - Throws: `EditError`, before any change is visible: `.conflict` when `expectedDigest` is not nil and
    ///   is not the digest of `document`; `.tooManyOps` above `SceneEdit.maxOps`; `.operation` for the first
    ///   operation that cannot apply; `.invalid` when the result breaks the format.
    public static func apply(_ edit: SceneEdit, to document: SceneDocument, catalog: ComponentCatalog) throws(EditError) -> EditOutcome {
        try EditRun.apply(edit, to: document, catalog: catalog)
    }
}
