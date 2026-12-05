import Foundation

/// The speaker lower thirds in the Live Overlays category of the NCBF Live library (`ncbf-live`).
///
/// Each scene is a 1920 x 1080 overlay with a transparent background. Only the card and its marks draw:
/// - a solid fill under the colour film grain of the Examples `grain-spray` scene (FilmGrain > Saturation > Bloom mist),
///   with the grain held still,
/// - two NCBF marks as Glass `svgExtrude3D` shapes that turn once per loop about the vertical axis. They are not
///   clipped to the card: each is a `cutout` Glass over its own uncut copy of the grained fill,
/// - the name (Fraunces) over the role (Inter caps) on the left. Both are placeholders.
///
/// The engine has no rectangle node, so an SVG `ink` mask cuts the fill to the card. The `ink` placement always
/// centres the shape, so the card is built at the canvas centre and a Group `transform` moves it to the lower left.
/// Glass centres and text positions are in the centred frame.
public enum LowerThirds {
    static let library = "ncbf-live"
    static let category = "overlays"
    static let prefix = "lower-third"
    static let width = 1920.0, height = 1080.0
    static let duration = 24.0              // one full turn of each mark
    static let startAngle = 45               // rotY of both marks at time 0

    // Card in pixels: size, left edge, and the gap under it (title-safe on a 1080p frame).
    static let cardWidth = 840.0, cardHeight = 176.0, cardLeft = 112.0, cardBottom = 120.0
    static let nameColor = "#F2EFE7"         // NCBF paper

    // NCBF colours.
    static let lapis = "#425D75", chapel = "#6B5B8E", verdigris = "#4A6B63", madder = "#853732", brass = "#B8873A"
    static let lightBrass = "#E3C48E"        // brass, lighter so the role reads on a dark card

    // grain-spray (Examples library): the grain, the saturation lift and the soft mist, as the scene has them,
    // except that the grain holds still.
    static let grain: JSONObject = ["animated": false, "bias": 0, "chroma": 0.35, "grainSize": 1, "scatter": 14,
                                    "scatterFlow": 0.7, "scatterSize": 1, "sharpness": 0.8, "strength": 2.5]
    static let saturation = 1.5
    static let mist: JSONObject = ["dispersion": 0, "intensity": 0, "mist": 1, "mistRadius": 0.9, "shoulder": 0,
                                   "threshold": 1, "veil": 0]

    static let glassLook: JSONObject = [
        "blur": 10, "refraction": 0.2, "edgeSoftness": 0.16, "thickness": 0.22, "aberration": 0,
        "innerZoom": 1, "highlight": 0.04, "fresnel": 0.05, "fresnelSoftness": 0.18, "tintIntensity": 0.85,
        "tintPreserveLuminosity": false, "darken": 0, "cutout": true,
    ]
    static let glassTone = (saturation: 0.86, vibrance: -0.188)   // the Live scenes' mean tone

    struct Mark {
        var shape: String, tint: String
        var x: Double, y: Double, scale: Double
        var rotation: Int, rotX: Int, direction: Int
    }

    struct Variant {
        var name: String
        var fill: String, role: String
        var marks: [Mark]
        var meta: (name: String, summary: String)
    }

    static let variants: [Variant] = [
        // star over the top edge, drop off the right edge
        Variant(name: "lapis", fill: lapis, role: lightBrass, marks: [
            Mark(shape: "75.svg", tint: brass, x: 0.598, y: 0.4, scale: 0.18, rotation: 350, rotX: 12, direction: 1),
            Mark(shape: "65.svg", tint: verdigris, x: 0.724, y: 0.528, scale: 0.215, rotation: 24, rotX: -10, direction: -1),
        ], meta: ("Lower Third Lapis", "Speaker name and role on a lapis card; brass star and verdigris drop.")),
        // burst on the top right corner, cup under the bottom edge
        Variant(name: "madder", fill: madder, role: lightBrass, marks: [
            Mark(shape: "42.svg", tint: brass, x: 0.712, y: 0.418, scale: 0.2, rotation: 15, rotX: 14, direction: -1),
            Mark(shape: "101.svg", tint: lapis, x: 0.55, y: 0.588, scale: 0.15, rotation: 0, rotX: -12, direction: 1),
        ], meta: ("Lower Third Madder", "Speaker name and role on a madder card; brass burst and lapis cup.")),
        // small seal over the top edge after the name, large S over the bottom right.
        // Chapel, not madder: a red S on the green card read as a Christmas palette.
        Variant(name: "verdigris", fill: verdigris, role: lightBrass, marks: [
            Mark(shape: "seal.svg", tint: brass, x: 0.515, y: 0.405, scale: 0.12, rotation: 8, rotX: 10, direction: 1),
            Mark(shape: "96.svg", tint: chapel, x: 0.665, y: 0.57, scale: 0.22, rotation: 348, rotX: -8, direction: -1),
        ], meta: ("Lower Third Verdigris", "Speaker name and role on a verdigris card; brass seal and chapel S.")),
        // arches across the right end, quarter arcs over the top edge
        Variant(name: "chapel", fill: chapel, role: "#F0D9A8", marks: [
            Mark(shape: "67.svg", tint: brass, x: 0.716, y: 0.505, scale: 0.2, rotation: 0, rotX: 8, direction: 1),
            Mark(shape: "52.svg", tint: verdigris, x: 0.6, y: 0.41, scale: 0.13, rotation: 30, rotX: -10, direction: -1),
        ], meta: ("Lower Third Chapel", "Speaker name and role on a chapel card; brass arches and verdigris arcs.")),
    ]

