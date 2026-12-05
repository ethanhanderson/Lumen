import Foundation

public struct SceneDocument: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var id: String
    /// Name, summary, and render kind of the scene. Optional: a file without it still loads.
    public var meta: SceneMeta?
    public var canvas: CanvasSettings
    public var assets: SceneAssets
    public var root: SceneNode
    public var export: ExportBlock
    /// Animated props and markers. The timeline editor edits it; a save keeps all of it (I-APP-SCN-3).
    public var timeline: SceneTimeline?
    /// The scene sound: a file and an optional trim. nil when the scene has no audio.
    public var audio: SceneAudio?
    /// The subtitles of a video scene: an SRT or WebVTT file in video time. nil when the scene has none.
    public var subtitles: SceneSubtitles?

    public init(
        schemaVersion: Int = currentSchemaVersion,
        id: String,
        meta: SceneMeta? = nil,
        canvas: CanvasSettings,
        assets: SceneAssets = SceneAssets(),
        root: SceneNode,
        export: ExportBlock = ExportBlock(),
        timeline: SceneTimeline? = nil,
        audio: SceneAudio? = nil,
        subtitles: SceneSubtitles? = nil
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
        self.subtitles = subtitles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw SceneStoreError.unsupportedSchema(schemaVersion)
        }
        self.schemaVersion = schemaVersion
        self.id = try container.decode(String.self, forKey: .id)
        self.meta = try container.decodeIfPresent(SceneMeta.self, forKey: .meta)
        self.canvas = try container.decode(CanvasSettings.self, forKey: .canvas)
        self.assets = try container.decodeIfPresent(SceneAssets.self, forKey: .assets) ?? SceneAssets()
        self.root = try container.decode(SceneNode.self, forKey: .root)
        self.export = try container.decodeIfPresent(ExportBlock.self, forKey: .export) ?? ExportBlock()
        self.timeline = try container.decodeIfPresent(SceneTimeline.self, forKey: .timeline)
        self.audio = try container.decodeIfPresent(SceneAudio.self, forKey: .audio)
        self.subtitles = try container.decodeIfPresent(SceneSubtitles.self, forKey: .subtitles)
        if self.id.isEmpty {
            throw SceneStoreError.invalid("Scene id is empty.")
        }
        if self.root.type.isEmpty {
            throw SceneStoreError.invalid("Root node type is empty.")
        }
    }
}

/// The `subtitles` block of a scene file. Cue times are video seconds (I-APP-SUB-1).
public struct SceneSubtitles: Codable, Equatable, Sendable {
    /// An `.srt` or `.vtt` file: relative to the scene asset folder, or an absolute or `~` path.
    public var file: String

    public init(file: String) {
        self.file = file
    }
}

/// The `audio` block of a scene file.
public struct SceneAudio: Codable, Equatable, Sendable {
    /// Relative to the scene asset folder, or an absolute or `~` path.
    public var file: String?
    /// Trim start in seconds.
    public var start: Double?
    /// Trim end in seconds.
    public var end: Double?

    public init(file: String? = nil, start: Double? = nil, end: Double? = nil) {
        self.file = file
        self.start = start
        self.end = end
    }

    private enum CodingKeys: String, CodingKey { case file, start, end }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        file = try container.decodeIfPresent(String.self, forKey: .file)
        start = try container.decodeIfPresent(Double.self, forKey: .start)
        end = try container.decodeIfPresent(Double.self, forKey: .end)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(file, forKey: .file)
        try container.encodeIfPresent(start, forKey: .start)
        try container.encodeIfPresent(end, forKey: .end)
    }
}

public struct CanvasSettings: Codable, Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var colorSpace: String
    public var toneMapping: String
    public var fps: Double
    public var durationSeconds: Double
    public var background: String?

    public init(
        width: Int,
        height: Int,
        colorSpace: String = "p3-linear",
        toneMapping: String = "linear",
        fps: Double = 30,
        durationSeconds: Double = 0,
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        colorSpace = try container.decodeIfPresent(String.self, forKey: .colorSpace) ?? "p3-linear"
        toneMapping = try container.decodeIfPresent(String.self, forKey: .toneMapping) ?? "linear"
        fps = try container.decodeIfPresent(Double.self, forKey: .fps) ?? 30
        durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        background = try container.decodeIfPresent(String.self, forKey: .background)
    }
}

