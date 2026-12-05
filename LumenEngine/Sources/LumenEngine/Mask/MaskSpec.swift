import Synchronization
import CoreGraphics
import Foundation

/// A mask on a node: the node's alpha is scaled by the mask (library `gpu/kit/mask.ts`).
///
/// The library takes only another node as the source. This engine takes any data and converts it,
/// when the scene is composed, to what the mask pass samples:
///   - vector data (file, inline SVG, path data, analytic shape, text) → a signed distance field
///     compiled on the GPU (`SDFCompiler`), so edges stay sharp at any export size;
///   - a `.bin` SDF → the same field;
///   - an image → a texture (alpha or luminance);
///   - `#nodeID` → that node's rendered output (library `maskSource`).
///
/// JSON on any node:
/// ```
/// "mask": {
///   "source": "#node" | {"vector": "/a.svg"} | {"sdf": "/a.bin"} | {"svg": "<svg…>"}
///           | {"path": "M…", "viewBox": [0,0,500,500]} | {"shape": {"type": "circle", …}}
///           | {"text": "NCBF", "font": "Fraunces-Bold"} | {"image": "/a.png"},
///   "type": "alpha" | "alphaInverted" | "luminance" | "luminanceInverted",
///   "placement": {"mode": "ink", "grow": 1.08, "rotation": -25}
///              | {"mode": "frame", "center": {"x": 0.5, "y": 0.5}, "size": 2, "rotation": 0}
///              | {"mode": "fill" | "cover" | "contain"},
///   "feather": 0, "expand": 0          // canvas pixels; vector and SDF sources
/// }
/// ```
/// The library's flat props `maskSource` ("#id" or "id") and `maskType` also work.
struct MaskSpec: Equatable {
    enum Source: Equatable {
        case node(String)
        case vectorFile(String)
        case sdfFile(String)
        case svgMarkup(String)
        case pathData(String, viewBox: CGRect)
        case shape([String: JSONValue])
        case text(String, font: String)
        case image(String)

        /// Sources that become a signed distance field.
        var isField: Bool {
            switch self {
            case .node, .image: return false
            default: return true
            }
        }
    }

    enum MaskType: Int {
        case alpha = 0, alphaInverted, luminance, luminanceInverted

        init(_ name: String?) {
            switch name {
            case "alphaInverted": self = .alphaInverted
            case "luminance": self = .luminance
            case "luminanceInverted": self = .luminanceInverted
            default: self = .alpha
            }
        }
    }

    enum Placement: Equatable {
        /// Web banner placement (shape-fit.ts maskFrame): the ink box is centered on the canvas,
        /// its longest side is max(width, height) × grow, rotated about the viewBox center.
        case ink(grow: Double, rotation: Double)
        /// The viewBox square: center in canvas UV, size as a fraction of canvas height (Glass `scale`).
        case frame(center: CGPoint, size: Double, rotation: Double)
        case fill
        case cover
        case contain
    }

    var source: Source
    var type: MaskType
    var placement: Placement
    var feather: Double
    var expand: Double

    /// The mask on a node, or nil. Malformed masks return nil (the node draws unmasked).
    static func parse(_ props: [String: JSONValue]?) -> MaskSpec? {
        guard let props else { return nil }
        if case .object(let fields) = props["mask"] {
            return parse(fields)
        }
        if case .string(let source) = props["maskSource"], !source.isEmpty {
            var maskType: String?
            if case .string(let value) = props["maskType"] { maskType = value }
            return MaskSpec(source: .node(source.hasPrefix("#") ? String(source.dropFirst()) : source),
                            type: MaskType(maskType), placement: .fill, feather: 0, expand: 0)
        }
        return nil
    }

