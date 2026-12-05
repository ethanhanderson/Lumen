import Foundation
import LumenComponents
import LumenEdit
import Testing

/// One operation with a check of what its doc comment promises.
struct OpCase: Sendable, CustomTestStringConvertible {
    let name: String
    let op: SceneOp
    let check: @Sendable (SceneDocument) -> Bool
    var testDescription: String { name }
}

let extraNode = SceneNode(type: "Text", id: "extra", props: ["text": .string("X")])

let opCases: [OpCase] = [
    OpCase(name: "setProps sets the prop", op: .setProps(node: "title", props: ["size": .number(64)])) {
        findNode("title", in: $0)?.props["size"] == .number(64)
    },
    OpCase(name: "removeProps removes the prop", op: .removeProps(node: "title", names: ["size"])) {
        let props = findNode("title", in: $0)?.props
        return props != nil && props?["size"] == nil && props?["text"] == .string("Hello")
    },
    OpCase(name: "addNode at index 0", op: .addNode(parent: "card", index: 0, node: extraNode, asFilter: false)) {
        findNode("card", in: $0)?.children.map(\.id) == ["extra", "label", "sub"]
    },
    OpCase(name: "addNode with nil index goes last", op: .addNode(parent: "card", index: nil, node: extraNode, asFilter: false)) {
        findNode("card", in: $0)?.children.map(\.id) == ["label", "sub", "extra"]
    },
    OpCase(name: "addNode asFilter adds a filter, not a child", op: .addNode(parent: "title", index: nil, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true)) {
        let title = findNode("title", in: $0)
        return title?.filters?.last?.id == "blur2" && title?.children.isEmpty == true
    },
    OpCase(name: "removeNode removes the subtree", op: .removeNode(node: "card")) {
        findNode("card", in: $0) == nil && findNode("label", in: $0) == nil && findNode("sub", in: $0) == nil
    },
    OpCase(name: "moveNode to root index 0", op: .moveNode(node: "label", parent: "root", index: 0)) {
        $0.root.children.map(\.id) == ["label", "bg", "title", "card"] && findNode("card", in: $0)?.children.map(\.id) == ["sub"]
    },
    OpCase(name: "renameNode changes the id", op: .renameNode(node: "title", to: "headline")) {
        findNode("headline", in: $0) != nil && findNode("title", in: $0) == nil
    },
    OpCase(name: "setTrack sets a track", op: .setTrack(target: "bg.opacity", track: TimelineTrack(target: "bg.opacity", keys: [TimelineKey(t: 0, v: 1)]))) {
        trackTargets($0).contains("bg.opacity")
    },
    OpCase(name: "setTrack nil removes the track", op: .setTrack(target: "title.opacity", track: nil)) {
        !trackTargets($0).contains("title.opacity") && trackTargets($0).contains("card.transform.offsetX")
    },
    OpCase(name: "setMarkers replaces markers", op: .setMarkers([TimelineMarker(name: "out", t: 3)])) {
        $0.timeline?.markers == [TimelineMarker(name: "out", t: 3)]
    },
    OpCase(name: "setCanvas", op: .setCanvas(CanvasSettings(width: 1080, height: 1920, durationSeconds: 4))) {
        $0.canvas.width == 1080 && $0.canvas.height == 1920
    },
    OpCase(name: "setMeta", op: .setMeta(SceneMeta(name: "Renamed", kind: .timed))) {
        $0.meta?.name == "Renamed"
    },
    OpCase(name: "setExport", op: .setExport(ExportBlock(video: ExportToggle(enabled: true)))) {
        $0.export.video?.enabled == true && $0.export.still == nil
    },
    OpCase(name: "setAudio", op: .setAudio(SceneAudio(file: "a.wav"))) {
        $0.audio?.file == "a.wav"
    },
    OpCase(name: "setAudio nil clears audio", op: .setAudio(nil)) {
        $0.audio == nil
    },
    OpCase(name: "setAssets", op: .setAssets(SceneAssets(photos: ["p": "p.png"], folder: "other"))) {
        $0.assets.photos == ["p": "p.png"] && $0.assets.folder == "other"
    }
]

@Suite("SceneEditor")
struct SceneEditorTests {
    @Test("each SceneOp applies as its doc comment says", arguments: opCases)
    func opApplies(_ item: OpCase) throws {
        let outcome = try applyOps([item.op])
        #expect(item.check(outcome.document))
    }

