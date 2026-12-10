import CryptoKit
import Foundation
import LumenComponents
import LumenEdit

// Private helpers for the stored shapes: the summary columns, the snapshot types, and the byte forms.

/// The SHA-256 of `data`, lowercase hex (the `sourceDigest` form).
func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The sorted component types and the node count of a scene tree. Every node counts: children and filters
/// (the same count as `SceneOutline.nodeCount`).
func census(of root: SceneNode) -> (types: [String], count: Int) {
    var types = Set<String>()
    var count = 0
    func walk(_ node: SceneNode) {
        types.insert(node.type)
        count += 1
        for filter in node.filters ?? [] { walk(filter) }
        for child in node.children { walk(child) }
    }
    walk(root)
    return (types.sorted(), count)
}

extension SceneRecord {
    /// A record with empty columns; `assign(_:digest:date:)` fills them.
    static func blank(key: String, libraryID: String, categoryID: String, sceneID: String, order: Int, sourcePath: String, now: Date) -> SceneRecord {
        SceneRecord(
            key: key, libraryID: libraryID, categoryID: categoryID, sceneID: sceneID, order: order, name: "", summary: "",
            kind: SceneMeta.Kind.still.rawValue, tags: [], width: 0, height: 0, fps: 0, duration: 0, originGenerator: nil,
            digest: "", revision: 1, sourcePath: sourcePath, sourceDigest: nil, sourceKept: false,
            componentTypes: [], nodeCount: 0, createdAt: now, updatedAt: now
        )
    }

    /// Recomputes every summary column from `doc`.
    func assign(_ doc: SceneDocument, digest value: SceneDigest, date: Date) {
        digest = value.value
        name = doc.displayName
        summary = doc.meta?.summary ?? ""
        kind = doc.renderKind.rawValue
        tags = doc.meta?.tags ?? []
        width = doc.canvas.width
        height = doc.canvas.height
        fps = doc.canvas.fps
        duration = doc.canvas.durationSeconds
        let found = census(of: doc.root)
        componentTypes = found.types
        nodeCount = found.count
        updatedAt = date
    }

    var origin: SceneOrigin {
        if let generator = originGenerator { return .generated(by: generator) }
        return .authored
    }

    var ref: SceneRef { SceneRef(library: libraryID, scene: sceneID) }

    /// The `Sendable` snapshot of this row.
    var summaryValue: SceneSummary {
        SceneSummary(
            ref: ref, categoryID: categoryID, order: order, name: name, summary: summary,
            kind: SceneMeta.Kind(rawValue: kind) ?? .still, tags: tags, width: width, height: height, fps: fps,
            duration: duration, origin: origin, digest: SceneDigest(value: digest), revision: revision,
            updatedAt: updatedAt, componentTypes: componentTypes, nodeCount: nodeCount, link: linkSource.flatMap { SceneRef($0) }
        )
    }

    /// True when the scene passes every set field of `query`. `words` are the lowercase words of `query.text`.
    func matches(_ query: SceneQuery, words: [String]) -> Bool {
        if let wanted = query.kind, wanted.rawValue != kind { return false }
        if let tag = query.tag, !tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { return false }
        if let component = query.usesComponent, !componentTypes.contains(component) { return false }
        guard !words.isEmpty else { return true }
        let haystack = ([sceneID, name, summary] + tags).joined(separator: " ").lowercased()
        return words.allSatisfy { haystack.contains($0) }
    }
}

extension CategoryRecord {
    /// The `Sendable` snapshot of this row, with the scene count that the caller already knows.
    func summaryValue(sceneCount: Int) -> CategorySummary {
        CategorySummary(
            id: key, libraryID: libraryID, categoryID: categoryID, name: name, summary: summary, symbol: symbol,
            media: CategoryManifest.Media(rawValue: media) ?? .image, order: order, sceneCount: sceneCount
        )
    }
}
