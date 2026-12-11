import CoreGraphics
import CoreText
import Foundation

/// Draws a Text layer into an RGBA8 bitmap at canvas size (premultiplied alpha, row 0 on top).
enum TextRaster {
    /// Edge contrast of the web `shaders` Text component (v5.0.1, `TEXT_EDGE_GAMMA`): Core Graphics blends
    /// coverage in linear light, where dark text gets thin grey edges and light text heavy ones. 1 is off.
    static let edgeGamma: Float = 1.8

    /// Reshapes glyph coverage `a` (0...1) by the text colour's linear lightness: dark text gets
    /// 1 - (1 - a)^gamma (fuller), light text a^gamma (leaner), mid tones mix between the two.
    /// `rgb` is the linear working-space colour; the luma weights are the ones of web v5.0.1.
    static func shapeCoverage(_ a: Float, rgb: SIMD3<Float>) -> Float {
        let luma = min(max(0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z, 0), 1)
        let lightness = powf(luma, 1 / 2.2)
        let fuller = 1 - powf(1 - a, edgeGamma)
        let leaner = powf(a, edgeGamma)
        return fuller + (leaner - fuller) * lightness
    }

    /// Where each line of a text goes, in Core Graphics coordinates (y up, from the bottom edge).
    private struct Layout {
        var lines: [(line: CTLine, x: CGFloat, baseline: CGFloat, width: CGFloat)]
        /// The text of each line after case change and wrapping.
        var texts: [String]
        var ascent: CGFloat
        var descent: CGFloat
        var size: CGFloat
        var tracking: CGFloat
        var color: CGColor
    }

