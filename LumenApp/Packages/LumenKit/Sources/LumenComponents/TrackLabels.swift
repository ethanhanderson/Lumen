import Foundation

/// Readable names for timeline tracks, so the timeline and the keyframe inspector do not show raw
/// prop paths (`shape.rotY`) or node ids (`sv-mark-0`).
public enum TrackLabels {
    /// The label of a prop path, the part of a track target after the node id.
    /// - Requires: `path` is not empty.
    /// - Ensures: a path whose every component is in the word table gives a title-case label with an
    ///   axis letter last (`shape.rotY` → "Shape Rotation Y", `center.x` → "Center X",
    ///   `wipe.position` → "Wipe Position"). A component that is not in the table is split at
    ///   camelCase humps and title-cased (`tintIntensity` → "Tint Intensity").
    public static func property(_ path: String) -> String {
        return path.split(separator: ".").flatMap { tokens(ofComponent: String($0)) }.map(word).joined(separator: " ")
    }

    /// True when every component of `path` is in the word table (no camelCase fallback is used).
    public static func isKnown(_ path: String) -> Bool {
        return path.split(separator: ".").flatMap { tokens(ofComponent: String($0)) }.allSatisfy { words[$0.lowercased()] != nil }
    }

    /// The label of a node: its id with `prefix` removed, split at `-` and `_`, title-cased
    /// (`sv-mark-0` with prefix `sv-` → "Mark 0").
    /// - Ensures: when the id equals the prefix or is empty after it, the id itself, title-cased.
    public static func node(id: String, prefix: String) -> String {
        let rest = id.hasPrefix(prefix) && id.count > prefix.count ? String(id.dropFirst(prefix.count)) : id
        return rest.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { capitalized(String($0)) }.joined(separator: " ")
    }

    /// The label of a component type: split at camelCase humps (`AudioSpectrum` → "Audio Spectrum").
    public static func componentType(_ type: String) -> String {
        return splitCamel(type).map(capitalized).joined(separator: " ")
    }

    /// The longest run of whole leading `-` tokens that every id shares (`["sv-wipe", "sv-mark-0"]`
    /// → `"sv-"`).
    /// - Ensures: `""` for fewer than two ids, or when the shared run would equal a whole id.
    public static func sharedPrefix(of ids: [String]) -> String {
        guard ids.count >= 2 else { return "" }
        let split = ids.map { $0.split(separator: "-", omittingEmptySubsequences: false) }
        let limit = (split.map(\.count).min() ?? 1) - 1
        var shared = 0
        while shared < limit, split.allSatisfy({ $0[shared] == split[0][shared] }) { shared += 1 }
        return shared == 0 ? "" : split[0].prefix(shared).joined(separator: "-") + "-"
    }

    /// The component type of each node in the tree, by id. Nodes without an id are left out.
    public static func componentTypes(in root: SceneNode) -> [String: String] {
        var found: [String: String] = [:]
        collectTypes(root, into: &found)
        return found
    }

    /// The label of a track target: "<node> · <property>" (`sv-card.opacity` → "Card · Opacity").
    public static func target(_ target: String, prefix: String) -> String {
        let parts = target.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let node = node(id: String(parts[0]), prefix: prefix)
        guard parts.count > 1, !parts[1].isEmpty else { return node }
        return "\(node) · \(property(String(parts[1])))"
    }

    // MARK: Private helpers

    private static let words: [String: String] = [
        "opacity": "Opacity", "rotation": "Rotation", "rot": "Rotation", "enabled": "Enabled",
        "center": "Center", "shape": "Shape", "wipe": "Wipe", "position": "Position", "scale": "Scale",
        "x": "X", "y": "Y", "z": "Z",
        "blur": "Blur", "angle": "Angle", "feather": "Feather", "intensity": "Intensity",
        "color": "Color", "tint": "Tint", "amount": "Amount", "radius": "Radius", "gain": "Gain",
        "width": "Width", "height": "Height", "softness": "Softness", "strength": "Strength",
        "size": "Size", "speed": "Speed", "glow": "Glow", "grain": "Grain", "noise": "Noise",
        "depth": "Depth", "thickness": "Thickness", "saturation": "Saturation", "roundness": "Roundness",
        "distance": "Distance", "spread": "Spread", "threshold": "Threshold", "level": "Level",
        "mirror": "Mirror", "mode": "Mode", "phase": "Phase", "seed": "Seed", "skew": "Skew",
        "stretch": "Stretch", "text": "Text", "weight": "Weight", "from": "From", "to": "To",
        "amplitude": "Amplitude", "wavelength": "Wavelength", "decay": "Decay", "crest": "Crest", "chroma": "Chroma",
        "transform": "Transform", "offset": "Offset", "perspective": "Perspective", "bias": "Bias", "swirl": "Swirl",
        "lens": "Lens", "bulge": "Bulge", "font": "Font", "focus": "Focus", "dispersion": "Dispersion", "shift": "Shift", "audio": "Audio", "gravity": "Gravity",
    ]

    private static func word(_ token: String) -> String {
        words[token.lowercased()] ?? capitalized(token)
    }

    private static func capitalized(_ token: String) -> String {
        token.prefix(1).uppercased() + token.dropFirst()
    }

    private static func tokens(ofComponent component: String) -> [String] {
        splitCamel(component)
    }

    /// Splits at each upper-case letter that follows a lower-case letter or a digit.
    private static func splitCamel(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        var previous: Character?
        for character in text {
            let isHump = character.isUppercase && previous.map { $0.isLowercase || $0.isNumber } == true
            if isHump {
                result.append(current)
                current = ""
            }
            current.append(character)
            previous = character
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func collectTypes(_ node: SceneNode, into found: inout [String: String]) {
        if let id = node.id { found[id] = node.type }
        for child in node.children + (node.filters ?? []) { collectTypes(child, into: &found) }
    }
}
