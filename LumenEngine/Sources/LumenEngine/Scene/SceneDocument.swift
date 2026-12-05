import Foundation
import simd

/// One JSON value from a scene file.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

/// Canvas block from schema v1. The renderer uses an explicit pixel size at draw time.
public struct CanvasSpec: Codable, Sendable, Equatable {
    public var width: Int?
    public var height: Int?
    public var colorSpace: String?
    public var toneMapping: String?
    public var fps: Double?
    public var durationSeconds: Double?
    public var background: String?

    public init(
        width: Int? = nil,
        height: Int? = nil,
        colorSpace: String? = "p3-linear",
        toneMapping: String? = "linear",
        fps: Double? = nil,
        durationSeconds: Double? = nil,
        background: String? = nil
    ) {
        self.width = width
        self.height = height
        self.colorSpace = colorSpace
        self.toneMapping = toneMapping
        self.fps = fps
        self.durationSeconds = durationSeconds
        self.background = background
    }
}

public struct SceneAssets: Codable, Sendable, Equatable {
    public var photos: [String: String]
    public var fonts: [String: String]
    public var sdf: [String: String]

    private enum CodingKeys: String, CodingKey {
        case photos
        case fonts
        case sdf
    }

    public init(photos: [String: String] = [:], fonts: [String: String] = [:], sdf: [String: String] = [:]) {
        self.photos = photos
        self.fonts = fonts
        self.sdf = sdf
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        photos = try container.decodeIfPresent([String: String].self, forKey: .photos) ?? [:]
        fonts = try container.decodeIfPresent([String: String].self, forKey: .fonts) ?? [:]
        sdf = try container.decodeIfPresent([String: String].self, forKey: .sdf) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(photos, forKey: .photos)
        try container.encode(fonts, forKey: .fonts)
        try container.encode(sdf, forKey: .sdf)
    }
}

public struct ExportToggle: Codable, Sendable, Equatable {
    public var enabled: Bool?
    public var mime: String?
}

public struct ExportBlock: Codable, Sendable, Equatable {
    public var still: ExportToggle?
    public var video: ExportToggle?
}

/// One node in the scene graph. `type` is the library component name.
public struct SceneNode: Codable, Sendable, Equatable {
    public var type: String
    public var id: String?
    public var props: [String: JSONValue]?
    public var children: [SceneNode]?
    /// Effects applied, in order, to this node's own layer (what the node draws, without its children).
    /// A filter is an ordinary single-input effect node (Saturation, Vibrance, ...) with no children.
    /// On a Glass node the layer is the glass shape (lit color, shape coverage as alpha), so a filter
    /// changes the glass and leaves the backdrop under it alone. On any other node it is the same as
    /// wrapping the node in the effect.
    public var filters: [SceneNode]?
    public var fallback: Bool?
    public var drivers: [JSONValue]?

    public init(
        type: String,
        id: String? = nil,
        props: [String: JSONValue]? = nil,
        children: [SceneNode]? = nil,
        filters: [SceneNode]? = nil,
        fallback: Bool? = nil,
        drivers: [JSONValue]? = nil
    ) {
        self.type = type
        self.id = id
        self.props = props
        self.children = children
        self.filters = filters
        self.fallback = fallback
        self.drivers = drivers
    }
}

/// The `meta` block of a scene file: the display name and how the scene is meant to be rendered.
/// The app decodes the same block (`LumenComponents.SceneMeta`). Every field is optional.
public struct SceneMeta: Codable, Sendable, Equatable {
    /// How the scene is meant to be rendered.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// One frame (a picture).
        case still
        /// A fixed length, `canvas.durationSeconds` (a video or a loop).
        case timed
        /// Real-time frames with no fixed end.
        case live
        /// Plays once from 0 to its length. The length is the trimmed audio length when the scene has
        /// `audio`, else `canvas.durationSeconds`. Exports as video with sound.
        case video
    }

    /// Formatted display name, for example "YouTube Banner".
    public var name: String?
    public var summary: String?
    public var kind: Kind?
    public var tags: [String]?
    /// The time in seconds of the frame a still export shows. Default 0.
    public var defaultTime: Double?

    public init(name: String? = nil, summary: String? = nil, kind: Kind? = nil, tags: [String]? = nil, defaultTime: Double? = nil) {
        self.name = name
        self.summary = summary
        self.kind = kind
        self.tags = tags
        self.defaultTime = defaultTime
    }
}

