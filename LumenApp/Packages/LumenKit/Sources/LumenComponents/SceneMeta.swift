import Foundation

/// The `meta` block of a scene file: what the scene is called and how it is meant to be rendered.
///
/// The engine decodes the same block (`LumenEngine.SceneMeta`). All fields are optional, so a scene
/// file without `meta`, or with only some fields, still loads.
public struct SceneMeta: Codable, Equatable, Sendable {
    /// How the scene is meant to be rendered.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// One frame. Exports as a picture.
        case still
        /// A fixed length (`canvas.durationSeconds`), often a loop. Exports as a video.
        case timed
        /// Real-time frames with no fixed end. The live view plays it; a video export needs an end time.
        case live
        /// Plays once from 0 to its length, then stops. The length is the trimmed audio length when the
        /// scene has audio, else `canvas.durationSeconds`. Exports a video with sound.
        case video
    }

    /// The formatted display name, for example "YouTube Banner". The app shows it in the window toolbar.
    public var name: String?
    /// One short sentence about the scene.
    public var summary: String?
    /// The render kind. When it is missing, a scene with a timeline or a duration is timed, else still.
    public var kind: Kind?
    /// Free search words, for example `["banner", "social"]`.
    public var tags: [String]
    /// The time in seconds of the frame that a still export and a poster show. Default 0.
    public var defaultTime: Double?

    public init(name: String? = nil, summary: String? = nil, kind: Kind? = nil, tags: [String] = [], defaultTime: Double? = nil) {
        self.name = name
        self.summary = summary
        self.kind = kind
        self.tags = tags
        self.defaultTime = defaultTime
    }

    private enum CodingKeys: String, CodingKey {
        case name, summary, kind, tags, defaultTime
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        summary = try container.decodeIfPresent(String.self, forKey: .summary)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        defaultTime = try container.decodeIfPresent(Double.self, forKey: .defaultTime)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(summary, forKey: .summary)
        try container.encodeIfPresent(kind, forKey: .kind)
        if !tags.isEmpty { try container.encode(tags, forKey: .tags) }
        try container.encodeIfPresent(defaultTime, forKey: .defaultTime)
    }
}

extension SceneDocument {
    /// `meta.name`, or the scene id when the file has no name.
    public var displayName: String {
        if let name = meta?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return id
    }

    /// `meta.kind`, or the kind the file implies: a timeline or a duration above 0 is timed, else still.
    /// The engine uses the same rule (`LumenEngine.SceneDocument.renderKind`).
    public var renderKind: SceneMeta.Kind {
        if let kind = meta?.kind { return kind }
        return timeline != nil || canvas.durationSeconds > 0 ? .timed : .still
    }

    /// The time of the frame a still export or a poster shows.
    public var defaultTime: Double {
        max(meta?.defaultTime ?? 0, 0)
    }
}