public struct SceneAssets: Codable, Equatable, Sendable {
    public var photos: [String: String]
    public var fonts: [String: String]
    public var sdf: [String: String]
    /// The id of the scene whose asset folder this scene uses; nil = its own id. Encoded only when not nil.
    public var folder: String?

    public init(
        photos: [String: String] = [:],
        fonts: [String: String] = [:],
        sdf: [String: String] = [:],
        folder: String? = nil
    ) {
        self.photos = photos
        self.fonts = fonts
        self.sdf = sdf
        self.folder = folder
    }

    private enum CodingKeys: String, CodingKey { case photos, fonts, sdf, folder }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        folder = try container.decodeIfPresent(String.self, forKey: .folder)
        photos = try container.decodeIfPresent([String: String].self, forKey: .photos) ?? [:]
        fonts = try container.decodeIfPresent([String: String].self, forKey: .fonts) ?? [:]
        sdf = try container.decodeIfPresent([String: String].self, forKey: .sdf) ?? [:]
    }
}

public struct SceneNode: Codable, Equatable, Sendable {
    public var type: String
    public var id: String?
    public var props: [String: JSONValue]
    public var children: [SceneNode]
    /// Effects on this node's own layer, in order (the engine's `SceneNode.filters`). nil when the node has none.
    public var filters: [SceneNode]?
    public var fallback: Bool?
    public var drivers: [JSONValue]?

    public init(
        type: String,
        id: String? = nil,
        props: [String: JSONValue] = [:],
        children: [SceneNode] = [],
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

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        props = try container.decodeIfPresent([String: JSONValue].self, forKey: .props) ?? [:]
        children = try container.decodeIfPresent([SceneNode].self, forKey: .children) ?? []
        filters = try container.decodeIfPresent([SceneNode].self, forKey: .filters)
        fallback = try container.decodeIfPresent(Bool.self, forKey: .fallback)
        drivers = try container.decodeIfPresent([JSONValue].self, forKey: .drivers)
    }
}

public struct ExportBlock: Codable, Equatable, Sendable {
    public var still: ExportToggle?
    public var video: ExportToggle?

    public init(still: ExportToggle? = nil, video: ExportToggle? = nil) {
        self.still = still
        self.video = video
    }
}

public struct ExportToggle: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var mime: String?
    /// Node ids that are hidden (opacity 0) in this kind of export. The scene file and the preview keep them.
    public var hide: [String]?

    public init(enabled: Bool? = nil, mime: String? = nil, hide: [String]? = nil) {
        self.enabled = enabled
        self.mime = mime
        self.hide = hide
    }
}

public struct RenderSize: Equatable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

extension SceneDocument {
    public static let stubNodeTypes: Set<String> = ["Group", "SolidColor"]

    public var hasMissingComponent: Bool {
        root.containsNode { !Self.stubNodeTypes.contains($0.type) }
    }

    public var firstSolidColorHex: String? {
        root.firstNode { $0.type == "SolidColor" }?.props["color"]?.string
    }

    /// Color the stub writes. Background wins, then the first SolidColor, then #1a1a2e.
    /// Debug builds use #ff00ff when a node type is not Group or SolidColor.
    /// `SHADER_CANVAS_STUB=1` keeps the background color so CI stays stable.
    public func stubDisplayHex(reportMissingAsMagenta: Bool) -> String {
        if reportMissingAsMagenta && hasMissingComponent {
            return HexColor.missingComponent
        }
        if let background = canvas.background, HexColor.parse(background) != nil {
            return background
        }
        if let solid = firstSolidColorHex, HexColor.parse(solid) != nil {
            return solid
        }
        return HexColor.fallback
    }
}

extension SceneNode {
    public func containsNode(_ predicate: (SceneNode) -> Bool) -> Bool {
        if predicate(self) { return true }
        return children.contains { $0.containsNode(predicate) }
    }

    public func firstNode(_ predicate: (SceneNode) -> Bool) -> SceneNode? {
        if predicate(self) { return self }
        for child in children {
            if let found = child.firstNode(predicate) { return found }
        }
        return nil
    }
}
