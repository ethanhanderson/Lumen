import CoreGraphics
import Foundation

/// SVG subset → one merged silhouette. Colors and gradients are ignored. `VectorSDFTests`
/// (`testParserShapesTransformsAndArcs`, `testParserRejectsText`) pin the supported elements (I-SCN-3).
public enum SVGParser {
    public static func parse(data: Data) throws -> VectorShape {
        let root = try XMLTree.parse(data)
        guard root.name == "svg" else {
            throw VectorError.parse("the root element is <\(root.name)>, not <svg>")
        }
        var ids: [String: XMLTree] = [:]
        root.collectIDs(into: &ids)
        let viewBox = try viewBox(of: root)
        var walker = Walker(ids: ids)
        try walker.walk(root, transform: .identity, style: Style(), path: "svg", depth: 0)
        guard let merged = PathUnion.merge(walker.filled), !merged.isEmpty else {
            throw VectorError.empty("the SVG has no filled or stroked shapes")
        }
        return VectorShape(path: merged, viewBox: viewBox, parts: walker.filled)
    }

    private static func viewBox(of root: XMLTree) throws -> CGRect {
        if let text = root.attributes["viewBox"] {
            let values = Numbers.list(text)
            guard values.count == 4, values[2] > 0, values[3] > 0 else {
                throw VectorError.parse("viewBox \"\(text)\" is not four numbers with a positive size")
            }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        if let width = root.attributes["width"].flatMap(Numbers.length),
           let height = root.attributes["height"].flatMap(Numbers.length), width > 0, height > 0 {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }
        throw VectorError.parse("the <svg> element has no viewBox and no width/height")
    }
}

// MARK: - Style

private struct Style {
    var fill = true            // SVG default fill is black
    var evenOdd = false
    var stroke = false
    var strokeWidth: CGFloat = 1
    var lineCap: CGLineCap = .butt
    var lineJoin: CGLineJoin = .miter
    var miterLimit: CGFloat = 4
    var visible = true

    func applying(_ attributes: [String: String]) -> Style {
        var next = self
        var merged = attributes
        if let inline = attributes["style"] {
            for declaration in inline.split(separator: ";") {
                let parts = declaration.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2 { merged[parts[0]] = parts[1] }
            }
        }
        if let fill = merged["fill"] { next.fill = fill != "none" && fill != "transparent" }
        if let rule = merged["fill-rule"] { next.evenOdd = rule == "evenodd" }
        if let stroke = merged["stroke"] { next.stroke = stroke != "none" && stroke != "transparent" }
        if let width = merged["stroke-width"].flatMap(Numbers.length) { next.strokeWidth = width }
        if let cap = merged["stroke-linecap"] {
            next.lineCap = cap == "round" ? .round : cap == "square" ? .square : .butt
        }
        if let join = merged["stroke-linejoin"] {
            next.lineJoin = join == "round" ? .round : join == "bevel" ? .bevel : .miter
        }
        if let limit = merged["stroke-miterlimit"].flatMap(Double.init) { next.miterLimit = limit }
        if merged["display"] == "none" || merged["visibility"] == "hidden" { next.visible = false }
        if let opacity = merged["opacity"].flatMap(Double.init), opacity <= 0 { next.visible = false }
        if let opacity = merged["fill-opacity"].flatMap(Double.init), opacity <= 0 { next.fill = false }
        return next
    }
}

// MARK: - Walker

private struct Walker {
    let ids: [String: XMLTree]
    var filled: [FilledPath] = []

    private static let containers: Set<String> = ["svg", "g", "a", "switch"]
    private static let skipped: Set<String> = ["defs", "title", "desc", "metadata", "symbol", "linearGradient", "radialGradient", "style"]
    private static let rejected: Set<String> = ["text", "tspan", "textPath", "mask", "clipPath", "pattern", "image", "filter", "foreignObject"]

