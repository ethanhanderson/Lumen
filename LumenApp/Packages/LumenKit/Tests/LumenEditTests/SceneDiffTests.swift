import Foundation
import LumenComponents
import LumenEdit
import Testing

private func apply(_ ops: [SceneOp], to document: SceneDocument) throws -> SceneDocument {
    try applyOps(ops, to: document).document
}

/// `document` with its tracks in the order of their targets: the order that `SceneDiff` does not promise.
private func tracksSorted(_ document: SceneDocument) -> SceneDocument {
    var copy = document
    copy.timeline?.tracks.sort { $0.target < $1.target }
    return copy
}

/// The operations of the diff, applied to `old`, give `new` (up to track order).
private func expectReaches(_ old: SceneDocument, _ new: SceneDocument, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let ops = try #require(SceneDiff.ops(from: old, to: new), sourceLocation: sourceLocation)
    let result = try apply(ops, to: old)
    #expect(tracksSorted(result) == tracksSorted(new), sourceLocation: sourceLocation)
}

private func track(_ target: String, _ value: Double) -> TimelineTrack {
    TimelineTrack(target: target, keys: [TimelineKey(t: 0, v: value), TimelineKey(t: 2, v: value + 1)])
}

@Suite("SceneDiff")
struct SceneDiffTests {
    @Test func equalDocumentsGiveNoOperation() {
        #expect(SceneDiff.ops(from: Fixture.document(), to: Fixture.document()) == [])
    }

    @Test func propChangesGiveOneSetPropsAndOneRemovePropsPerNode() throws {
        let old = Fixture.document()
        var new = old
        new.root.children[1].props["size"] = .number(64)
        new.root.children[1].props["text"] = nil
        new.root.children[1].props["opacity"] = .number(0.5)
        new.root.children[2].children[0].props["text"] = .string("Other")
        let ops = try #require(SceneDiff.ops(from: old, to: new))
        #expect(ops == [
            .setProps(node: "title", props: ["size": .number(64), "opacity": .number(0.5)]),
            .removeProps(node: "title", names: ["text"]),
            .setProps(node: "label", props: ["text": .string("Other")])
        ])
        try expectReaches(old, new)
    }

    @Test func trackChangesAreOldOrderThenNewTargets() throws {
        let old = Fixture.document()
        var new = old
        new.timeline?.tracks = [track("bg.opacity", 5), track("title.opacity", 7)]
        let ops = try #require(SceneDiff.ops(from: old, to: new))
        #expect(ops == [
            .setTrack(target: "title.opacity", track: track("title.opacity", 7)),
            .setTrack(target: "card.transform.offsetX", track: nil),
            .setTrack(target: "bg.opacity", track: track("bg.opacity", 5))
        ])
        try expectReaches(old, new)
    }

    @Test func aChangeOfTrackOrderAloneGivesNoOperation() {
        let old = Fixture.document()
        var new = old
        new.timeline?.tracks.reverse()
        #expect(SceneDiff.ops(from: old, to: new) == [])
    }

    @Test func anAssetsChangeGivesSetAssets() throws {
        let old = Fixture.document()
        var new = old
        new.assets = SceneAssets(photos: ["p": "p.png"], folder: "other")
        #expect(SceneDiff.ops(from: old, to: new) == [.setAssets(new.assets)])
        try expectReaches(old, new)
    }

    @Test func markersCanvasMetaExportAndAudioEachGiveOneOperationInOrder() throws {
        let old = Fixture.document()
        var new = old
        new.timeline?.markers = nil
        new.canvas.width = 1080
        new.meta = SceneMeta(name: "Other", kind: .timed)
        new.export = ExportBlock(video: ExportToggle(enabled: true))
        new.audio = SceneAudio(file: "a.wav")
        let ops = try #require(SceneDiff.ops(from: old, to: new))
        #expect(ops == [.setMarkers([]), .setCanvas(new.canvas), .setMeta(new.meta ?? SceneMeta()), .setExport(new.export), .setAudio(new.audio)])
        try expectReaches(old, new)
    }

    @Test func aCombinedChangeReachesTheNewDocument() throws {
        let old = Fixture.document()
        var new = old
        new.root.children[0].props["color"] = .string("#445566")
        new.timeline?.tracks[0] = track("title.opacity", 3)
        new.timeline?.tracks.append(track("sub.opacity", 1))
        new.timeline?.markers = [TimelineMarker(name: "out", t: 3)]
        new.audio = SceneAudio(file: "b.wav", start: 1, end: 2)
        try expectReaches(old, new)
        let ops = SceneDiff.ops(from: old, to: new) ?? []
        #expect(ops.count == 5)
    }

    @Test("a change of shape, or of a part that no operation covers, gives nil")
    func shapeChangeGivesNil() {
        let old = Fixture.document()
        var added = old
        added.root.children.append(SceneNode(type: "Group", id: "extra"))
        var removedFilter = old
        removedFilter.root.children[1].filters = nil
        var renamed = old
        renamed.root.children[0].id = "backdrop"
        renamed.export.still?.hide = ["backdrop"]
        var retyped = old
        retyped.root.children[2].children[0].type = "Group"
        var moved = old
        moved.root.children[2].children = moved.root.children[2].children.reversed()
        var fallback = old
        fallback.root.children[0].fallback = true
        var subtitles = old
        subtitles.subtitles = SceneSubtitles(file: "talk.srt")
                for changed in [added, removedFilter, renamed, retyped, moved, fallback, subtitles] {
            #expect(SceneDiff.ops(from: old, to: changed) == nil)
        }
    }

    @Test("for each edit that SceneEditor applies, the diff of before and after reaches after", arguments: diffEdits)
    func diffOfAnEditReachesTheResult(_ item: InverseCase) throws {
        let before = Fixture.document()
        let after = try applyOps(item.ops, to: before).document
        try expectReaches(before, after)
    }
}