    static let tags: [String] = ["live", "overlay", "lower third", "ncbf"]

    static func u(_ px: Double) -> JSON { .double(pythonRound(px / width, 6)) }
    static func v(_ px: Double) -> JSON { .double(pythonRound(px / height, 6)) }

    static func cardMask() -> JSON {
        let w = Int(cardWidth), h = Int(cardHeight)
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(w) \(h)\"><rect x=\"0\" y=\"0\" width=\"\(w)\" height=\"\(h)\"/></svg>"
        // `ink` makes the longest side of the shape max(width, height) x grow.
        return ["source": ["svg": .string(svg)], "type": "alpha",
                "placement": ["mode": "ink", "grow": .double(pythonRound(cardWidth / max(width, height), 6)), "rotation": 0]]
    }

    /// The fill that the Saturation lift turns back into `color`, so the card shows the NCBF colour.
    /// The lift pushes each channel away from the luma by `saturation`; this pulls it in by the same factor first.
    static func beforeLift(_ color: String) -> String {
        let rgb = [1, 3, 5].map { offset -> Double in
            let start = color.index(color.startIndex, offsetBy: offset)
            return Double(Int(color[start..<color.index(start, offsetBy: 2)], radix: 16)!)
        }
        let luma = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
        return "#" + rgb.map { String(format: "%02X", pythonRound(min(255, max(0, luma + ($0 - luma) / saturation)))) }.joined()
    }

    static func glass(_ sceneID: String, _ index: Int, _ mark: Mark, child: JSON) -> JSON {
        let nodeID = "\(sceneID)-glass-\(index)"
        var props = glassLook
        props["shapeSdfUrl"] = .string(mark.shape)
        props["shapeType"] = "svgExtrude3D"
        // `loop` phase = time x speed x 0.2, so speed 5 / duration is one turn per loop. The two marks start at
        // 45 degrees and turn in opposite directions, so their angles add up to 90: one is wide when the other is
        // edge-on, and the first frame shows both at an angle.
        props["shape"] = ["type": "svgExtrude3D", "depth": 0.22, "bevel": 0.03, "rotX": .int(mark.rotX),
                          "rotY": ["type": "auto-animate", "mode": "loop", "outputMin": .int(startAngle),
                                   "outputMax": .int(startAngle + 360 * mark.direction),
                                   "speed": .double(pythonRound(5 / duration, 9)), "easing": "linear"],
                          "rotZ": 0]
        props["center"] = ["x": .double(mark.x), "y": .double(mark.y)]
        props["scale"] = .double(mark.scale)
        props["rotation"] = .int(mark.rotation)
        props["tintColor"] = .string(mark.tint)
        guard case .object(var node) = SceneFile.node("Glass", nodeID, props, children: [child]) else { fatalError() }
        node["filters"] = [
            SceneFile.node("Saturation", "\(nodeID)-saturation", ["intensity": .double(glassTone.saturation)]),
            SceneFile.node("Vibrance", "\(nodeID)-vibrance", ["intensity": .double(glassTone.vibrance)]),
        ]
        return .object(node)
    }

    static func textNodes(_ sceneID: String, roleColor: String) -> [JSON] {
        let left = (width - cardWidth) / 2
        let top = (height - cardHeight) / 2
        let pad = 48.0
        return [
            SceneFile.node("Text", "\(sceneID)-name", [
                "text": "Speaker Name", "fontFamily": "Fraunces", "fontWeight": 600, "letterSpacing": -0.012,
                "fontSize": v(58), "color": .string(nameColor), "baseline": true, "anchorX": "left", "textAlign": "left",
                "center": ["x": u(left + pad), "y": v(top + 92)], "opticalSize": 144, "soft": 50, "wonk": 1]),
            SceneFile.node("Text", "\(sceneID)-role", [
                "text": "SPEAKER ROLE", "fontFamily": "Inter", "fontWeight": 600, "letterSpacing": 0.14,
                "fontSize": v(22), "color": .string(roleColor), "baseline": true, "anchorX": "left", "textAlign": "left",
                "center": ["x": u(left + pad + 2), "y": v(top + 136)]]),
        ]
    }