    @Test func setPropsKeepsUnnamedProps() throws {
        let outcome = try applyOps([.setProps(node: "title", props: ["size": .number(64)])])
        let props = findNode("title", in: outcome.document)?.props
        #expect(props?["text"] == .string("Hello"))
        #expect(props?["size"] == .number(64))
    }

    @Test func removeNodeAlsoRemovesTracksAndHideEntries() throws {
        let outcome = try applyOps([.removeNode(node: "card"), .removeNode(node: "bg")])
        #expect(!allNodeIDs(outcome.document).contains("label"))
        #expect(!trackTargets(outcome.document).contains { $0.hasPrefix("card.") })
        #expect(trackTargets(outcome.document).contains("title.opacity"))
        let hidden: [String] = outcome.document.export.still?.hide ?? []
        #expect(!hidden.contains("bg"))
    }

    @Test func renameNodeRewritesTrackTargetsAndHideEntries() throws {
        let outcome = try applyOps([.renameNode(node: "title", to: "headline"), .renameNode(node: "bg", to: "backdrop")])
        #expect(trackTargets(outcome.document).contains("headline.opacity"))
        #expect(!trackTargets(outcome.document).contains("title.opacity"))
        #expect(outcome.document.export.still?.hide == ["backdrop"])
        #expect(outcome.changedNodes.contains("headline"))
    }

    @Test func moveNodeIntoItsOwnSubtreeThrowsOperation() {
        let error = editFailure([.moveNode(node: "card", parent: "label", index: nil)])
        guard case .operation(let index, _)? = error else {
            Issue.record("expected .operation, got \(String(describing: error))")
            return
        }
        #expect(index == 0)
    }

    @Test func unknownNodeThrowsOperationWithTheRightIndex() {
        let error = editFailure([
            .setProps(node: "title", props: ["size": .number(40)]),
            .setProps(node: "ghost", props: ["size": .number(40)])
        ])
        guard case .operation(let index, _)? = error else {
            Issue.record("expected .operation, got \(String(describing: error))")
            return
        }
        #expect(index == 1)
    }

    @Test("I-APP-EDIT-1: a stale expectedDigest throws .conflict and changes nothing")
    func staleDigestThrowsConflict() throws {
        let document = Fixture.document()
        let stale = SceneDigest(value: "0000000000000000")
        let error = editFailure([.setMeta(SceneMeta(name: "X", kind: .timed))], on: document, expectedDigest: stale)
        #expect(error == .conflict(expected: stale, actual: SceneDigest.of(document)))
        #expect(document == Fixture.document())
        // The matching digest applies.
        let outcome = try applyOps([.setMeta(SceneMeta(name: "X", kind: .timed))], to: document, expectedDigest: SceneDigest.of(document))
        #expect(outcome.document.meta?.name == "X")
    }

    @Test func tooManyOpsThrows() throws {
        let noop = SceneOp.setMarkers([TimelineMarker(name: "in", t: 0)])
        let error = editFailure(Array(repeating: noop, count: SceneEdit.maxOps + 1))
        #expect(error == .tooManyOps(count: SceneEdit.maxOps + 1, limit: SceneEdit.maxOps))
        // The limit itself is allowed.
        _ = try applyOps(Array(repeating: noop, count: SceneEdit.maxOps))
    }

    @Test("I-APP-EDIT-3: a batch whose 3rd op fails changes nothing")
    func failingBatchIsAllOrNothing() throws {
        let document = Fixture.document()
        let first = SceneOp.setProps(node: "title", props: ["size": .number(64)])
        let second = SceneOp.setProps(node: "bg", props: ["color": .string("#ffffff")])
        let error = editFailure([first, second, .removeNode(node: "ghost")], on: document)
        guard case .operation(let index, _)? = error else {
            Issue.record("expected .operation, got \(String(describing: error))")
            return
        }
        #expect(index == 2)
        #expect(document == Fixture.document())
        let outcome = try applyOps([first, second], to: document)
        #expect(findNode("title", in: outcome.document)?.props["size"] == .number(64))
        #expect(findNode("bg", in: outcome.document)?.props["color"] == .string("#ffffff"))
    }

    @Test func oneUnknownPropThrowsOperationWithUnknownProp() {
        let error = editFailure([.setProps(node: "title", props: ["bogus": .number(1)])])
        guard case .operation(let index, let issue)? = error else {
            Issue.record("expected .operation, got \(String(describing: error))")
            return
        }
        #expect(index == 0)
        #expect(issue.code == .unknownProp)
    }