    private static func layout(_ spec: TextSpec, width: Int, height: Int, designHeight: Float) -> Layout {
        // The color is working-space (linear P3). The fragment decodes this raster as sRGB, so encode
        // the working values directly.
        let cgColor = CGColor(
            srgbRed: CGFloat(WorkingColor.linearToSRGB(spec.color.x)),
            green: CGFloat(WorkingColor.linearToSRGB(spec.color.y)),
            blue: CGFloat(WorkingColor.linearToSRGB(spec.color.z)),
            alpha: 1)  // Opaque: the colour alpha applies after the edge shaping (see `bytes`).
        let size = CGFloat(max(spec.fontSize <= 4 ? spec.fontSize * Float(height) : spec.fontSize, 1))
        let pixelScale = designHeight > 0 ? Double(height) / Double(designHeight) : 1
        var font = FontCatalog.font(family: spec.fontFamily, weight: spec.weight, width: spec.fontWidth, italic: spec.italic, size: size,
                                    opticalSize: spec.opticalSize > 0 ? spec.opticalSize : Double(size) / pixelScale, soft: spec.soft, wonk: spec.wonk, directory: spec.fontDirectory)
        if spec.tabularNumbers {
            // tnum + lnum: monospaced, upper-case (lining) numbers.
            let features: [[CFString: Any]] = [
                [kCTFontFeatureTypeIdentifierKey: kNumberSpacingType, kCTFontFeatureSelectorIdentifierKey: kMonospacedNumbersSelector],
                [kCTFontFeatureTypeIdentifierKey: kNumberCaseType, kCTFontFeatureSelectorIdentifierKey: kUpperCaseNumbersSelector],
            ]
            let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFeatureSettingsAttribute: features] as CFDictionary)
            font = CTFontCreateCopyWithAttributes(font, size, nil, descriptor)
        }
        var attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: cgColor]
        if spec.tracking != 0 { attributes[kCTKernAttributeName] = CGFloat(spec.tracking) * size }

        // Library Text layout (shaders/Text): lines split at \n, baselines one line pitch apart, the
        // block of line boxes centered on `center`. Inside a line box the font box (ascent + descent) is
        // centered, so a box shorter than the font box overflows evenly. Line height is a multiplier of
        // the size, or "normal" (0): ascent + descent + line gap, as a web page does. Line spacing (em)
        // is added between lines on top of either.
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        let natural = ascent + descent + CTFontGetLeading(font)
        let lineBox = spec.lineHeight > 0 ? CGFloat(spec.lineHeight) * size : natural
        let pitch = max(lineBox + CGFloat(spec.lineSpacing) * size, 0)
        let (texts, measured) = measuredLines(spec, canvasWidth: width, attributes: attributes)
        let contentWidth = measured.map(\.1).max() ?? 0

        // Core Graphics y is up, measured from the bottom edge. Do not flip the context: that drew
        // every glyph upside down.
        let anchorX = CGFloat(spec.center.x) * CGFloat(width)
        let blockLeft: CGFloat
        switch spec.anchorX {
        case "left": blockLeft = anchorX
        case "right": blockLeft = anchorX - contentWidth
        default: blockLeft = anchorX - contentWidth / 2
        }
        let anchorY = CGFloat(height) - CGFloat(spec.center.y) * CGFloat(height)
        // First baseline: given directly, or from the block of line boxes centered on `center`.
        let firstBaseline: CGFloat
        if spec.baseline {
            firstBaseline = anchorY
        } else {
            let blockTop = anchorY + pitch * CGFloat(measured.count) / 2
            firstBaseline = blockTop - pitch / 2 - (ascent - descent) / 2
        }
        var placed: [(line: CTLine, x: CGFloat, baseline: CGFloat, width: CGFloat)] = []
        for (index, entry) in measured.enumerated() {
            let x: CGFloat
            switch spec.align {
            case "left": x = blockLeft
            case "right": x = blockLeft + contentWidth - entry.1
            default: x = blockLeft + (contentWidth - entry.1) / 2
            }
            placed.append((entry.0, x, firstBaseline - pitch * CGFloat(index), entry.1))
        }
        return Layout(lines: placed, texts: texts, ascent: ascent, descent: descent, size: size, tracking: CGFloat(spec.tracking) * size, color: cgColor)
    }

    /// Each laid-out line: its text, left edge and width in pixels (for tests and hosts that need the line breaks).
    static func placedLines(_ spec: TextSpec, width: Int, height: Int, designHeight: Float = 0) -> [(text: String, x: CGFloat, width: CGFloat)] {
        let laid = layout(spec, width: width, height: height, designHeight: designHeight)
        return zip(laid.texts, laid.lines).map { ($0, $1.x, $1.width) }
    }

    private static func measuredLines(_ spec: TextSpec, canvasWidth: Int, attributes: [CFString: Any]) -> ([String], [(CTLine, CGFloat)]) {
        let texts = displayLines(spec.text, transform: spec.textTransform,
                                 maxWidth: CGFloat(spec.width) * CGFloat(canvasWidth)) { measureLine($0, attributes).1 }
        return (texts, texts.map { measureLine($0, attributes) })
    }

    private static func measureLine(_ line: String, _ attributes: [CFString: Any]) -> (CTLine, CGFloat) {
        let attributed = CFAttributedStringCreate(nil, line as CFString, attributes as CFDictionary)!
        let ctLine = CTLineCreateWithAttributedString(attributed)
        return (ctLine, CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil)))
    }

    /// The lines to draw: case change first, then a split at `\n`, then greedy word wrap when `maxWidth` > 0.
    /// With `maxWidth` 0 the lines are the text split at `\n`, unchanged.
    static func displayLines(_ text: String, transform: String, maxWidth: CGFloat, measure: (String) -> CGFloat) -> [String] {
        let paragraphs = transformed(text, transform).components(separatedBy: "\n")
        guard maxWidth > 0 else { return paragraphs }
        return paragraphs.flatMap { wrap($0, maxWidth: maxWidth, measure: measure) }
    }

    static func transformed(_ text: String, _ transform: String) -> String {
        switch transform {
        case "uppercase": return text.uppercased()
        case "lowercase": return text.lowercased()
        case "capitalize":
            var atWordStart = true
            var result = ""
            for character in text {
                result += atWordStart ? character.uppercased() : String(character)
                atWordStart = character.isWhitespace
            }
            return result
        default: return text
        }
    }

    /// Greedy wrap at spaces. A word wider than `maxWidth` stays whole on its own line. Spaces at a break
    /// are dropped, so trailing spaces never count toward the width.
    static func wrap(_ paragraph: String, maxWidth: CGFloat, measure: (String) -> CGFloat) -> [String] {
        var lines: [String] = []
        var current = ""
        for word in paragraph.split(separator: " ") {
            let candidate = current.isEmpty ? String(word) : current + " " + word
            if current.isEmpty || measure(candidate) <= maxWidth {
                current = candidate
            } else {
                lines.append(current)
                current = String(word)
            }
        }
        lines.append(current)
        return lines
    }

    /// The box the glyphs can touch, in raster pixels (x right, y down from the top edge), as
    /// (minX, minY, maxX, maxY). It is padded for overhangs (italics, swashes, tracking), so it is safe
    /// to limit later passes to it. nil when the text is empty.
    static func bounds(_ spec: TextSpec, width: Int, height: Int, designHeight: Float = 0) -> (Int, Int, Int, Int)? {
        guard !spec.text.isEmpty else { return nil }
        return box(of: layout(spec, width: width, height: height, designHeight: designHeight), width: width, height: height)
    }

    /// The padded glyph box of `laid` (see `bounds`).
    private static func box(of laid: Layout, width: Int, height: Int) -> (Int, Int, Int, Int)? {
        var minX = CGFloat.greatestFiniteMagnitude, maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude, maxY = -CGFloat.greatestFiniteMagnitude
        for entry in laid.lines {
            minX = min(minX, entry.x)
            maxX = max(maxX, entry.x + entry.width)
            minY = min(minY, entry.baseline - laid.descent)
            maxY = max(maxY, entry.baseline + laid.ascent)
        }
        let pad = laid.size * 0.35 + abs(laid.tracking) + 4
        let x0 = max(Int((minX - pad).rounded(.down)), 0), x1 = min(Int((maxX + pad).rounded(.up)), width)
        // Core Graphics y counts from the bottom: flip to rows from the top.
        let y0 = max(Int((CGFloat(height) - (maxY + pad)).rounded(.down)), 0)
        let y1 = min(Int((CGFloat(height) - (minY - pad)).rounded(.up)), height)
        guard x1 > x0, y1 > y0 else { return nil }
        return (x0, y0, x1, y1)
    }

    /// `designHeight` is the canvas height in pixels (0 = unknown). Automatic optical size follows the size at
    /// the canvas height, not the render size, so a 4K export or a supersample draws the same glyph shapes.
    /// Glyph coverage is shaped once here (the raster is cached), then the colour and its alpha are applied.
    /// `shapeEdges` false keeps the plain Core Graphics coverage (for tests).
    static func bytes(_ spec: TextSpec, width: Int, height: Int, designHeight: Float = 0, shapeEdges: Bool = true) -> [UInt8]? {
        let rowBytes = width * 4
        // memset, not `Array(repeating:count:)`: a Debug build fills that one element at a time.
        let byteCount = rowBytes * height
        var bytes = [UInt8](unsafeUninitializedCapacity: byteCount) { buffer, count in
            if let base = buffer.baseAddress { memset(base, 0, byteCount) }
            count = byteCount
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        // Font smoothing thickens stems; the web canvas raster does not.
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
        let laid = layout(spec, width: width, height: height, designHeight: designHeight)
        for entry in laid.lines {
            context.textPosition = CGPoint(x: entry.x, y: entry.baseline)
            CTLineDraw(entry.line, context)
        }
        // The glyphs were drawn opaque, so the alpha channel is the coverage. Shape it, then apply the colour
        // and its alpha. The colour is written from the exact encoded values, premultiplied (I-REN-7).
        let table = pixelTable(spec, shapeEdges: shapeEdges)
        if let box = box(of: laid, width: width, height: height) { apply(table, to: &bytes, width: width, box: box) }
        return bytes
    }

    /// One packed RGBA pixel (premultiplied, sRGB-encoded) for each coverage value 0...255.
    private static func pixelTable(_ spec: TextSpec, shapeEdges: Bool) -> [UInt32] {
        let rgb = SIMD3(spec.color.x, spec.color.y, spec.color.z)
        let encoded = [spec.color.x, spec.color.y, spec.color.z].map { WorkingColor.linearToSRGB($0) }
        let colorAlpha = min(max(spec.color.w, 0), 1)
        var packed = [UInt32](repeating: 0, count: 256)
        for value in 1..<256 {
            let coverage = Float(value) / 255
            let alpha = (shapeEdges ? shapeCoverage(coverage, rgb: rgb) : coverage) * colorAlpha
            var pixel = UInt32(UInt8(min(max((alpha * 255).rounded(), 0), 255))) << 24
            for channel in 0..<3 {
                pixel |= UInt32(UInt8(min(max((encoded[channel] * alpha * 255).rounded(), 0), 255))) << (8 * UInt32(channel))
            }
            packed[value] = pixel
        }
        return packed
    }

    /// Replaces each covered pixel of `box` (only the glyph box can hold coverage) with its table entry.
    /// Raw pointers and `while` loops, no generic iterators: the Debug build of the app runs this code too,
    /// and a per-channel loop there cost about 0.3 s per text raster, which froze the live preview while a
    /// text prop animated.
    private static func apply(_ table: [UInt32], to bytes: inout [UInt8], width: Int, box: (Int, Int, Int, Int)) {
        let (x0, y0, x1, y1) = box
        bytes.withUnsafeMutableBytes { raw in
            guard let start = raw.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return }
            table.withUnsafeBufferPointer { lut in
                guard let entries = lut.baseAddress else { return }
                var row = y0
                while row < y1 {
                    var pointer = start + row * width + x0
                    let end = start + row * width + x1
                    while pointer < end {
                        let value = pointer.pointee >> 24
                        if value != 0 { pointer.pointee = entries[Int(value)] }
                        pointer += 1
                    }
                    row += 1
                }
            }
        }
    }
}
