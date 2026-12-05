import Foundation

/// One rule that a scene breaks. `fix` tells the caller (a person or an agent) what to change.
public struct SceneIssue: Codable, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable, CaseIterable {
        case invalidSceneID
        case missingMetaKind
        case unknownType
        case unknownProp
        case wrongPropType
        case missingNodeID
        case invalidNodeID
        case duplicateNodeID
        case unresolvedTarget
        /// Two or more timeline tracks have the same `target`. The second and each later one is reported.
        case duplicateTarget
        case unsortedKeys
        /// A prop value or a track key holds a NaN or an infinite number, which JSON cannot store.
        case nonFiniteNumber
        case unknownHideID
        /// An edit operation names a node that the scene does not have.
        case unknownNode
        /// An edit operation gives an index outside `0...count`.
        case invalidIndex
        /// An edit operation moves a node into its own subtree, or moves or removes the root.
        case invalidMove
        /// `assets.folder` is not a valid scene id.
        case invalidAssetFolder
    }

    public var code: Code
    /// Where the rule breaks: a node id, or a document path such as `timeline.tracks[3]`.
    public var path: String
    public var message: String
    public var fix: String

    public init(code: Code, path: String, message: String, fix: String) {
        self.code = code
        self.path = path
        self.message = message
        self.fix = fix
    }

    public var description: String { "\(code.rawValue): \(path): \(message)" }
}

/// The one validator of the locked scene format (I-APP-SCN-6). The store runs it before each write.
public enum SceneValidator {
    /// Lists every rule that `document` breaks.
    /// - Ensures: empty for each of the 192 shipped library scenes with the shipped catalog.
    /// - Ensures: reports, in document order:
    ///   a scene id that fails `LibraryLoader.isValidID`; an `assets.folder` that fails it (`invalidAssetFolder`); a missing `meta.kind` (also when `meta` is nil);
    ///   a node `type` that is not in `catalog`; a prop that `catalog.prop(_:of:)` does not have;
    ///   `wrongPropType`: a prop value that fits none of the `PropSpec.types` of its prop (`PropType` states what fits);
    ///   a node with no `id`, an id with a `.`, or an id used twice (children and filters count);
    ///   a track target or an `export.*.hide` id that names no node; track keys not sorted by `t`;
    ///   `duplicateTarget`: a track whose `target` an earlier track already has (one issue per extra track);
    ///   `nonFiniteNumber`: a NaN or infinite number in a prop value (at any depth of an object or array)
    ///   or in a track key (`t`, `v`, `bezier`).
    /// - Ensures: a duplicated id is reported once per extra use: an id used three times gives two
    ///   `duplicateNodeID` issues, each with the path of one extra use. The first use gives none.
    /// - Ensures: reports every code of `SceneIssue.Code` except `unknownNode`, `invalidIndex` and `invalidMove`.
    /// - Ensures: never reports `unknownNode`, `invalidIndex` or `invalidMove`; only `SceneEditor` does.
    /// - Ensures: does not change `document` and does not stop at the first issue.
    public static func issues(in document: SceneDocument, catalog: ComponentCatalog) -> [SceneIssue] {
        var walker = Walker(catalog: catalog)
        walker.checkHeader(document)
        walker.visit(document.root, path: "root")
        walker.checkTimeline(document.timeline)
        walker.checkHide(document.export)
        return walker.issues
    }
}

/// The state of one validation run: the issues so far and the node ids seen.
private struct Walker {
    let catalog: ComponentCatalog
    var issues: [SceneIssue] = []
    var seenIDs: Set<String> = []

    init(catalog: ComponentCatalog) {
        self.catalog = catalog
    }

    private mutating func add(_ code: SceneIssue.Code, _ path: String, _ message: String, _ fix: String) {
        issues.append(SceneIssue(code: code, path: path, message: message, fix: fix))
    }

    // MARK: Header

    mutating func checkHeader(_ document: SceneDocument) {
        if !LibraryLoader.isValidID(document.id) {
            add(.invalidSceneID, "id", "Scene id \"\(document.id)\" is not valid.",
                "Use lowercase letters, digits and -, and start with a letter or a digit.")
        }
        if let folder = document.assets.folder, !LibraryLoader.isValidID(folder) {
            add(.invalidAssetFolder, "assets.folder", "Asset folder \"\(folder)\" is not valid.",
                "Use the id of a scene: lowercase letters, digits and -, and start with a letter or a digit.")
        }
        if document.meta?.kind == nil {
            add(.missingMetaKind, "meta.kind", "The scene has no meta.kind.",
                "Set meta.kind to still, timed, live or video.")
        }
    }