/// Edits that keep the shape of the node trees: the edits that the app UI makes.
let diffEdits: [InverseCase] = [
    InverseCase(name: "setProps", ops: [.setProps(node: "title", props: ["size": .number(64), "opacity": .number(0.5)])]),
    InverseCase(name: "removeProps", ops: [.removeProps(node: "title", names: ["size", "text"])]),
    InverseCase(name: "setTrack add", ops: [.setTrack(target: "bg.opacity", track: track("bg.opacity", 1))]),
    InverseCase(name: "setTrack replace", ops: [.setTrack(target: "title.opacity", track: track("title.opacity", 9))]),
    InverseCase(name: "setTrack remove", ops: [.setTrack(target: "card.transform.offsetX", track: nil)]),
    InverseCase(name: "setMarkers", ops: [.setMarkers([TimelineMarker(name: "out", t: 3)])]),
    InverseCase(name: "setCanvas", ops: [.setCanvas(CanvasSettings(width: 100, height: 100))]),
    InverseCase(name: "setMeta", ops: [.setMeta(SceneMeta(name: "Other", kind: .timed))]),
    InverseCase(name: "setExport", ops: [.setExport(ExportBlock(video: ExportToggle(enabled: true)))]),
    InverseCase(name: "setAudio", ops: [.setAudio(SceneAudio(file: "a.wav"))]),
    InverseCase(name: "setAssets", ops: [.setAssets(SceneAssets(photos: ["p": "p.png"], folder: "other"))]),
    InverseCase(name: "mixed", ops: [
        .setProps(node: "sub", props: ["size": .number(10)]),
        .setTrack(target: "title.opacity", track: nil),
        .setTrack(target: "sub.opacity", track: track("sub.opacity", 0)),
        .setMarkers([]),
        .setAudio(SceneAudio(file: "a.wav"))
    ])
]