/// The audio of a scene. `file` is relative to the scene asset folder, or an absolute or `~` path.
/// `start` and `end` trim the file, in seconds.
public struct SceneAudio: Codable, Sendable, Equatable {
    public var file: String?
    public var start: Double?
    public var end: Double?

    public init(file: String? = nil, start: Double? = nil, end: Double? = nil) {
        self.file = file
        self.start = start
        self.end = end
    }
}

/// Schema v1 scene file: what to draw (`root`, `timeline`), how (`canvas`), and what it is (`meta`).
/// The engine holds no scenes. A host decodes a file and passes this value to `ShaderRenderer`.
public struct SceneDocument: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var id: String?
    /// Optional. A file without `meta` loads; its name falls back to `id`.
    public var meta: SceneMeta?
    public var canvas: CanvasSpec?
    public var assets: SceneAssets?
    public var root: SceneNode
    public var export: ExportBlock?
    /// Time-varying props (see `SceneTimeline`). Optional; older files have none.
    public var timeline: SceneTimeline?
    /// The sound of a `video` scene. Optional; the engine does not decode it (the host passes an `AudioAnalysis`).
    public var audio: SceneAudio?

    public init(
        schemaVersion: Int = 1,
        id: String? = nil,
        meta: SceneMeta? = nil,
        canvas: CanvasSpec? = nil,
        assets: SceneAssets? = nil,
        root: SceneNode,
        export: ExportBlock? = nil,
        timeline: SceneTimeline? = nil,
        audio: SceneAudio? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.meta = meta
        self.canvas = canvas
        self.assets = assets
        self.root = root
        self.export = export
        self.timeline = timeline
        self.audio = audio
    }

    /// Decodes a scene file.
    /// - Ensures: unknown component names decode (the composer records them); unknown top-level keys are ignored.
    /// - Throws: `DecodingError` for a malformed file or an unknown `ease` or `wave.shape`;
    ///   `LumenEngineError.scene` if `schemaVersion != 1` (I-SCN-1).
    public static func decode(json: Data) throws -> SceneDocument {
        let decoder = JSONDecoder()
        let document = try decoder.decode(SceneDocument.self, from: json)
        guard document.schemaVersion == 1 else {
            throw LumenEngineError.scene("schemaVersion \(document.schemaVersion) is not supported. Use 1.")
        }
        return document
    }

    /// `meta.name`, else `id`, else "Untitled".
    public var displayName: String {
        if let name = meta?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return id ?? "Untitled"
    }

    /// The render kind the file asks for: `meta.kind`, else timed when the scene has a timeline or a
    /// duration above 0, else still. Hosts read this; they do not guess from other fields.
    public var renderKind: SceneMeta.Kind {
        if let kind = meta?.kind { return kind }
        return timeline != nil || (canvas?.durationSeconds ?? 0) > 0 ? .timed : .still
    }

    /// `meta.defaultTime`, at least 0.
    public var defaultTime: Double { max(meta?.defaultTime ?? 0, 0) }
}

public enum ColorWorkingSpace: String, Sendable {
    case linearDisplayP3
    case linearSRGB
}

public struct RenderSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// sRGB hex to linear working values. The frame buffer stays linear. Display P3 is the declared working space.
public enum WorkingColor {
    public static func srgbToLinear(_ channel: Float) -> Float {
        let c = max(0, channel)
        if c <= 0.04045 {
            return c / 12.92
        }
        return pow((c + 0.055) / 1.055, 2.4)
    }

    public static func linearToSRGB(_ channel: Float) -> Float {
        let c = min(max(channel, 0), 1)
        if c <= 0.0031308 {
            return 12.92 * c
        }
        return 1.055 * pow(c, 1.0 / 2.4) - 0.055
    }