    @Test func setExportThatHidesAnUnknownIDThrowsInvalid() {
        let error = editFailure([.setExport(ExportBlock(still: ExportToggle(hide: ["ghost"])))])
        guard case .invalid(let issues)? = error else {
            Issue.record("expected .invalid, got \(String(describing: error))")
            return
        }
        #expect(issues.contains { $0.code == .unknownHideID })
    }

    @Test("normal form: empty markers, empty timeline and empty filters are stored as nil")
    func emptyContainersAreStoredAsNil() throws {
        let markers = try applyOps([.setMarkers([])])
        #expect(markers.document.timeline?.markers == nil)
        let noTimeline = try applyOps([
            .setMarkers([]),
            .setTrack(target: "title.opacity", track: nil),
            .setTrack(target: "card.transform.offsetX", track: nil)
        ])
        #expect(noTimeline.document.timeline == nil)
        let noFilters = try applyOps([.removeNode(node: "blur")])
        #expect(findNode("title", in: noFilters.document)?.filters == nil)
    }

    @Test("normal form: an input that is not in normal form is normalized first")
    func inputIsNormalizedFirst() throws {
        var input = Fixture.document()
        input.timeline?.markers = []
        input.root.children[2].filters = []
        let outcome = try SceneEditor.apply(SceneEdit(label: "noop", expectedDigest: nil, ops: []), to: input, catalog: Fixture.catalog)
        #expect(outcome.document.timeline?.markers == nil)
        #expect(outcome.document.root.children[2].filters == nil)
    }

    @Test func setTrackAddsNewTargetAtTheEndAndReplacesAnExistingOneInPlace() throws {
        let added = try applyOps([.setTrack(target: "bg.opacity", track: TimelineTrack(target: "bg.opacity", keys: [TimelineKey(t: 0, v: 1)]))])
        #expect(trackTargets(added.document) == ["title.opacity", "card.transform.offsetX", "bg.opacity"])
        let replaced = try applyOps([.setTrack(target: "title.opacity", track: TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 1)]))])
        #expect(trackTargets(replaced.document) == ["title.opacity", "card.transform.offsetX"])
        #expect(replaced.document.timeline?.tracks.first?.keys == [TimelineKey(t: 0, v: 1)])
    }

    @Test func moveNodeMovesChildrenOnlyAndIndexCountsAfterRemoval() throws {
        let error = editFailure([.moveNode(node: "blur", parent: "card", index: nil)])
        guard case .operation(let index, let issue)? = error else {
            Issue.record("expected .operation for a filter node, got \(String(describing: error))")
            return
        }
        #expect(index == 0)
        #expect(issue.code == .invalidMove)
        // `card` has [label, sub]. Moving `label` inside `card` with index 1 (after removal, [sub]) puts it last.
        let outcome = try applyOps([.moveNode(node: "label", parent: "card", index: 1)])
        #expect(findNode("card", in: outcome.document)?.children.map(\.id) == ["sub", "label"])
        // After removal `card` has one child, so index 2 is out of range.
        guard case .operation(_, let range)? = editFailure([.moveNode(node: "label", parent: "card", index: 2)]) else {
            Issue.record("expected .operation for index 2")
            return
        }
        #expect(range.code == .invalidIndex)
    }

    @Test func addNodeAsFilterAppendsByDefaultAndHonoursAnIndex() throws {
        let appended = try applyOps([.addNode(parent: "title", index: nil, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true)])
        #expect(findNode("title", in: appended.document)?.filters?.map(\.id) == ["blur", "blur2"])
        let first = try applyOps([.addNode(parent: "title", index: 0, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true)])
        #expect(findNode("title", in: first.document)?.filters?.map(\.id) == ["blur2", "blur"])
    }

    @Test("I-APP-EDIT-2: applying inverse restores the document", arguments: inverseCases)
    func inverseRestoresDocument(_ item: InverseCase) throws {
        let input = Fixture.document()
        let outcome = try applyOps(item.ops, to: input)
        let restored = try applyOps(outcome.inverse, to: outcome.document)
        #expect(restored.document == input)
    }

    @Test("impact is the largest of the ops", arguments: impactCases)
    func impactIsTheLargest(_ item: ImpactCase) throws {
        let outcome = try applyOps(item.ops)
        #expect(outcome.impact == item.impact)
    }

    @Test func emptyEditReturnsInputWithNoImpact() throws {
        let input = Fixture.document()
        let outcome = try applyOps([], to: input)
        #expect(outcome.document == input)
        #expect(outcome.impact == .none)
    }

    @Test func outcomeDigestIsTheDigestOfTheResult() throws {
        let outcome = try applyOps([.setProps(node: "title", props: ["size": .number(64)])])
        #expect(outcome.digest == SceneDigest.of(outcome.document))
        #expect(outcome.digest != SceneDigest.of(Fixture.document()))
    }
}

