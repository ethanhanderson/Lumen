import Foundation
import LumenEngine

/// Still file formats. Raw values match the app's saved settings and the CLI flags.
public enum StillFormat: String, Codable, Sendable, CaseIterable {
    case png8, png16, tiff16, tiff16f, exrHalf, heif10, jpeg
}

/// The color tag (primaries and curve) of a still file.
public enum StillColor: String, Codable, Sendable, CaseIterable {
    /// Display P3 primaries, sRGB curve.
    case displayP3
    /// sRGB primaries and curve; colors outside sRGB are clipped.
    case sRGB
    /// Linear Display P3. Only for `tiff16f` and `exrHalf`.
    case linearDisplayP3
}

/// A prop change applied after the scene loads: the app's inspector edits and the video hide list.
public struct SceneEdit: Sendable, Equatable {
    public var name: String
    public var value: JSONValue
    /// The node to change; nil writes the root node.
    public var nodeID: String?

    public init(name: String, value: JSONValue, nodeID: String?) {
        self.name = name
        self.value = value
        self.nodeID = nodeID
    }

    /// Hides each node in a video export (`export.video.hide`). See I9.
    /// - Ensures: one `opacity` 0 edit for each id, in order.
    public static func hide(_ nodeIDs: [String]) -> [SceneEdit] {
        nodeIDs.map { SceneEdit(name: "opacity", value: .number(0), nodeID: $0) }
    }
}

/// What a scene file asks for by default: size, rate, length, kind, and tone map.
public struct SceneDefaults: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double
    /// Linear Display P3 background for opaque output.
    public var background: SIMD4<Float>
    /// The scene asks for the ACES tone map (`canvas.toneMapping`).
    public var acesToneMap: Bool
    /// How the scene is meant to be rendered (`SceneDocument.renderKind`).
    public var kind: SceneMeta.Kind
    /// The time of the frame a still export shows (`meta.defaultTime`).
    public var defaultTime: Double
    /// `meta.name`, else the scene id.
    public var name: String
}

extension SceneDefaults {
    init(document: SceneDocument) {
        let canvas = document.canvas
        self.init(width: canvas?.width ?? 1920, height: canvas?.height ?? 1080, fps: canvas?.fps ?? 30,
                  duration: canvas?.durationSeconds ?? 0, background: Self.background(canvas?.background),
                  acesToneMap: canvas?.toneMapping?.lowercased() == "aces", kind: document.renderKind,
                  defaultTime: document.defaultTime, name: document.displayName)
    }

    /// Canvas hex colors are sRGB. The output stage composites in linear Display P3, like every `Props.color`, so the
    /// linear sRGB value moves to P3 primaries (the engine's `SceneDefaults.background` does the same).
    static func background(_ hex: String?) -> SIMD4<Float> {
        guard let linear = hex.flatMap(WorkingColor.linearSRGB(hex:)) else { return SIMD4(0, 0, 0, 1) }
        let p3 = WorkingColor.srgbPrimariesToP3(SIMD3(linear.x, linear.y, linear.z))
        return SIMD4(p3.x, p3.y, p3.z, linear.w)
    }
}