    private static func parse(_ fields: [String: JSONValue]) -> MaskSpec? {
        func text(_ object: [String: JSONValue], _ key: String) -> String? {
            if case .string(let value) = object[key] { return value }
            return nil
        }
        func number(_ object: [String: JSONValue], _ key: String) -> Double? {
            if case .number(let value) = object[key] { return value }
            return nil
        }
        let source: Source
        switch fields["source"] {
        case .string(let reference):
            source = .node(reference.hasPrefix("#") ? String(reference.dropFirst()) : reference)
        case .object(let object):
            if let path = text(object, "vector") {
                source = .vectorFile(path)
            } else if let path = text(object, "sdf") {
                source = .sdfFile(path)
            } else if let markup = text(object, "svg") {
                source = .svgMarkup(markup)
            } else if let data = text(object, "path") {
                var box = CGRect(x: 0, y: 0, width: 500, height: 500)
                if case .array(let values) = object["viewBox"], values.count == 4 {
                    let n = values.compactMap { value -> Double? in
                        if case .number(let v) = value { return v }
                        return nil
                    }
                    if n.count == 4, n[2] > 0, n[3] > 0 { box = CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) }
                }
                source = .pathData(data, viewBox: box)
            } else if case .object(let shape) = object["shape"] {
                source = .shape(shape)
            } else if let string = text(object, "text") {
                source = .text(string, font: text(object, "font") ?? "Helvetica-Bold")
            } else if let path = text(object, "image") {
                source = .image(path)
            } else {
                return nil
            }
        default:
            return nil
        }
        var placement: Placement = source.isField ? .ink(grow: 1, rotation: 0) : .fill
        if case .object(let place) = fields["placement"] {
            switch text(place, "mode") {
            case "ink":
                placement = .ink(grow: number(place, "grow") ?? 1, rotation: number(place, "rotation") ?? 0)
            case "frame":
                var center = CGPoint(x: 0.5, y: 0.5)
                if case .object(let c) = place["center"] {
                    center = CGPoint(x: number(c, "x") ?? 0.5, y: number(c, "y") ?? 0.5)
                }
                placement = .frame(center: center, size: number(place, "size") ?? 1, rotation: number(place, "rotation") ?? 0)
            case "cover": placement = .cover
            case "contain": placement = .contain
            case "fill": placement = .fill
            default: break
            }
        }
        return MaskSpec(source: source, type: MaskType(text(fields, "type")), placement: placement,
                        feather: max(0, number(fields, "feather") ?? 0), expand: number(fields, "expand") ?? 0)
    }
}

/// CPU geometry for vector-like mask sources: the shape itself (for the inline field compile) and its
/// ink bounds in viewBox units (0…1, y down), for `ink` placement. Results are cached by source.
enum MaskGeometry {
    private static let shapes = Mutex<[String: VectorShape]>([:])
    private static let inks = Mutex<[String: CGRect]>([:])

    /// A stable identity for a source (cache key, media key).
    static func identity(_ source: MaskSpec.Source) -> String {
        switch source {
        case .node(let id): return "node:\(id)"
        case .vectorFile(let path): return "vector:\(path)"
        case .sdfFile(let path): return "sdf:\(path)"
        case .image(let path): return "image:\(path)"
        default:
            let text: String
            switch source {
            case .svgMarkup(let markup): text = "svg|\(markup)"
            case .pathData(let data, let box): text = "path|\(data)|\(box)"
            case .shape(let object): text = "shape|\(object.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })"
            case .text(let string, let font): text = "text|\(string)|\(font)"
            default: text = ""
            }
            return "inline:\(stableHash(text))"
        }
    }

    /// The vector shape for inline sources (svg, path, shape, text) and vector files.
    static func shape(for source: MaskSpec.Source) -> VectorShape? {
        let key = identity(source)
        if let cached = shapes.withLock({ $0[key] }) { return cached }
        let built: VectorShape?
        switch source {
        case .svgMarkup(let markup):
            built = try? SVGParser.parse(data: Data(markup.utf8))
        case .pathData(let data, let box):
            built = (try? PathData.parse(data)).flatMap { path in
                PathUnion.merge([FilledPath(path: path, evenOdd: false)]).map {
                    VectorShape(path: $0, viewBox: box, parts: [FilledPath(path: path, evenOdd: false)])
                }
            }
        case .shape(let object):
            built = analyticShape(object)
        case .text(let string, let font):
            built = try? VectorSource.glyphs(string, fontName: font, size: 200).load()
        case .vectorFile(let path):
            let url = URL(fileURLWithPath: path)
            built = try? (url.pathExtension.lowercased() == "svg" ? VectorSource.svg(url) : VectorSource.pdf(url, page: 1)).load()
        default:
            built = nil
        }
        if let built {
            shapes.withLock { $0[key] = built }
        }
        return built
    }