struct InverseCase: Sendable, CustomTestStringConvertible {
    let name: String
    let ops: [SceneOp]
    var testDescription: String { name }
}

let inverseCases: [InverseCase] = [
    InverseCase(name: "setProps", ops: [.setProps(node: "title", props: ["size": .number(64), "opacity": .number(0.5)])]),
    InverseCase(name: "removeProps", ops: [.removeProps(node: "title", names: ["size", "text"])]),
    InverseCase(name: "addNode child", ops: [.addNode(parent: "card", index: 1, node: extraNode, asFilter: false)]),
    InverseCase(name: "addNode filter", ops: [.addNode(parent: "title", index: nil, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true)]),
    InverseCase(name: "removeNode with track and hide", ops: [.removeNode(node: "bg"), .removeNode(node: "card")]),
    InverseCase(name: "moveNode", ops: [.moveNode(node: "label", parent: "root", index: 0)]),
    InverseCase(name: "renameNode", ops: [.renameNode(node: "title", to: "headline"), .renameNode(node: "bg", to: "backdrop")]),
    InverseCase(name: "setTrack remove", ops: [.setTrack(target: "title.opacity", track: nil)]),
    InverseCase(name: "setMarkers", ops: [.setMarkers([])]),
    InverseCase(name: "setCanvas", ops: [.setCanvas(CanvasSettings(width: 100, height: 100))]),
    InverseCase(name: "setExport and setAudio", ops: [.setExport(ExportBlock()), .setAudio(SceneAudio(file: "a.wav"))]),
    InverseCase(name: "setAssets", ops: [.setAssets(SceneAssets(photos: ["p": "p.png"], folder: "other"))]),
    InverseCase(name: "addNode filter at index 0", ops: [.addNode(parent: "title", index: 0, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true)]),
    InverseCase(name: "removeNode a filter", ops: [.removeNode(node: "blur")]),
    InverseCase(name: "moveNode inside the same parent", ops: [.moveNode(node: "label", parent: "card", index: 1)]),
    InverseCase(name: "renameNode with a nested-field track and an export.hide entry", ops: [.renameNode(node: "card", to: "panel"), .renameNode(node: "bg", to: "backdrop")]),
    InverseCase(name: "setTrack replaces a track", ops: [.setTrack(target: "title.opacity", track: TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 1)]))]),
    InverseCase(name: "removeProps of an absent prop", ops: [.removeProps(node: "title", names: ["opacity"])]),
    InverseCase(name: "two ops on one node in one batch", ops: [
        .setProps(node: "title", props: ["size": .number(64), "opacity": .number(0.5)]),
        .removeProps(node: "title", names: ["size", "opacity", "text"])
    ]),
    InverseCase(name: "mixed batch", ops: [
        .addNode(parent: "root", index: 0, node: extraNode, asFilter: false),
        .setProps(node: "extra", props: ["size": .number(10)]),
        .moveNode(node: "extra", parent: "card", index: nil),
        .renameNode(node: "extra", to: "moved")
    ])
]

struct ImpactCase: Sendable, CustomTestStringConvertible {
    let name: String
    let ops: [SceneOp]
    let impact: EditImpact
    var testDescription: String { name }
}

let impactCases: [ImpactCase] = [
    ImpactCase(name: "props only", ops: [.setProps(node: "title", props: ["size": .number(64)])], impact: .props),
    ImpactCase(name: "track", ops: [.setTrack(target: "title.opacity", track: nil)], impact: .timeline),
    ImpactCase(name: "markers", ops: [.setMarkers([])], impact: .timeline),
    ImpactCase(name: "props then track", ops: [.setProps(node: "title", props: ["size": .number(64)]), .setMarkers([])], impact: .timeline),
    ImpactCase(name: "remove node", ops: [.removeNode(node: "label")], impact: .structure),
    ImpactCase(name: "canvas", ops: [.setCanvas(CanvasSettings(width: 100, height: 100))], impact: .structure),
    ImpactCase(name: "structure then props", ops: [.renameNode(node: "title", to: "headline"), .setProps(node: "headline", props: ["size": .number(9)])], impact: .structure)
]

