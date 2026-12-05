import Foundation
import LumenComponents
import LumenEdit
import Testing

/// Shared test data for the edit model. The catalog and the document are small values built here.
enum Fixture {
    static let catalog = ComponentCatalog(
        common: [
            PropSpec(name: "opacity", type: .number),
            PropSpec(name: "transform", type: .object)
        ],
        components: [
            ComponentSpec(name: "Group", props: []),
            ComponentSpec(name: "SolidColor", props: [
                PropSpec(name: "color", type: .color, defaultValue: .string("#000000"))
            ]),
            ComponentSpec(name: "Text", props: [
                PropSpec(name: "text", type: .string, defaultValue: .string("")),
                PropSpec(name: "size", type: .number, defaultValue: .number(32))
            ]),
            ComponentSpec(name: "Blur", props: [
                PropSpec(name: "radius", type: .number, defaultValue: .number(4))
            ])
        ]
    )

    /// root (Group)
    ///   bg (SolidColor), title (Text, filter blur), card (Group) { label (Text), sub (Text) }
    /// Tracks: `title.opacity`, `card.transform.offsetX`. `export.still.hide` names `bg`.
    static func document() -> SceneDocument {
        let title = SceneNode(
            type: "Text", id: "title",
            props: ["text": .string("Hello"), "size": .number(32)],
            filters: [SceneNode(type: "Blur", id: "blur", props: ["radius": .number(8)])]
        )
        let card = SceneNode(type: "Group", id: "card", children: [
            SceneNode(type: "Text", id: "label", props: ["text": .string("Label")]),
            SceneNode(type: "Text", id: "sub", props: ["text": .string("Sub"), "size": .number(20)])
        ])
        let root = SceneNode(type: "Group", id: "root", children: [
            SceneNode(type: "SolidColor", id: "bg", props: ["color": .string("#112233")]),
            title,
            card
        ])
        return SceneDocument(
            id: "fixture-scene",
            meta: SceneMeta(name: "Fixture", kind: .timed),
            canvas: CanvasSettings(width: 1920, height: 1080, durationSeconds: 4),
            root: root,
            export: ExportBlock(still: ExportToggle(hide: ["bg"])),
            timeline: SceneTimeline(
                tracks: [
                    TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 0), TimelineKey(t: 1, v: 1)]),
                    TimelineTrack(target: "card.transform.offsetX", keys: [TimelineKey(t: 0, v: 0), TimelineKey(t: 2, v: 100)])
                ],
                markers: [TimelineMarker(name: "in", t: 0)]
            )
        )
    }

    /// Node ids in draw order: a node, then its filters, then its children.
    static let drawOrder = ["root", "bg", "title", "blur", "card", "label", "sub"]
}

/// The node with `id` anywhere in the tree (children and filters).
func findNode(_ id: String, in document: SceneDocument) -> SceneNode? {
    func walk(_ node: SceneNode) -> SceneNode? {
        if node.id == id { return node }
        for next in (node.filters ?? []) + node.children {
            if let found = walk(next) { return found }
        }
        return nil
    }
    return walk(document.root)
}

func allNodeIDs(_ document: SceneDocument) -> [String] {
    func walk(_ node: SceneNode) -> [String] {
        [node.id].compactMap { $0 } + (node.filters ?? []).flatMap(walk) + node.children.flatMap(walk)
    }
    return walk(document.root)
}

func trackTargets(_ document: SceneDocument) -> [String] {
    (document.timeline?.tracks ?? []).map(\.target)
}

/// Applies ops with no digest check. Throws the `EditError`.
func applyOps(_ ops: [SceneOp], to document: SceneDocument = Fixture.document(), expectedDigest: SceneDigest? = nil) throws -> EditOutcome {
    try SceneEditor.apply(SceneEdit(label: "test", expectedDigest: expectedDigest, ops: ops), to: document, catalog: Fixture.catalog)
}

/// The `EditError` of an edit that must fail, or nil when the edit applied.
func editFailure(_ ops: [SceneOp], on document: SceneDocument = Fixture.document(), expectedDigest: SceneDigest? = nil) -> EditError? {
    let result = Result<EditOutcome, EditError>(catching: { () throws(EditError) -> EditOutcome in
        try SceneEditor.apply(SceneEdit(label: "test", expectedDigest: expectedDigest, ops: ops), to: document, catalog: Fixture.catalog)
    })
    if case .failure(let error) = result { return error }
    return nil
}

// MARK: Real scenes

/// The repo root: the nearest parent folder of this file that holds `Libraries`.
func repoRoot(from file: String = #filePath) -> URL? {
    var folder = URL(fileURLWithPath: file).deletingLastPathComponent()
    while folder.path != "/" {
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("Libraries").path) { return folder }
        folder = folder.deletingLastPathComponent()
    }
    return nil
}

/// Every `*.lumen.json` below `Libraries/`, at any depth (a library directly under it, or in a folder of design files), sorted.
let realSceneURLs: [URL] = {
    guard let root = repoRoot() else { return [] }
    let walker = FileManager.default.enumerator(at: root.appendingPathComponent("Libraries"), includingPropertiesForKeys: nil)
    var urls: [URL] = []
    while let url = walker?.nextObject() as? URL {
        if url.lastPathComponent.hasSuffix(".lumen.json") { urls.append(url) }
    }
    return urls.sorted { $0.path < $1.path }
}()

/// The shipped catalog, or nil when `components.v1.json` is not generated yet (an issue is recorded).
func shippedCatalog(file: String = #filePath) -> ComponentCatalog? {
    // Tests/LumenEditTests/<file> -> package root is three folders up.
    let package = URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let url = package.appendingPathComponent("Sources/LumenEdit/Resources/components.v1.json")
    guard let data = try? Data(contentsOf: url) else {
        Issue.record("components.v1.json is not generated yet")
        return nil
    }
    do {
        return try ComponentCatalog.decode(data)
    } catch {
        Issue.record("components.v1.json does not decode: \(error)")
        return nil
    }
}