    /// Ink bounds in viewBox units (0…1, y down). nil when the source has no geometry.
    static func inkBounds(for source: MaskSpec.Source) -> CGRect? {
        let key = identity(source)
        if let cached = inks.withLock({ $0[key] }) { return cached }
        var bounds: CGRect?
        switch source {
        case .sdfFile(let path):
            if case .ready(let field) = MediaByteCache.shared.fetchField(urlString: path, wait: true) {
                bounds = fieldInk(field.values, width: field.width, height: field.height)
            }
        case .node, .image:
            bounds = nil
        default:
            if let shape = shape(for: source) {
                let box = shape.path.boundingBoxOfPath, view = shape.viewBox
                if view.width > 0, view.height > 0, !box.isNull {
                    // A viewBox that is not square is letterboxed into the square field, like `SDFFit.viewBox`.
                    let side = max(view.width, view.height)
                    let originX = view.midX - side / 2, originY = view.midY - side / 2
                    bounds = CGRect(x: (box.minX - originX) / side, y: (box.minY - originY) / side,
                                    width: box.width / side, height: box.height / side)
                }
            }
        }
        if let bounds {
            inks.withLock { $0[key] = bounds }
        }
        return bounds
    }

    /// Inside texels (d < 0) of a `.bin`-layout field → viewBox units (the viewBox is the middle 90 %).
    static func fieldInk(_ values: [Float], width: Int, height: Int) -> CGRect? {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where values[y * width + x] < 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        func vb(_ texel: Double, _ size: Int) -> Double { (texel / Double(size) - 0.05) / 0.9 }
        let x0 = vb(Double(minX), width), x1 = vb(Double(maxX + 1), width)
        let y0 = vb(Double(minY), height), y1 = vb(Double(maxY + 1), height)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Analytic shapes in a unit viewBox: circle, ellipse, rect, roundedRect, polygon, star.
    static func analyticShape(_ object: [String: JSONValue]) -> VectorShape? {
        func number(_ key: String, _ fallback: Double) -> Double {
            if case .number(let value) = object[key] { return value }
            return fallback
        }
        var kind = "circle"
        if case .string(let value) = object["type"] { kind = value }
        let path = CGMutablePath()
        let rotation = number("rotation", 0) * .pi / 180
        switch kind {
        case "circle":
            let r = number("radius", 0.5)
            path.addPath(ExactArcs.ellipse(in: CGRect(x: 0.5 - r, y: 0.5 - r, width: 2 * r, height: 2 * r)))
        case "ellipse":
            let rx = number("rx", 0.5), ry = number("ry", 0.35)
            path.addPath(ExactArcs.ellipse(in: CGRect(x: 0.5 - rx, y: 0.5 - ry, width: 2 * rx, height: 2 * ry)))
        case "rect", "roundedRect":
            let w = number("width", 1), h = number("height", 1)
            let r = min(number("radius", kind == "rect" ? 0 : 0.1), min(w, h) / 2)
            let rect = CGRect(x: 0.5 - w / 2, y: 0.5 - h / 2, width: w, height: h)
            path.addPath(ExactArcs.roundedRect(rect, rx: r, ry: r))
        case "polygon", "star":
            let sides = max(3, Int(number(kind == "star" ? "points" : "sides", kind == "star" ? 5 : 6)))
            let outer = number("radius", 0.5), inner = number("inner", 0.5) * outer
            let count = kind == "star" ? sides * 2 : sides
            for i in 0..<count {
                let r = kind == "star" && i % 2 == 1 ? inner : outer
                let a = -Double.pi / 2 + Double(i) * 2 * .pi / Double(count)
                let p = CGPoint(x: 0.5 + r * cos(a), y: 0.5 + r * sin(a))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
        default:
            return nil
        }
        var transform = CGAffineTransform(translationX: 0.5, y: 0.5).rotated(by: rotation).translatedBy(x: -0.5, y: -0.5)
        guard let placed = path.copy(using: &transform) else { return nil }
        return VectorShape(path: placed, viewBox: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// FNV-1a, stable across launches (Swift `hashValue` is seeded per process).
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
