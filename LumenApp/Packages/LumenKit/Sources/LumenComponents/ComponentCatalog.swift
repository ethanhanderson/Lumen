import Foundation

/// The value kind of one component prop. The validator and the agent tools use it; the engine does not.
/// A `JSONValue` fits a kind as follows: `.number` fits `number`; `.string` fits `string`; `.bool` fits `boolean`;
/// `.object` fits `object`; `.array` fits `array`; a `.string` of the form `#rrggbb` fits `color`.
public enum PropType: String, Codable, Sendable, CaseIterable {
    case number
    case string
    case boolean
    /// A hex colour string such as `#0e0e0e`.
    case color
    case object
    case array

    /// Whether `value` fits this kind. A `color` is a string of `#` and 6 or 8 hex digits (`#rrggbb` or
    /// `#rrggbbaa`, the forms that `HexColor.parse` reads with a `#`).
    public func accepts(_ value: JSONValue) -> Bool {
        switch (self, value) {
        case (.number, .number), (.string, .string), (.boolean, .bool), (.object, .object), (.array, .array):
            return true
        case (.color, .string(let text)):
            return Self.isHexColor(text)
        default:
            return false
        }
    }

    private static func isHexColor(_ text: String) -> Bool {
        let digits = text.utf8.dropFirst()
        guard text.hasPrefix("#"), digits.count == 6 || digits.count == 8 else { return false }
        return digits.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }
    }
}

/// One prop of a component: its name, value kind, default, and help text.
public struct PropSpec: Codable, Equatable, Sendable {
    public var name: String
    /// The JSON kinds that the prop accepts. A prop can take more than one, for example `Glass.shape`
    /// (a string or an object). A value is valid when it fits at least one of them.
    /// - Requires: not empty.
    public var types: [PropType]
    /// nil when the engine has no single default (the common props).
    public var defaultValue: JSONValue?
    public var detail: String
    /// The allowed strings of an enumerated prop. nil for a free value.
    public var choices: [String]?

    public init(name: String, types: [PropType], defaultValue: JSONValue? = nil, detail: String = "", choices: [String]? = nil) {
        self.name = name
        self.types = types
        self.defaultValue = defaultValue
        self.detail = detail
        self.choices = choices
    }

    /// Whether `value` fits at least one of `types`. An empty `types` accepts nothing.
    public func accepts(_ value: JSONValue) -> Bool {
        types.contains { $0.accepts(value) }
    }

    /// The accepted kinds in words, for an error message: `number or string`; a `color` reads `a #rrggbb hex string`.
    public var acceptedKinds: String {
        types.map { $0 == .color ? "a `#rrggbb` hex string" : $0.rawValue }.joined(separator: " or ")
    }

    /// A prop with one value kind.
    public init(name: String, type: PropType, defaultValue: JSONValue? = nil, detail: String = "", choices: [String]? = nil) {
        self.init(name: name, types: [type], defaultValue: defaultValue, detail: detail, choices: choices)
    }
}

/// One component type of the engine (a node `type`), with its own props.
public struct ComponentSpec: Codable, Equatable, Sendable {
    public var name: String
    public var props: [PropSpec]

    public init(name: String, props: [PropSpec]) {
        self.name = name
        self.props = props
    }
}

/// The closed list of component types and props that a scene can use (I-APP-SCN-6).
/// The shipped copy is `components.v1.json`; `lumen catalog export` writes it from the engine.
public struct ComponentCatalog: Codable, Equatable, Sendable {
    public static let formatVersion = 1

    public var formatVersion: Int
    /// Props that the engine reads on a node of any type (`opacity`, `transform`, `mask`, `wipe`, ...).
    public var common: [PropSpec]
    public var components: [ComponentSpec]

    public init(formatVersion: Int = ComponentCatalog.formatVersion, common: [PropSpec], components: [ComponentSpec]) {
        self.formatVersion = formatVersion
        self.common = common
        self.components = components
    }

    /// Decodes a catalog file.
    /// - Throws: `SceneStoreError.unsupportedSchema` when `formatVersion` is not `ComponentCatalog.formatVersion`.
    public static func decode(_ data: Data) throws -> ComponentCatalog {
        struct Header: Decodable { var formatVersion: Int }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        guard header.formatVersion == formatVersion else {
            throw SceneStoreError.unsupportedSchema(header.formatVersion)
        }
        return try decoder.decode(ComponentCatalog.self, from: data)
    }

    /// The component with this node `type`, or nil when the catalog does not have it.
    public func component(_ type: String) -> ComponentSpec? {
        components.first { $0.name == type }
    }

    /// The spec of prop `name` on a node of `type`: the component's own prop first, then a common prop.
    /// - Ensures: nil when `type` is unknown or when neither list has `name`.
    public func prop(_ name: String, of type: String) -> PropSpec? {
        guard let spec = component(type) else { return nil }
        return spec.props.first { $0.name == name } ?? common.first { $0.name == name }
    }
}