    mutating func walk(_ node: XMLTree, transform: CGAffineTransform, style: Style, path: String, depth: Int) throws {
        guard depth < 64 else { throw VectorError.parse("\(path): nesting is deeper than 64") }
        if Self.skipped.contains(node.name) || node.name.hasPrefix("sodipodi:") || node.name.hasPrefix("inkscape:") { return }
        if Self.rejected.contains(node.name) {
            let hint = node.name == "text" || node.name == "tspan" ? " Convert text to outlines, or use a glyphs source." : ""
            throw VectorError.unsupported("\(path): <\(node.name)>.\(hint)")
        }
        if node.attributes["clip-path"] != nil || node.attributes["mask"] != nil {
            throw VectorError.unsupported("\(path): clip-path and mask attributes")
        }
        let style = style.applying(node.attributes)
        guard style.visible else { return }
        var local = transform
        if let text = node.attributes["transform"] {
            local = try Transforms.parse(text, at: path).concatenating(transform)
        }
        if Self.containers.contains(node.name) {
            for (index, child) in node.children.enumerated() {
                try walk(child, transform: local, style: style, path: "\(path)/\(child.name)[\(index)]", depth: depth + 1)
            }
            return
        }
        if node.name == "use" {
            guard let ref = (node.attributes["href"] ?? node.attributes["xlink:href"]), ref.hasPrefix("#"),
                  let target = ids[String(ref.dropFirst())] else {
                throw VectorError.parse("\(path): <use> points to a missing id")
            }
            let x = node.attributes["x"].flatMap(Numbers.length) ?? 0
            let y = node.attributes["y"].flatMap(Numbers.length) ?? 0
            let shifted = CGAffineTransform(translationX: x, y: y).concatenating(local)
            if target.name == "symbol" {
                for (index, child) in target.children.enumerated() {
                    try walk(child, transform: shifted, style: style, path: "\(path)->\(ref)/\(child.name)[\(index)]", depth: depth + 1)
                }
            } else {
                try walk(target, transform: shifted, style: style, path: "\(path)->\(ref)", depth: depth + 1)
            }
            return
        }
        guard let geometry = try Shapes.path(for: node, at: path) else { return }
        var placed = local
        guard let transformed = geometry.copy(using: &placed) else { return }
        if style.fill {
            filled.append(FilledPath(path: transformed, evenOdd: style.evenOdd))
        }
        if style.stroke, style.strokeWidth > 0 {
            // Stroke in local units, then place, so non-uniform scale also scales the stroke.
            let outline = geometry.copy(strokingWithWidth: style.strokeWidth, lineCap: style.lineCap,
                                        lineJoin: style.lineJoin, miterLimit: style.miterLimit)
            var strokePlaced = local
            if let placedOutline = outline.copy(using: &strokePlaced) {
                filled.append(FilledPath(path: placedOutline, evenOdd: false))
            }
        }
    }
}

// MARK: - Basic shapes

private enum Shapes {
    static func path(for node: XMLTree, at location: String) throws -> CGPath? {
        let a = node.attributes
        func number(_ key: String) -> CGFloat { a[key].flatMap(Numbers.length) ?? 0 }
        switch node.name {
        case "path":
            guard let d = a["d"], !d.isEmpty else { return nil }
            return try PathData.parse(d, at: location)
        case "rect":
            let width = number("width"), height = number("height")
            guard width > 0, height > 0 else { return nil }
            var rx = a["rx"].flatMap(Numbers.length), ry = a["ry"].flatMap(Numbers.length)
            if rx == nil { rx = ry }
            if ry == nil { ry = rx }
            let rect = CGRect(x: number("x"), y: number("y"), width: width, height: height)
            return ExactArcs.roundedRect(rect, rx: rx ?? 0, ry: ry ?? 0)
        case "circle":
            let r = number("r")
            guard r > 0 else { return nil }
            return ExactArcs.ellipse(in: CGRect(x: number("cx") - r, y: number("cy") - r, width: 2 * r, height: 2 * r))
        case "ellipse":
            let rx = number("rx"), ry = number("ry")
            guard rx > 0, ry > 0 else { return nil }
            return ExactArcs.ellipse(in: CGRect(x: number("cx") - rx, y: number("cy") - ry, width: 2 * rx, height: 2 * ry))
        case "line":
            let path = CGMutablePath()
            path.move(to: CGPoint(x: number("x1"), y: number("y1")))
            path.addLine(to: CGPoint(x: number("x2"), y: number("y2")))
            return path
        case "polyline", "polygon":
            let values = Numbers.list(a["points"] ?? "")
            guard values.count >= 4 else { return nil }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: values[0], y: values[1]))
            var index = 2
            while index + 1 < values.count {
                path.addLine(to: CGPoint(x: values[index], y: values[index + 1]))
                index += 2
            }
            if node.name == "polygon" { path.closeSubpath() }
            return path
        default:
            throw VectorError.unsupported("\(location): <\(node.name)>")
        }
    }
}

