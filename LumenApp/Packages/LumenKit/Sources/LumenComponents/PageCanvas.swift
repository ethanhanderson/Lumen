import Foundation

// A design file (a library) has pages (its categories). A page is a canvas of frames; a frame is one scene
// at a computed place on the page (`PageLayout.automatic`; no place is stored). Units are scene pixels: a frame is as wide and high as its scene canvas.
// The model follows the Claude Design canvas index: pages, one frame rectangle per board, a draw order,
// and a launch view (the whole canvas, or one focused frame).

/// A rectangle on a page, or in a view. `y` grows downward.
public struct FrameRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    /// True when the two rectangles share an area larger than zero. Touching edges do not count.
    public func overlaps(_ other: FrameRect) -> Bool {
        guard width > 0, height > 0, other.width > 0, other.height > 0 else { return false }
        return x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }

    /// The left and top edges count as inside; the right and bottom edges do not.
    public func contains(x pointX: Double, y pointY: Double) -> Bool {
        pointX >= x && pointX < maxX && pointY >= y && pointY < maxY
    }
}

/// The size of one scene canvas, as the layout needs it.
public struct FrameSize: Equatable, Sendable {
    public var sceneID: String
    public var width: Int
    public var height: Int

    public init(sceneID: String, width: Int, height: Int) {
        self.sceneID = sceneID
        self.width = width
        self.height = height
    }
}

/// One frame of a page: a scene and its computed rectangle (`PageLayout.automatic`). Nothing stores a rectangle.
public struct PageFrame: Equatable, Sendable, Identifiable {
    public var sceneID: String
    public var rect: FrameRect

    public init(sceneID: String, rect: FrameRect) {
        self.sceneID = sceneID
        self.rect = rect
    }

    public var id: String { sceneID }
}


/// How a view shows a page: `scale` view points per page unit, and the page point at the view's top-left corner.
public struct CanvasViewport: Codable, Equatable, Sendable {
    public static let minScale = 0.01
    public static let maxScale = 8.0

    public var scale: Double
    public var originX: Double
    public var originY: Double

    /// - Ensures: `scale` is clamped into `minScale...maxScale`; a value that is not finite is replaced: `scale` by 1, an origin by 0.
    public init(scale: Double, originX: Double, originY: Double) {
        self.scale = scale.isFinite ? min(max(scale, Self.minScale), Self.maxScale) : 1
        self.originX = originX.isFinite ? originX : 0
        self.originY = originY.isFinite ? originY : 0
    }

    /// Decodes a viewport.
    /// - Ensures: `scale` is clamped into `minScale...maxScale`; when any of the three values is not finite, the result is
    ///   scale 1 at origin (0, 0).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scale = try container.decode(Double.self, forKey: .scale)
        let originX = try container.decode(Double.self, forKey: .originX)
        let originY = try container.decode(Double.self, forKey: .originY)
        guard scale.isFinite, originX.isFinite, originY.isFinite else {
            self.init(scale: 1, originX: 0, originY: 0)
            return
        }
        self.init(scale: min(max(scale, Self.minScale), Self.maxScale), originX: originX, originY: originY)
    }

    private enum CodingKeys: String, CodingKey { case scale, originX, originY }

    /// The viewport that shows all of `bounds` centred in a view, with `padding` view points free on each side.
    /// - Ensures: a view smaller than `2 * padding` in a direction is treated as `2 * padding + 1` in that direction; every
    ///   field of the result is finite, also for a zero-size view or a zero-size `bounds`.
    /// - Ensures: `scale` is the largest value in `minScale...maxScale` at which `bounds` fits; it is never above 1
    ///   when `capAtNativeSize` is true (a frame is not drawn larger than its scene).
    /// - Ensures: `bounds` with zero width or height gives scale 1 (or `maxScale` without the cap) with its point centred.
    public static func fitting(_ bounds: FrameRect, viewWidth: Double, viewHeight: Double, padding: Double, capAtNativeSize: Bool) -> CanvasViewport {
        let pad = padding.isFinite ? max(padding, 0) : 0
        let width = fittedViewSize(viewWidth, padding: pad)
        let height = fittedViewSize(viewHeight, padding: pad)
        let hasArea = bounds.width.isFinite && bounds.height.isFinite && bounds.width > 0 && bounds.height > 0
        var scale = capAtNativeSize ? 1.0 : maxScale
        if hasArea {
            scale = min((width - 2 * pad) / bounds.width, (height - 2 * pad) / bounds.height)
            if capAtNativeSize { scale = min(scale, 1) }
            scale = min(max(scale, minScale), maxScale)
        }
        let centerX = bounds.x.isFinite && bounds.width.isFinite ? bounds.x + bounds.width / 2 : 0
        let centerY = bounds.y.isFinite && bounds.height.isFinite ? bounds.y + bounds.height / 2 : 0
        return CanvasViewport(scale: scale, originX: centerX - width / 2 / scale, originY: centerY - height / 2 / scale)
    }

    private static func fittedViewSize(_ size: Double, padding: Double) -> Double {
        guard size.isFinite else { return 2 * padding + 1 }
        return size < 2 * padding ? 2 * padding + 1 : size
    }

    /// The rectangle of a page rectangle in view points.
    public func viewRect(of rect: FrameRect) -> FrameRect {
        FrameRect(x: (rect.x - originX) * scale, y: (rect.y - originY) * scale, width: rect.width * scale, height: rect.height * scale)
    }

    /// The page point under a view point.
    public func pagePoint(viewX: Double, viewY: Double) -> (x: Double, y: Double) {
        (originX + viewX / scale, originY + viewY / scale)
    }
}

/// What a canvas shows: a whole page, or one frame of it alone.
public enum CanvasView: Codable, Equatable, Sendable {
    /// `<library id>/<category id>`, every frame fitted in the view.
    case page(String)
    /// One frame alone; the scene runs live. `page` is where Escape goes back to.
    case focused(page: String, sceneID: String)

    public var page: String {
        switch self {
        case .page(let key): return key
        case .focused(let key, _): return key
        }
    }

    // One flat object for agents and for the stored view: `{"page": "ncbf/live"}`, or with `"focused": "<scene id>"`.
    private enum CodingKeys: String, CodingKey { case page, focused }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let page = try container.decode(String.self, forKey: .page)
        if let sceneID = try container.decodeIfPresent(String.self, forKey: .focused) {
            self = .focused(page: page, sceneID: sceneID)
        } else {
            self = .page(page)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(page, forKey: .page)
        if case .focused(_, let sceneID) = self {
            try container.encode(sceneID, forKey: .focused)
        }
    }
}
