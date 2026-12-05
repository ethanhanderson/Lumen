import Foundation
import LumenComponents

/// A JSON key that is any string.
struct WireKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// The flat wire form of `SceneOp`: `{"op": "<case name>", ...}`.
enum SceneOpWire {
    private static let opKey = WireKey("op")

    /// The keys that each `op` accepts, besides `op` itself.
    private static let keys: [String: Set<String>] = [
        "setProps": ["node", "props"],
        "removeProps": ["node", "names"],
        "addNode": ["parent", "index", "node", "asFilter"],
        "removeNode": ["node"],
        "moveNode": ["node", "parent", "index"],
        "renameNode": ["node", "to"],
        "setTrack": ["target", "track"],
        "setMarkers": ["markers"],
        "setCanvas": ["canvas"],
        "setMeta": ["meta"],
        "setExport": ["export"],
        "setAudio": ["audio"],
        "setAssets": ["assets"]
    ]

    // MARK: Decode

    static func decode(_ decoder: Decoder) throws -> SceneOp {
        let container = try decoder.container(keyedBy: WireKey.self)
        let name = try container.decode(String.self, forKey: opKey)
        guard let allowed = keys[name] else { throw unknownOp(name, container) }
        for key in container.allKeys where key.stringValue != "op" && !allowed.contains(key.stringValue) {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Key \"\(key.stringValue)\" is not allowed for op \"\(name)\".")
        }
        if let op = try decodeNodeOp(name, container) { return op }
        return try decodeDocumentOp(name, container)
    }

    /// The valid op names, in the order of `SceneOp`.
    private static let names = ["setProps", "removeProps", "addNode", "removeNode", "moveNode", "renameNode",
                                "setTrack", "setMarkers", "setCanvas", "setMeta", "setExport", "setAudio", "setAssets"]

    private static func unknownOp(_ name: String, _ container: KeyedDecodingContainer<WireKey>) -> DecodingError {
        DecodingError.dataCorruptedError(
            forKey: opKey, in: container,
            debugDescription: "Unknown op \"\(name)\". The valid ops are \(names.joined(separator: ", ")).")
    }

    private static func decodeNodeOp(_ name: String, _ c: KeyedDecodingContainer<WireKey>) throws -> SceneOp? {
        switch name {
        case "setProps":
            return .setProps(node: try c.decode(String.self, forKey: WireKey("node")), props: try c.decode([String: JSONValue].self, forKey: WireKey("props")))
        case "removeProps":
            return .removeProps(node: try c.decode(String.self, forKey: WireKey("node")), names: try c.decode([String].self, forKey: WireKey("names")))
        case "addNode":
            return .addNode(
                parent: try c.decode(String.self, forKey: WireKey("parent")),
                index: try c.decodeIfPresent(Int.self, forKey: WireKey("index")),
                node: try c.decode(SceneNode.self, forKey: WireKey("node")),
                asFilter: try c.decodeIfPresent(Bool.self, forKey: WireKey("asFilter")) ?? false)
        case "removeNode":
            return .removeNode(node: try c.decode(String.self, forKey: WireKey("node")))
        case "moveNode":
            return .moveNode(
                node: try c.decode(String.self, forKey: WireKey("node")),
                parent: try c.decode(String.self, forKey: WireKey("parent")),
                index: try c.decodeIfPresent(Int.self, forKey: WireKey("index")))
        case "renameNode":
            return .renameNode(node: try c.decode(String.self, forKey: WireKey("node")), to: try c.decode(String.self, forKey: WireKey("to")))
        default:
            return nil
        }
    }

    private static func decodeDocumentOp(_ name: String, _ c: KeyedDecodingContainer<WireKey>) throws -> SceneOp {
        switch name {
        case "setTrack":
            return .setTrack(target: try c.decode(String.self, forKey: WireKey("target")), track: try c.decodeIfPresent(TimelineTrack.self, forKey: WireKey("track")))
        case "setMarkers":
            return .setMarkers(try c.decode([TimelineMarker].self, forKey: WireKey("markers")))
        case "setCanvas":
            return .setCanvas(try c.decode(CanvasSettings.self, forKey: WireKey("canvas")))
        case "setMeta":
            return .setMeta(try c.decode(SceneMeta.self, forKey: WireKey("meta")))
        case "setExport":
            return .setExport(try c.decode(ExportBlock.self, forKey: WireKey("export")))
        case "setAudio":
            return .setAudio(try c.decodeIfPresent(SceneAudio.self, forKey: WireKey("audio")))
        case "setAssets":
            return .setAssets(try c.decode(SceneAssets.self, forKey: WireKey("assets")))
        default:
            throw unknownOp(name, c)
        }
    }

    // MARK: Encode

    static func encode(_ op: SceneOp, to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: WireKey.self)
        if try encodeNodeOp(op, &c) { return }
        try encodeDocumentOp(op, &c)
    }

    private static func encodeNodeOp(_ op: SceneOp, _ c: inout KeyedEncodingContainer<WireKey>) throws -> Bool {
        switch op {
        case .setProps(let node, let props):
            try c.encode("setProps", forKey: opKey)
            try c.encode(node, forKey: WireKey("node"))
            try c.encode(props, forKey: WireKey("props"))
        case .removeProps(let node, let names):
            try c.encode("removeProps", forKey: opKey)
            try c.encode(node, forKey: WireKey("node"))
            try c.encode(names, forKey: WireKey("names"))
        case .addNode(let parent, let index, let node, let asFilter):
            try c.encode("addNode", forKey: opKey)
            try c.encode(parent, forKey: WireKey("parent"))
            try c.encodeIfPresent(index, forKey: WireKey("index"))
            try c.encode(node, forKey: WireKey("node"))
            if asFilter { try c.encode(true, forKey: WireKey("asFilter")) }
        case .removeNode(let node):
            try c.encode("removeNode", forKey: opKey)
            try c.encode(node, forKey: WireKey("node"))
        case .moveNode(let node, let parent, let index):
            try c.encode("moveNode", forKey: opKey)
            try c.encode(node, forKey: WireKey("node"))
            try c.encode(parent, forKey: WireKey("parent"))
            try c.encodeIfPresent(index, forKey: WireKey("index"))
        case .renameNode(let node, let to):
            try c.encode("renameNode", forKey: opKey)
            try c.encode(node, forKey: WireKey("node"))
            try c.encode(to, forKey: WireKey("to"))
        default:
            return false
        }
        return true
    }

    private static func encodeDocumentOp(_ op: SceneOp, _ c: inout KeyedEncodingContainer<WireKey>) throws {
        switch op {
        case .setTrack(let target, let track):
            try c.encode("setTrack", forKey: opKey)
            try c.encode(target, forKey: WireKey("target"))
            try c.encodeIfPresent(track, forKey: WireKey("track"))
        case .setMarkers(let markers):
            try c.encode("setMarkers", forKey: opKey)
            try c.encode(markers, forKey: WireKey("markers"))
        case .setCanvas(let canvas):
            try c.encode("setCanvas", forKey: opKey)
            try c.encode(canvas, forKey: WireKey("canvas"))
        case .setMeta(let meta):
            try c.encode("setMeta", forKey: opKey)
            try c.encode(meta, forKey: WireKey("meta"))
        case .setExport(let export):
            try c.encode("setExport", forKey: opKey)
            try c.encode(export, forKey: WireKey("export"))
        case .setAudio(let audio):
            try c.encode("setAudio", forKey: opKey)
            try c.encodeIfPresent(audio, forKey: WireKey("audio"))
        case .setAssets(let assets):
            try c.encode("setAssets", forKey: opKey)
            try c.encode(assets, forKey: WireKey("assets"))
        default:
            break
        }
    }
}