// MARK: - Path data

enum PathData {
    static func parse(_ d: String, at location: String = "path") throws -> CGPath {
        var scanner = NumberScanner(d)
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?        // for S/s
        var lastQuadControl: CGPoint?    // for T/t
        var command: Character?
        var hasPoint = false

        while true {
            scanner.skipSeparators()
            guard let next = scanner.peek() else { break }
            if next.isLetter {
                command = scanner.take()
            } else if command == nil {
                throw VectorError.parse("\(location): path data starts with a number")
            } else if command == "M" {
                command = "L"            // implicit lineto after moveto
            } else if command == "m" {
                command = "l"
            }
            guard let op = command else { break }
            let relative = op.isLowercase
            func point() throws -> CGPoint {
                let x = try scanner.number(location), y = try scanner.number(location)
                return relative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
            }
            switch op {
            case "M", "m":
                current = try point(); start = current
                path.move(to: current); hasPoint = true
                lastControl = nil; lastQuadControl = nil
            case "L", "l":
                current = try point(); path.addLine(to: current)
                lastControl = nil; lastQuadControl = nil
            case "H", "h":
                let x = try scanner.number(location)
                current = CGPoint(x: relative ? current.x + x : x, y: current.y); path.addLine(to: current)
                lastControl = nil; lastQuadControl = nil
            case "V", "v":
                let y = try scanner.number(location)
                current = CGPoint(x: current.x, y: relative ? current.y + y : y); path.addLine(to: current)
                lastControl = nil; lastQuadControl = nil
            case "C", "c":
                let c1 = try point(), c2 = try point(), end = try point()
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end; lastControl = c2; lastQuadControl = nil
            case "S", "s":
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let c2 = try point(), end = try point()
                path.addCurve(to: end, control1: c1, control2: c2)
                current = end; lastControl = c2; lastQuadControl = nil
            case "Q", "q":
                let c = try point(), end = try point()
                path.addQuadCurve(to: end, control: c)
                current = end; lastQuadControl = c; lastControl = nil
            case "T", "t":
                let c = lastQuadControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let end = try point()
                path.addQuadCurve(to: end, control: c)
                current = end; lastQuadControl = c; lastControl = nil
            case "A", "a":
                let rx = abs(try scanner.number(location)), ry = abs(try scanner.number(location))
                let rotation = try scanner.number(location)
                let large = try scanner.flag(location), sweep = try scanner.flag(location)
                let end = try point()
                Arc.add(to: path, from: current, to: end, rx: rx, ry: ry, rotationDegrees: rotation, largeArc: large, sweep: sweep)
                current = end; lastControl = nil; lastQuadControl = nil
            case "Z", "z":
                if hasPoint { path.closeSubpath() }
                current = start; lastControl = nil; lastQuadControl = nil
                command = nil
            default:
                throw VectorError.parse("\(location): unknown path command \(op)")
            }
        }
        return path
    }
}