    /// The fill under the grain-spray look. Each mark refracts its own copy, so node ids take a suffix.
    static func grainedFill(_ sceneID: String, color: String, suffix: String = "", mask: JSON? = nil) -> JSON {
        let fill = SceneFile.node("SolidColor", "\(sceneID)-fill\(suffix)", ["color": .string(beforeLift(color))])
        let bloom = SceneFile.node("Bloom", "\(sceneID)-mist\(suffix)", mist, children: [fill])
        let lift = SceneFile.node("Saturation", "\(sceneID)-saturation\(suffix)", ["intensity": .double(saturation)], children: [bloom])
        var props = grain
        props["mask"] = mask
        return SceneFile.node("FilmGrain", "\(sceneID)-grain\(suffix)", props, children: [lift])
    }

    static func root(_ sceneID: String, _ variant: Variant) -> JSON {
        // Only the fill is cut to the card. The type stays out of the grain: the spray scatter moves pixels by 14 px
        // and would smear it.
        let fill = grainedFill(sceneID, color: variant.fill, mask: cardMask())
        let shapes = variant.marks.enumerated().map { index, mark in
            glass(sceneID, index, mark, child: grainedFill(sceneID, color: variant.fill, suffix: "-\(index)"))
        }
        let text = SceneFile.node("Group", "\(sceneID)-text", children: textNodes(sceneID, roleColor: variant.role))
        let body = SceneFile.node("Group", "\(sceneID)-body", children: [fill] + shapes + [text])
        let centerX = cardLeft + cardWidth / 2
        let centerY = height - cardBottom - cardHeight / 2
        let card = SceneFile.node("Group", "\(sceneID)-card", [
            "transform": ["scale": 1, "rotation": 0, "offsetX": u(centerX - width / 2), "offsetY": v(centerY - height / 2),
                          "edges": "transparent"]], children: [body])
        return SceneFile.node("Group", "\(sceneID)-root", children: [card])
    }

    static func scene(_ variant: Variant) -> JSONObject {
        let sceneID = "\(prefix)-\(variant.name)"
        return [
            "schemaVersion": 1, "id": .string(sceneID),
            "meta": ["name": .string(variant.meta.name), "summary": .string(variant.meta.summary), "kind": "timed",
                     "tags": .array(tags.map(JSON.string))],
            "canvas": ["width": .int(Int(width)), "height": .int(Int(height)), "colorSpace": "p3-linear",
                       "toneMapping": "linear", "fps": 30, "durationSeconds": .double(duration)],
            "root": root(sceneID, variant),
        ]
    }

    public static func plan(_ folders: AppFolders) throws -> FilePlan {
        var plan = FilePlan()
        let ids = variants.map { "\(prefix)-\($0.name)" }
        for variant in variants {
            let scene = scene(variant)
            plan.write(folders.scene(library: library, category: category, id: scene["id"]!.string!), json: .object(scene))
        }
        // The lower thirds come first in Live Overlays, in table order. Other scenes of the category follow.
        plan.write(folders.category(library: library, category), json: try categoryManifest(folders.category(library: library, category)) { scenes in
            scenes = ids.map { "scenes/\($0)\(SceneFile.suffix)" } + scenes.filter { !$0.hasPrefix("scenes/\(prefix)") }
        })
        // A lower third that the table no longer lists loses its scene file and its asset folder.
        for url in sceneFiles(in: folders.libraryFolder(id: library)) where url.lastPathComponent.hasPrefix(prefix)
            && !ids.contains(String(url.lastPathComponent.dropLast(SceneFile.suffix.count))) {
            plan.remove(url)
        }
        let assets = folders.libraryAssets(id: library)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: assets.path)) ?? []
        where name.hasPrefix(prefix) && !ids.contains(name) {
            plan.remove(assets.appending(path: name))
        }
        for (id, variant) in zip(ids, variants) {
            try planAssets(&plan, folders: folders, sceneID: id, marks: variant.marks)
        }
        return plan
    }

    /// The Fraunces fonts (from `welcome`) and the scene's two marks go in its asset folder. Shapes it does not use go.
    static func planAssets(_ plan: inout FilePlan, folders: AppFolders, sceneID: String, marks: [Mark]) throws {
        let folder = folders.libraryAssets(id: library).appending(path: sceneID)
        for name in ["Fraunces-italic.ttf", "Fraunces-roman.ttf", "OFL.txt"] {
            try plan.copy(folders.libraryAssets(id: library).appending(path: "welcome/Fonts/\(name)"), to: folder.appending(path: "Fonts/\(name)"))
        }
        for mark in marks {
            try plan.copy(try shapeSource(mark.shape, assets: folders.libraryAssets(id: library)), to: folder.appending(path: "Shapes/\(mark.shape)"))
        }
        let shapes = folder.appending(path: "Shapes")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: shapes.path)) ?? []
        where name.hasSuffix(".svg") && !marks.contains(where: { $0.shape == name }) {
            plan.remove(shapes.appending(path: name))
        }
    }

    /// Any scene's copy of a mark will do: the marks are the same files in every asset folder.
    static func shapeSource(_ name: String, assets: URL) throws -> URL {
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: assets.path)) ?? []).sorted()
        for folder in folders {
            let url = assets.appending(path: "\(folder)/Shapes/\(name)")
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw ToolError("missing shape \(name) in \(assets.path)/*/Shapes")
    }
}

