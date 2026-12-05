import Foundation
import LumenComponents

/// The state of one edit while its operations apply, one after the other, on a copy of the document.
struct EditState {
    var document: SceneDocument
    let catalog: ComponentCatalog
    /// Ids touched by the operations so far (new ids after a rename). Ids of removed nodes are filtered at the end.
    var changed: [String] = []

    init(document: SceneDocument, catalog: ComponentCatalog) {
        self.document = document
        self.catalog = catalog
    }

    mutating func touch(_ ids: [String]) {
        for id in ids where !changed.contains(id) { changed.append(id) }
    }

    /// Applies one operation and returns the operations that undo it, in apply order.
    mutating func apply(_ op: SceneOp) throws(OpFailure) -> [SceneOp] {
        let inverse: [SceneOp]
        if let nodeInverse = try applyNodeOp(op) {
            inverse = nodeInverse
        } else {
            inverse = applyDocumentOp(op)
        }
        document.normalize()
        return inverse
    }

    private mutating func applyNodeOp(_ op: SceneOp) throws(OpFailure) -> [SceneOp]? {
        switch op {
        case .setProps(let node, let props): return try setProps(node, props)
        case .removeProps(let node, let names): return try removeProps(node, names)
        case .addNode(let parent, let index, let node, let asFilter): return try addNode(parent, index, node, asFilter)
        case .removeNode(let node): return try removeNode(node)
        case .moveNode(let node, let parent, let index): return try moveNode(node, parent, index)
        case .renameNode(let node, let newID): return try renameNode(node, newID)
        case .setTrack(let target, let track): return try setTrack(target, track)
        default: return nil
        }
    }

    private mutating func applyDocumentOp(_ op: SceneOp) -> [SceneOp] {
        switch op {
        case .setMarkers(let markers):
            let old = document.timeline?.markers ?? []
            var line = document.timeline ?? SceneTimeline()
            line.markers = markers
            document.timeline = line
            return [.setMarkers(old)]
        case .setCanvas(let canvas):
            defer { document.canvas = canvas }
            return [.setCanvas(document.canvas)]
        case .setMeta(let meta):
            defer { document.meta = meta }
            return [.setMeta(document.meta ?? SceneMeta())]
        case .setExport(let export):
            defer { document.export = export }
            return [.setExport(document.export)]
        case .setAudio(let audio):
            defer { document.audio = audio }
            return [.setAudio(document.audio)]
        case .setAssets(let assets):
            defer { document.assets = assets }
            return [.setAssets(document.assets)]
        default:
            return []
        }
    }
}

/// How much of the canvas one operation touches.
func editImpact(of op: SceneOp) -> EditImpact {
    switch op {
    case .setProps, .removeProps, .setMeta, .setExport: return .props
    case .setTrack, .setMarkers: return .timeline
    case .addNode, .removeNode, .moveNode, .renameNode, .setCanvas, .setAudio, .setAssets: return .structure
    }
}

enum EditRun {
    static func apply(_ edit: SceneEdit, to document: SceneDocument, catalog: ComponentCatalog) throws(EditError) -> EditOutcome {
        let actual = SceneDigest.of(document)
        if let expected = edit.expectedDigest, expected != actual {
            throw .conflict(expected: expected, actual: actual)
        }
        guard edit.ops.count <= SceneEdit.maxOps else {
            throw .tooManyOps(count: edit.ops.count, limit: SceneEdit.maxOps)
        }
        var state = EditState(document: document, catalog: catalog)
        state.document.normalize()
        var inverse: [SceneOp] = []
        var impact = EditImpact.none
        for (index, op) in edit.ops.enumerated() {
            do {
                inverse = try state.apply(op) + inverse
            } catch {
                throw .operation(index: index, issue: error.issue)
            }
            impact = max(impact, editImpact(of: op))
        }
        let issues = SceneValidator.issues(in: state.document, catalog: catalog)
        guard issues.isEmpty else { throw .invalid(issues) }
        let ids = Set(state.changed)
        return EditOutcome(
            document: state.document,
            digest: SceneDigest.of(state.document),
            inverse: inverse,
            changedNodes: state.document.root.subtreeIDs.filter { ids.contains($0) },
            impact: impact)
    }
}