/// Endpoint arc → cubic Béziers (SVG 1.1 implementation notes F.6).
private enum Arc {
    static func add(to path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx rx0: CGFloat, ry ry0: CGFloat,
                    rotationDegrees: CGFloat, largeArc: Bool, sweep: Bool) {
        if p0 == p1 { return }
        var rx = rx0, ry = ry0
        if rx == 0 || ry == 0 { path.addLine(to: p1); return }
        let phi = rotationDegrees * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1p = cosPhi * dx + sinPhi * dy
        let y1p = -sinPhi * dx + cosPhi * dy
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1 { let s = sqrt(lambda); rx *= s; ry *= s }
        let num = rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p
        let den = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        var coef = den == 0 ? 0 : sqrt(max(0, num / den))
        if largeArc == sweep { coef = -coef }
        let cxp = coef * rx * y1p / ry
        let cyp = -coef * ry * x1p / rx
        let cx = cosPhi * cxp - sinPhi * cyp + (p0.x + p1.x) / 2
        let cy = sinPhi * cxp + cosPhi * cyp + (p0.y + p1.y) / 2
        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let a = atan2(ux * vy - uy * vx, ux * vx + uy * vy)
            return a
        }
        let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
        var delta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi }
        if sweep && delta < 0 { delta += 2 * .pi }
        // ≤ 45° per cubic (ExactArcs): radial error about 4e-6 × r.
        let segments = max(1, Int(ceil(abs(delta) / ExactArcs.maxStep)))
        let step = delta / CGFloat(segments)
        let k = 4.0 / 3.0 * tan(step / 4)
        func at(_ t: CGFloat) -> (CGPoint, CGPoint) {
            let c = cos(t), s = sin(t)
            let point = CGPoint(x: cx + rx * c * cosPhi - ry * s * sinPhi, y: cy + rx * c * sinPhi + ry * s * cosPhi)
            let tangent = CGPoint(x: -rx * s * cosPhi - ry * c * sinPhi, y: -rx * s * sinPhi + ry * c * cosPhi)
            return (point, tangent)
        }
        var t = theta1
        for index in 0..<segments {
            let (a, da) = at(t)
            let (b, db) = at(t + step)
            let c1 = CGPoint(x: a.x + k * da.x, y: a.y + k * da.y)
            let c2 = CGPoint(x: b.x - k * db.x, y: b.y - k * db.y)
            path.addCurve(to: index == segments - 1 ? p1 : b, control1: c1, control2: c2)
            t += step
        }
    }
}

// MARK: - Transforms