    public static func linearSRGB(hex: String) -> SIMD4<Float>? {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") {
            text.removeFirst()
        }
        if text.count == 3 || text.count == 4 {
            text = text.map { String($0) + String($0) }.joined()
        }
        guard text.count == 6 || text.count == 8, let bits = UInt32(text, radix: 16) else {
            return nil
        }
        let r, g, b, a: Float
        if text.count == 6 {
            r = Float((bits >> 16) & 0xff) / 255
            g = Float((bits >> 8) & 0xff) / 255
            b = Float(bits & 0xff) / 255
            a = 1
        } else {
            r = Float((bits >> 24) & 0xff) / 255
            g = Float((bits >> 16) & 0xff) / 255
            b = Float((bits >> 8) & 0xff) / 255
            a = Float(bits & 0xff) / 255
        }
        return SIMD4(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b), a)
    }

    /// Linear sRGB primaries to linear Display P3 (the working space). The web renders sRGB
    /// hex colors and 8-bit images into a Display P3 canvas, so the same conversion applies here.
    public static func p3PrimariesToSRGB(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(
            1.2249401 * c.x - 0.2249404 * c.y,
            -0.0420569 * c.x + 1.0420571 * c.y,
            -0.0196376 * c.x - 0.0786361 * c.y + 1.0982735 * c.z
        )
    }

    public static func srgbPrimariesToP3(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(
            0.8224621 * c.x + 0.1775380 * c.y,
            0.0331941 * c.x + 0.9668058 * c.y,
            0.0170827 * c.x + 0.0723974 * c.y + 0.9105199 * c.z
        )
    }
}

struct Props {
    var raw: [String: JSONValue]

    func number(_ key: String, _ fallback: Float) -> Float {
        switch raw[key] {
        case .number(let value):
            return Float(value)
        case .bool(let value):
            return value ? 1 : 0
        default:
            return fallback
        }
    }

    func bool(_ key: String, _ fallback: Bool) -> Bool {
        switch raw[key] {
        case .bool(let value):
            return value
        case .number(let value):
            return value != 0
        default:
            return fallback
        }
    }

    func string(_ key: String, _ fallback: String) -> String {
        if case .string(let value) = raw[key] {
            return value
        }
        return fallback
    }

    func vec2(_ key: String, _ fallback: SIMD2<Float>) -> SIMD2<Float> {
        switch raw[key] {
        case .object(let object):
            let x = object["x"].flatMap(floatValue) ?? fallback.x
            let y = object["y"].flatMap(floatValue) ?? fallback.y
            return SIMD2(x, y)
        case .array(let values):
            let x = values.indices.contains(0) ? (floatValue(values[0]) ?? fallback.x) : fallback.x
            let y = values.indices.contains(1) ? (floatValue(values[1]) ?? fallback.y) : fallback.y
            return SIMD2(x, y)
        default:
            return fallback
        }
    }

    func object(_ key: String) -> [String: JSONValue]? {
        if case .object(let value) = raw[key] {
            return value
        }
        return nil
    }

    func color(_ key: String, _ fallbackHex: String) -> SIMD4<Float> {
        let hex = string(key, fallbackHex)
        let linear = WorkingColor.linearSRGB(hex: hex) ?? WorkingColor.linearSRGB(hex: fallbackHex) ?? SIMD4(1, 0, 1, 1)
        let p3 = WorkingColor.srgbPrimariesToP3(SIMD3(linear.x, linear.y, linear.z))
        return SIMD4(p3.x, p3.y, p3.z, linear.w)
    }

    private func floatValue(_ value: JSONValue) -> Float? {
        if case .number(let number) = value {
            return Float(number)
        }
        return nil
    }
}

func debugColor(for name: String) -> SIMD4<Float> {
    var hash: UInt32 = 2166136261
    for byte in name.utf8 {
        hash = (hash ^ UInt32(byte)) &* 16777619
    }
    let red = Float((hash >> 16) & 255) / 255
    let green = Float((hash >> 8) & 255) / 255
    let blue = Float(hash & 255) / 255
    return SIMD4(red, green, blue, 1)
}
