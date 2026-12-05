import Foundation
import LumenComponents
import LumenEngine

/// The component catalog as the engine defines it, plus a hand-written table for what the engine does not list.
enum EngineCatalog {
    /// Props that the engine reads on a node of any type. The engine has no parameter list for them.
    static let commonProps: [PropSpec] = [
        PropSpec(name: "opacity", type: .number, detail: "Layer opacity, 0 to 1."),
        PropSpec(name: "transform", type: .object, detail: "Offset, scale, rotation and anchor of the layer."),
        PropSpec(name: "mask", types: [.object, .string], detail: "A mask description, or the id of a node that masks this one."),
        PropSpec(name: "wipe", type: .object, detail: "A reveal wipe on the layer."),
        PropSpec(name: "enabled", types: [.boolean, .number], detail: "False, or a number below 0.5, turns the effect of the node off.")
    ]

    /// Props that the engine reads on one component type but does not list in `ShaderRenderer.listParameters(shader:)`.
    /// Key: the component type. `build()` adds these to the engine parameters of that type; an entry with the same name
    /// as an engine parameter replaces it. `TextTexture` has no extra prop: its entry is empty on purpose.
    static let overrides: [String: [PropSpec]] = [
        "Text": [
            PropSpec(name: "opticalSize", type: .number, detail: "Optical size axis of the font."),
            PropSpec(name: "anchorX", type: .string, detail: "Horizontal anchor: a name such as left, center, right."),
            PropSpec(name: "baseline", types: [.boolean, .number], detail: "True places the text by its baseline. The engine reads it as a flag (TextSpec.swift)."),
            PropSpec(name: "soft", type: .number, detail: "Softness axis of the font."),
            PropSpec(name: "wonk", type: .number, detail: "Wonk axis of the font."),
            PropSpec(name: "tabularNumbers", type: .boolean, detail: "Use digits of equal width.")
        ],
        "ImageTexture": [
            PropSpec(name: "objectFit", type: .string, detail: "How the image fills its box: fill, contain or cover."),
            PropSpec(name: "edges", type: .string, detail: "What the image does outside its edges.")
        ],
        "Blur": [
            PropSpec(name: "radius", type: .number, detail: "Blur radius in pixels.")
        ],
        "Glass": [
            PropSpec(name: "shape", types: [.string, .object], detail: "A shape name, or a shape object.")
        ],
        "TextTexture": []
    ]

    /// Builds the catalog from `ShaderRenderer.listShaders()` and `ShaderRenderer.listParameters(shader:)`,
    /// plus `commonProps` and `overrides`.
    /// - Ensures: one `ComponentSpec` per shader name, sorted by name; one `PropSpec` per parameter, with
    ///   `PropType` from the JSON kind of the default (`color` for a `#rrggbb` string) and `detail` from the engine;
    ///   then the `overrides` of that type.
    /// - Ensures: `common == commonProps`; `formatVersion == ComponentCatalog.formatVersion`.
    /// - Ensures: `SceneValidator.issues(in:catalog:)` is empty for each of the 192 library scenes with this catalog.
    ///   `LumenEditTests` checks the same for the shipped `components.v1.json` (`shippedSceneIsValid`).
    static func build() -> ComponentCatalog {
        let components = ShaderRenderer.listShaders().sorted().map { name in
            var props = ShaderRenderer.listParameters(shader: name).map(spec(from:))
            for extra in overrides[name] ?? [] {
                if let index = props.firstIndex(where: { $0.name == extra.name }) {
                    props[index] = extra
                } else {
                    props.append(extra)
                }
            }
            return ComponentSpec(name: name, props: props)
        }
        return ComponentCatalog(common: commonProps, components: components)
    }

    private static func spec(from parameter: ShaderParameter) -> PropSpec {
        PropSpec(name: parameter.name, type: kind(of: parameter.defaultValue),
                 defaultValue: convert(parameter.defaultValue), detail: parameter.detail)
    }

    private static func kind(of value: LumenEngine.JSONValue) -> PropType {
        switch value {
        case .number: return .number
        case .bool: return .boolean
        case .object: return .object
        case .array: return .array
        case .string(let text): return PropType.color.accepts(.string(text)) ? .color : .string
        case .null: return .string
        }
    }

    private static func convert(_ value: LumenEngine.JSONValue) -> LumenComponents.JSONValue {
        switch value {
        case .string(let text): return .string(text)
        case .number(let number): return .number(number)
        case .bool(let flag): return .bool(flag)
        case .object(let fields): return .object(fields.mapValues(convert))
        case .array(let items): return .array(items.map(convert))
        case .null: return .null
        }
    }
}