private enum Transforms {
    static func parse(_ text: String, at location: String) throws -> CGAffineTransform {
        var result = CGAffineTransform.identity
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "(") {
            let name = rest[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " ,\t\n\r"))
            guard let close = rest[open...].firstIndex(of: ")") else {
                throw VectorError.parse("\(location): transform \"\(text)\" has no closing parenthesis")
            }
            let v = Numbers.list(String(rest[rest.index(after: open)..<close]))
            let t: CGAffineTransform
            switch name {
            case "matrix" where v.count == 6:
                t = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
            case "translate" where !v.isEmpty:
                t = CGAffineTransform(translationX: v[0], y: v.count > 1 ? v[1] : 0)
            case "scale" where !v.isEmpty:
                t = CGAffineTransform(scaleX: v[0], y: v.count > 1 ? v[1] : v[0])
            case "rotate" where !v.isEmpty:
                let r = CGAffineTransform(rotationAngle: v[0] * .pi / 180)
                if v.count == 3 {
                    t = CGAffineTransform(translationX: -v[1], y: -v[2]).concatenating(r).concatenating(CGAffineTransform(translationX: v[1], y: v[2]))
                } else {
                    t = r
                }
            case "skewX" where v.count == 1:
                t = CGAffineTransform(a: 1, b: 0, c: tan(v[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case "skewY" where v.count == 1:
                t = CGAffineTransform(a: 1, b: tan(v[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            default:
                throw VectorError.parse("\(location): transform \"\(name)\" with \(v.count) values")
            }
            // SVG lists apply right to left: the last transform touches the point first.
            result = t.concatenating(result)
            rest = rest[rest.index(after: close)...]
        }
        return result
    }
}

// MARK: - Numbers

enum Numbers {
    static func list(_ text: String) -> [CGFloat] {
        var scanner = NumberScanner(text)
        var values: [CGFloat] = []
        while let value = try? scanner.number("list") { values.append(value) }
        return values
    }

    /// A length with an optional `px` / `pt` unit. Percentages are not supported.
    static func length(_ text: String) -> CGFloat? {
        var trimmed = text.trimmingCharacters(in: .whitespaces)
        var scale: CGFloat = 1
        if trimmed.hasSuffix("px") { trimmed.removeLast(2) }
        else if trimmed.hasSuffix("pt") { trimmed.removeLast(2); scale = 4.0 / 3.0 }
        guard let value = Double(trimmed) else { return nil }
        return CGFloat(value) * scale
    }
}

struct NumberScanner {
    private let chars: [Character]
    private var index = 0

    init(_ text: String) { chars = Array(text) }

    func peek() -> Character? { index < chars.count ? chars[index] : nil }

    mutating func take() -> Character { defer { index += 1 }; return chars[index] }

    mutating func skipSeparators() {
        while index < chars.count, chars[index].isWhitespace || chars[index] == "," { index += 1 }
    }

    mutating func flag(_ location: String) throws -> Bool {
        skipSeparators()
        guard index < chars.count, chars[index] == "0" || chars[index] == "1" else {
            throw VectorError.parse("\(location): arc flag is not 0 or 1")
        }
        defer { index += 1 }
        return chars[index] == "1"
    }

    mutating func number(_ location: String) throws -> CGFloat {
        skipSeparators()
        let begin = index
        if index < chars.count, chars[index] == "+" || chars[index] == "-" { index += 1 }
        var digits = false, dot = false
        while index < chars.count {
            let c = chars[index]
            if c.isASCII, c.isNumber { digits = true; index += 1 }
            else if c == ".", !dot { dot = true; index += 1 }
            else { break }
        }
        if digits, index < chars.count, chars[index] == "e" || chars[index] == "E" {
            var probe = index + 1
            if probe < chars.count, chars[probe] == "+" || chars[probe] == "-" { probe += 1 }
            if probe < chars.count, chars[probe].isASCII, chars[probe].isNumber {
                index = probe
                while index < chars.count, chars[index].isASCII, chars[index].isNumber { index += 1 }
            }
        }
        guard digits, let value = Double(String(chars[begin..<index])) else {
            index = begin
            throw VectorError.parse("\(location): expected a number")
        }
        return CGFloat(value)
    }
}

// MARK: - XML tree

final class XMLTree {
    let name: String
    let attributes: [String: String]
    var children: [XMLTree] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func collectIDs(into ids: inout [String: XMLTree]) {
        if let id = attributes["id"] { ids[id] = self }
        for child in children { child.collectIDs(into: &ids) }
    }

    static func parse(_ data: Data) throws -> XMLTree {
        let delegate = Builder()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else {
            let reason = parser.parserError?.localizedDescription ?? "no root element"
            throw VectorError.parse("XML: \(reason)")
        }
        return root
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLTree?
        var stack: [XMLTree] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = elementName.hasPrefix("svg:") ? String(elementName.dropFirst(4)) : elementName
            let node = XMLTree(name: name, attributes: attributeDict)
            if let parent = stack.last { parent.children.append(node) } else { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            _ = stack.popLast()
        }
    }
}