    // MARK: Nodes

    mutating func visit(_ node: SceneNode, path: String) {
        let label = node.id ?? path
        checkID(node, path: path)
        checkType(node, label: label)
        for (index, child) in node.children.enumerated() {
            visit(child, path: "\(path).children[\(index)]")
        }
        for (index, filter) in (node.filters ?? []).enumerated() {
            visit(filter, path: "\(path).filters[\(index)]")
        }
    }

    private mutating func checkID(_ node: SceneNode, path: String) {
        guard let id = node.id, !id.isEmpty else {
            add(.missingNodeID, path, "A \(node.type) node has no id.", "Give the node a unique id.")
            return
        }
        if id.contains(".") {
            add(.invalidNodeID, id, "Node id \"\(id)\" has a dot.", "Remove the dot: a timeline target uses it as a separator.")
        }
        if !seenIDs.insert(id).inserted {
            add(.duplicateNodeID, path, "Node id \"\(id)\" is used more than once.", "Give each node its own id.")
        }
    }

    private mutating func checkType(_ node: SceneNode, label: String) {
        guard catalog.component(node.type) != nil else {
            add(.unknownType, label, "Node type \"\(node.type)\" is not in the component catalog.",
                "Use one of the catalog types.")
            return
        }
        for name in node.props.keys.sorted() {
            guard let value = node.props[name] else { continue }
            checkProp(name, value, of: node.type, label: label)
        }
    }

    private mutating func checkProp(_ name: String, _ value: JSONValue, of type: String, label: String) {
        guard let spec = catalog.prop(name, of: type) else {
            add(.unknownProp, "\(label).\(name)", "\(type) has no prop \"\(name)\".", "Use a prop that the catalog lists for \(type).")
            return
        }
        if !spec.accepts(value) {
            let kinds = spec.acceptedKinds
            add(.wrongPropType, "\(label).\(name)", "Prop \"\(name)\" of \(type) needs \(kinds).", "Give the prop a value of kind \(kinds).")
        } else if !Self.isFinite(value) {
            add(.nonFiniteNumber, "\(label).\(name)", "Prop \"\(name)\" of \(type) holds a NaN or infinite number.", "Use a finite number.")
        }
    }

    private static func isFinite(_ value: JSONValue) -> Bool {
        switch value {
        case .number(let number): return number.isFinite
        case .object(let fields): return fields.values.allSatisfy(isFinite)
        case .array(let items): return items.allSatisfy(isFinite)
        default: return true
        }
    }

    // MARK: Timeline and export

    mutating func checkTimeline(_ timeline: SceneTimeline?) {
        var targets: Set<String> = []
        for (index, track) in (timeline?.tracks ?? []).enumerated() {
            let path = "timeline.tracks[\(index)]"
            let nodeID = track.target.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            if !seenIDs.contains(nodeID) {
                add(.unresolvedTarget, path, "Target \"\(track.target)\" names no node.", "Use <node id>.<prop> with the id of a node in the scene.")
            }
            if !targets.insert(track.target).inserted {
                add(.duplicateTarget, path, "Target \"\(track.target)\" has more than one track.", "Keep one track for each target.")
            }
            checkKeys(track, path: path)
        }
    }

    private mutating func checkKeys(_ track: TimelineTrack, path: String) {
        let keys = track.keys ?? []
        let times = keys.map(\.t)
        if zip(times, times.dropFirst()).contains(where: { $0 > $1 }) {
            add(.unsortedKeys, path, "The keys of \"\(track.target)\" are not sorted by t.", "Sort the keys by t, smallest first.")
        }
        let numbers = keys.flatMap { [$0.t, $0.v] + ($0.bezier ?? []) }
        if numbers.contains(where: { !$0.isFinite }) {
            add(.nonFiniteNumber, path, "A key of \"\(track.target)\" holds a NaN or infinite number.", "Use finite numbers in keys.")
        }
    }

    mutating func checkHide(_ export: ExportBlock) {
        let toggles = [("still", export.still), ("video", export.video)]
        for (kind, toggle) in toggles {
            for id in toggle?.hide ?? [] where !seenIDs.contains(id) {
                add(.unknownHideID, "export.\(kind).hide", "Hide id \"\(id)\" names no node.", "Use the id of a node in the scene, or remove it.")
            }
        }
    }
}
