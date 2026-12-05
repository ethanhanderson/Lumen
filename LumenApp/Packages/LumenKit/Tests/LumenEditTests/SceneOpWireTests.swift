import Foundation
import LumenComponents
import LumenEdit
import Testing

/// One operation of each case, and the variants of the optional parts: nil `index`, `asFilter`, nil `track`, nil `audio`.
let wireOps: [SceneOp] = [
    .setProps(node: "title", props: ["size": .number(64), "text": .string("Hi"), "nested": .object(["a": .array([.bool(true), .null])])]),
    .removeProps(node: "title", names: ["size", "text"]),
    .addNode(parent: "card", index: 0, node: extraNode, asFilter: false),
    .addNode(parent: "card", index: nil, node: extraNode, asFilter: false),
    .addNode(parent: "title", index: 1, node: SceneNode(type: "Blur", id: "blur2"), asFilter: true),
    .removeNode(node: "card"),
    .moveNode(node: "label", parent: "root", index: 0),
    .moveNode(node: "label", parent: "root", index: nil),
    .renameNode(node: "title", to: "headline"),
    .setTrack(target: "title.opacity", track: TimelineTrack(target: "title.opacity", keys: [TimelineKey(t: 0, v: 0, ease: .smooth), TimelineKey(t: 1, v: 1)])),
    .setTrack(target: "title.opacity", track: nil),
    .setMarkers([TimelineMarker(name: "in", t: 0), TimelineMarker(name: "out", t: 3.5)]),
    .setMarkers([]),
    .setCanvas(CanvasSettings(width: 1080, height: 1920, fps: 60, durationSeconds: 5, background: "#000000")),
    .setMeta(SceneMeta(name: "Renamed", kind: .timed)),
    .setExport(ExportBlock(still: ExportToggle(hide: ["bg"]), video: ExportToggle(enabled: true))),
    .setAudio(SceneAudio(file: "a.wav", start: 1, end: 2)),
    .setAudio(nil),
    .setAssets(SceneAssets(photos: ["p": "p.png"], fonts: ["f": "f.ttf"], folder: "welcome")),
    .setAssets(SceneAssets())
]

private func json(_ text: String) throws -> NSDictionary {
    let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
    return try #require(object as? NSDictionary)
}

private func decodeMessage(_ text: String) -> String? {
    do {
        _ = try JSONDecoder().decode(SceneOp.self, from: Data(text.utf8))
        return nil
    } catch {
        return "\(error)"
    }
}

@Suite("SceneOp wire form")
struct SceneOpWireTests {
    @Test("encode then decode gives the same operation", arguments: wireOps)
    func roundTrip(_ op: SceneOp) throws {
        let data = try JSONEncoder().encode(op)
        #expect(try JSONDecoder().decode(SceneOp.self, from: data) == op)
    }

    @Test func everyCaseIsInTheTable() {
        // 13 cases of SceneOp: the table has at least one operation for each op name.
        let names = Set(wireOps.compactMap { op in
            (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(op)) as? [String: Any])?["op"] as? String
        })
        #expect(names.count == 13)
    }

    @Test func setPropsWireForm() throws {
        let data = try JSONEncoder().encode(SceneOp.setProps(node: "a", props: ["opacity": .number(0.5)]))
        let actual = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        #expect(actual == (try json(#"{"op":"setProps","node":"a","props":{"opacity":0.5}}"#)))
    }

    @Test func setAssetsWireForm() throws {
        let op = SceneOp.setAssets(SceneAssets(photos: ["p": "p.png"], folder: "welcome"))
        let actual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(op)) as? NSDictionary
        #expect(actual == (try json(#"{"op":"setAssets","assets":{"photos":{"p":"p.png"},"fonts":{},"sdf":{},"folder":"welcome"}}"#)))
        let decoded = try JSONDecoder().decode(SceneOp.self, from: Data(#"{"op":"setAssets","assets":{"folder":"welcome"}}"#.utf8))
        #expect(decoded == .setAssets(SceneAssets(folder: "welcome")))
    }

    @Test func moveNodeWireForm() throws {
        let withIndex = try JSONEncoder().encode(SceneOp.moveNode(node: "a", parent: "root", index: 2))
        #expect(try JSONSerialization.jsonObject(with: withIndex) as? NSDictionary == (try json(#"{"op":"moveNode","node":"a","parent":"root","index":2}"#)))
        let withoutIndex = try JSONEncoder().encode(SceneOp.moveNode(node: "a", parent: "root", index: nil))
        #expect(try JSONSerialization.jsonObject(with: withoutIndex) as? NSDictionary == (try json(#"{"op":"moveNode","node":"a","parent":"root"}"#)))
    }

    @Test func optionalKeysCanBeLeftOutOrNull() throws {
        let add = try JSONDecoder().decode(SceneOp.self, from: Data(#"{"op":"addNode","parent":"card","node":{"type":"Group","id":"g"}}"#.utf8))
        #expect(add == .addNode(parent: "card", index: nil, node: SceneNode(type: "Group", id: "g"), asFilter: false))
        let audio = try JSONDecoder().decode(SceneOp.self, from: Data(#"{"op":"setAudio","audio":null}"#.utf8))
        #expect(audio == .setAudio(nil))
        let track = try JSONDecoder().decode(SceneOp.self, from: Data(#"{"op":"setTrack","target":"a.opacity"}"#.utf8))
        #expect(track == .setTrack(target: "a.opacity", track: nil))
    }

    @Test func unknownOpNameThrowsAndListsTheValidNames() {
        let message = decodeMessage(#"{"op":"explode","node":"a"}"#)
        #expect(message?.contains("explode") == true)
        #expect(message?.contains("setAudio") == true)
        #expect(message?.contains("renameNode") == true)
    }

    @Test func unknownKeyThrows() {
        #expect(decodeMessage(#"{"op":"removeNode","node":"a","extra":1}"#) != nil)
        // `asFilter` belongs to addNode only.
        #expect(decodeMessage(#"{"op":"moveNode","node":"a","parent":"root","asFilter":true}"#) != nil)
    }

    @Test func missingRequiredKeyThrows() {
        #expect(decodeMessage(#"{"op":"renameNode","node":"a"}"#) != nil)
        #expect(decodeMessage(#"{"op":"setProps","props":{}}"#) != nil)
        #expect(decodeMessage(#"{"node":"a"}"#) != nil)
    }

    @Test func canonicalFormKeepsFallbackDriversAudioAndSubtitles() throws {
        var document = Fixture.document()
        document.root.children[1].fallback = true
        document.root.children[1].drivers = [.object(["target": .string("opacity"), "gain": .number(0.5)]), .null]
        document.audio = SceneAudio(file: "a.wav", start: 1, end: 2.5)
        document.subtitles = SceneSubtitles(file: "talk.srt")
        document.assets = SceneAssets(photos: ["p": "p.png"], fonts: ["f": "f.ttf"], sdf: [:])
        let decoded = try SceneCanonical.decode(SceneCanonical.data(document))
        #expect(decoded == document)
        #expect(decoded.root.children[1].fallback == true)
        #expect(decoded.subtitles?.file == "talk.srt")
    }
}