@Suite("SceneEditor edge cases")
struct SceneEditorEdgeTests {
    @Test("I-APP-EDIT-2: setMarkers on a scene with no timeline restores the nil timeline")
    func setMarkersWithoutTimeline() throws {
        var input = Fixture.document()
        input.timeline = nil
        let outcome = try applyOps([.setMarkers([TimelineMarker(name: "in", t: 1)])], to: input)
        #expect(outcome.document.timeline?.markers == [TimelineMarker(name: "in", t: 1)])
        #expect(try applyOps(outcome.inverse, to: outcome.document).document == input)
    }

    @Test("I-APP-EDIT-2: removing the last track restores the timeline")
    func removingTheLastTrack() throws {
        var input = Fixture.document()
        input.timeline = SceneTimeline(tracks: [TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 0)])])
        let outcome = try applyOps([.setTrack(target: "title.opacity", track: nil)], to: input)
        #expect(outcome.document.timeline == nil)
        #expect(try applyOps(outcome.inverse, to: outcome.document).document == input)
    }

    @Test func removeAbsentPropChangesNothingAndHasNoInverse() throws {
        let input = Fixture.document()
        let outcome = try applyOps([.removeProps(node: "title", names: ["opacity"])], to: input)
        #expect(outcome.document == input)
        #expect(outcome.inverse.isEmpty)
    }

    @Test func renameThenUseOfTheOldIDThrowsUnknownNodeAtThatIndex() {
        let error = editFailure([
            .renameNode(node: "title", to: "headline"),
            .setProps(node: "title", props: ["size": .number(40)])
        ])
        guard case .operation(let index, let issue)? = error else {
            Issue.record("expected .operation, got \(String(describing: error))")
            return
        }
        #expect(index == 1)
        #expect(issue.code == .unknownNode)
    }

    @Test("a number of 2^63 in setProps does not trap and survives the canonical form")
    func hugeNumberDoesNotTrap() throws {
        let huge = JSONValue.number(9223372036854775808)
        let outcome = try applyOps([.setProps(node: "title", props: ["size": huge])])
        #expect(findNode("title", in: outcome.document)?.props["size"] == huge)
        #expect(outcome.digest == SceneDigest.of(outcome.document))
        #expect(try SceneCanonical.decode(SceneCanonical.data(outcome.document)) == outcome.document)
    }

    @Test func nonFiniteNumberInSetPropsThrowsInvalid() {
        let error = editFailure([.setProps(node: "title", props: ["size": .number(.nan)])])
        guard case .invalid(let issues)? = error else {
            Issue.record("expected .invalid, got \(String(describing: error))")
            return
        }
        #expect(issues.map(\.code) == [.nonFiniteNumber])
    }

    @Test func aDocumentThatCannotEncodeHasTheFixedDigest() {
        var document = Fixture.document()
        document.root.children[1].props["size"] = .number(.infinity)
        #expect(SceneDigest.of(document).value == "0000000000000000")
    }

    @Test func wrongPropTypeMessageNamesTheKindsAndTheColorForm() {
        guard case .operation(_, let issue)? = editFailure([.setProps(node: "bg", props: ["color": .string("red")])]) else {
            Issue.record("expected .operation")
            return
        }
        #expect(issue.code == .wrongPropType)
        #expect(issue.message.contains("#rrggbb"))
    }

    @Test func aColorTakesSixOrEightHexDigits() {
        #expect(PropType.color.accepts(.string("#112233")))
        #expect(PropType.color.accepts(.string("#11223344")))
        #expect(!PropType.color.accepts(.string("#123")))
        #expect(!PropType.color.accepts(.string("112233")))
        #expect(!PropType.color.accepts(.string("#11223g")))
        #expect(!PropType.color.accepts(.number(1)))
        #expect(!PropSpec(name: "x", types: []).accepts(.number(1)))
        #expect(PropSpec(name: "x", types: [.number, .string]).accepts(.string("a")))
    }

    @Test func shippedCatalogDecodesAndHasGroupAndText() throws {
        let catalog = try ComponentCatalog.shipped()
        #expect(catalog.component("Group") != nil)
        #expect(catalog.component("Text") != nil)
    }
}
