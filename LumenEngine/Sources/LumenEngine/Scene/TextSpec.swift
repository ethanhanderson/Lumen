import Foundation
import simd

/// Everything a Text layer needs to be drawn. Equal specs draw the same pixels, so it is also the
/// cache key of the raster.
struct TextSpec: Hashable {
    var text: String
    /// Canvas heights when <= 4, otherwise pixels (library convention).
    var fontSize: Float
    /// Working-space (linear P3) RGBA.
    var color: SIMD4<Float>
    var fontFamily: String
    /// Center of the text block in canvas UV (see `baseline` and `anchorX`).
    var center: SIMD2<Float>
    var weight: Double
    /// Variable-font `wdth` axis (CSS `font-stretch` percent: 100 normal, lower condensed). 0 = the font default.
    var fontWidth: Double
    var italic: Bool
    /// Letter spacing in em.
    var tracking: Double
    /// Multiplier of the font size. 0 = "normal": the font's own line height, as a web page uses.
    var lineHeight: Double
    /// Line alignment inside the block: left, center, right.
    var align: String
    /// Extra space between lines, in em, added to the line height.
    var lineSpacing: Double
    /// Fraunces optical size. 0 = automatic (the size in px, like CSS `font-optical-sizing: auto`).
    var opticalSize: Double
    var soft: Double
    var wonk: Double
    /// `center.y` is the baseline of the first line, not the middle of the line box.
    var baseline: Bool
    /// OpenType tabular, lining figures (CSS `font-variant-numeric: tabular-nums lining-nums`): every digit the same width.
    var tabularNumbers: Bool
    /// What `center.x` is: the block's middle ("center"), its left edge or its right edge.
    var anchorX: String
    /// Wrap width as a fraction of the canvas width. 0 = auto: no wrapping, only explicit line breaks.
    var width: Float
    /// Case change applied before layout: none, uppercase, lowercase or capitalize.
    var textTransform: String
    /// The scene's `Fonts/` folder. A font file there wins over the bundled one.
    var fontDirectory: String?

    init(props: Props, fonts: [String: String]) {
        let fontKey = props.string("fontFamily", props.string("font", "Inter"))
        text = props.string("text", props.string("line", "Hello World"))
        fontSize = props.number("fontSize", 0.07)
        color = props.color("color", "#ffffff")
        fontFamily = fonts[fontKey] ?? fontKey
        fontDirectory = props.string("fontDirectory", "").isEmpty ? nil : props.string("fontDirectory", "")
        center = props.vec2("center", SIMD2(0.5, 0.5))
        weight = Double(props.number("fontWeight", 400))
        fontWidth = max(Double(props.number("fontWidth", 0)), 0)
        italic = props.bool("italic", false)
        tracking = Double(props.number("letterSpacing", 0))
        lineHeight = Double(props.number("lineHeight", 0))
        align = props.string("textAlign", "center")
        lineSpacing = Double(props.number("lineSpacing", 0))
        opticalSize = Double(props.number("opticalSize", 0))
        soft = Double(props.number("soft", 0))
        wonk = Double(props.number("wonk", 1))
        tabularNumbers = props.bool("tabularNumbers", false)
        baseline = props.bool("baseline", false)
        anchorX = props.string("anchorX", "center")
        width = max(props.number("width", 0), 0)
        textTransform = props.string("textTransform", "none")
    }
}
