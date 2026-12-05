import Foundation

/// Where frames go on a page. A page layout is always computed from the frame sizes and the shape of the view; nothing stores it
/// (I-APP-PAGE-1: no frame covers another, by construction of `PageLayout.automatic`).
public enum PageLayout {
    /// The gap between two frames in a row, as a part of the median frame width (Claude Design: 80 px at 1000).
    public static let columnGap = 0.08
    /// The gap between two rows, as a part of the median frame height. It leaves room for the frame name.
    public static let rowGap = 0.16
    /// The width / height of the view when no view exists (the store, the CLI, `page.render`).
    public static let defaultAspect = 1.6

    /// The frames of a page, placed in rows for a view of the shape `aspect`.
    /// - Requires: `aspect` is the width / height of the area that shows the page. A value that is not finite or not above 0 counts
    ///   as `defaultAspect`.
    /// - Ensures: one frame for each size, in the order of `sizes`, with the same `sceneID`; no frame overlaps another
    ///   (I-APP-PAGE-1, by construction); the first frame is at (0, 0); frames go left to right, then top to bottom, in order, so
    ///   each frame is right of, or below, the one before. The result depends only on `sizes` and `aspect`.
    /// - Ensures: a frame with a `width` or `height` below 1 counts as 1 x 1.
    /// - Ensures: gaps are `columnGap` of the median width and `rowGap` of the median height; the median of an even count is the
    ///   LOWER middle value (of the sorted widths, and of the sorted heights).
    /// - Ensures (rows): let `k` be a candidate column count in `1...count`. The target row width is `k` median widths plus the
    ///   gaps between them. A row takes frames in order while the next frame still ends inside the target (a row always takes at
    ///   least one frame). Each row is as high as its tallest frame, and the frames of a row are top-aligned. For frames of ONE size
    ///   this is a grid of `k` columns.
    /// - Ensures (one row): one more candidate has no target width: every frame goes in one row.
    /// - Ensures (choice): every `k` is tried, and the layout whose bounds fit a rectangle of `aspect` with the largest scale wins
    ///   (`min(aspect / width, 1 / height)` of the bounds). On equal scale the layout with fewer rows wins, then the smaller `k`.
    /// - Ensures: an empty `sizes` gives no frame.
    public static func automatic(_ sizes: [FrameSize], aspect: Double) -> [PageFrame] {
        guard !sizes.isEmpty else { return [] }
        let boxes = sizes.map { Box(sceneID: $0.sceneID, width: Double(max($0.width, 1)), height: Double(max($0.height, 1))) }
        let shape = (aspect.isFinite && aspect > 0) ? aspect : defaultAspect
        let medianWidth = median(boxes.map(\.width))
        let medianHeight = median(boxes.map(\.height))
        let columnSpace = columnGap * medianWidth
        let rowSpace = rowGap * medianHeight
        var best: Packed?
        // The targets of `1...count` columns, then no target: one row for every frame (a frame that is wider than the median can make
        // the target of `count` columns too narrow for one row).
        let targets = (1...boxes.count).map { Double($0) * medianWidth + Double($0 - 1) * columnSpace } + [Double.infinity]
        for target in targets {
            let candidate = pack(boxes, target: target, columnSpace: columnSpace, rowSpace: rowSpace, aspect: shape)
            if let current = best, !candidate.beats(current) { continue }
            best = candidate
        }
        return best?.frames ?? []
    }

    /// The smallest rectangle that holds every frame. nil for no frame.
    public static func bounds(of frames: [PageFrame]) -> FrameRect? {
        bounds(ofRects: frames.map(\.rect))
    }

    /// The pairs of frames that overlap, by scene id, each pair one time, in frame order.
    public static func overlaps(in frames: [PageFrame]) -> [(String, String)] {
        var pairs: [(String, String)] = []
        for first in frames.indices {
            for second in frames.indices where second > first && frames[first].rect.overlaps(frames[second].rect) {
                pairs.append((frames[first].sceneID, frames[second].sceneID))
            }
        }
        return pairs
    }

    /// The id of the frame under a page point: the LAST frame in `frames` that contains it (the one drawn on top).
    public static func frame(atX x: Double, y: Double, in frames: [PageFrame]) -> String? {
        frames.last { $0.rect.contains(x: x, y: y) }?.sceneID
    }

    // MARK: helpers

    private struct Box {
        var sceneID: String
        var width: Double
        var height: Double
    }

    /// One candidate layout with the numbers that rank it.
    private struct Packed {
        var frames: [PageFrame]
        var rows: Int
        var scale: Double

        /// True when this layout has a larger fitted scale, or an equal one (within 1e-12, relative) and fewer rows.
        func beats(_ other: Packed) -> Bool {
            let tolerance = 1e-12 * max(scale, other.scale)
            if scale > other.scale + tolerance { return true }
            return abs(scale - other.scale) <= tolerance && rows < other.rows
        }
    }

    private static func pack(_ boxes: [Box], target: Double, columnSpace: Double, rowSpace: Double, aspect: Double) -> Packed {
        var frames: [PageFrame] = []
        frames.reserveCapacity(boxes.count)
        var cursorX = 0.0
        var rowY = 0.0
        var rowHeight = 0.0
        var rows = 1
        var widest = 0.0
        for (index, box) in boxes.enumerated() {
            if index > 0, cursorX + box.width > target + target * 1e-9 {
                widest = max(widest, cursorX - columnSpace)
                rowY += rowHeight + rowSpace
                cursorX = 0
                rowHeight = 0
                rows += 1
            }
            frames.append(PageFrame(sceneID: box.sceneID, rect: FrameRect(x: cursorX, y: rowY, width: box.width, height: box.height)))
            cursorX += box.width + columnSpace
            rowHeight = max(rowHeight, box.height)
        }
        widest = max(widest, cursorX - columnSpace)
        let height = rowY + rowHeight
        return Packed(frames: frames, rows: rows, scale: min(aspect / widest, 1 / height))
    }

    private static func bounds(ofRects rects: [FrameRect]) -> FrameRect? {
        guard let first = rects.first else { return nil }
        var minX = first.x
        var minY = first.y
        var maxX = first.maxX
        var maxY = first.maxY
        for rect in rects.dropFirst() {
            minX = min(minX, rect.x)
            minY = min(minY, rect.y)
            maxX = max(maxX, rect.maxX)
            maxY = max(maxY, rect.maxY)
        }
        return FrameRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The lower middle value of the sorted values.
    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[(sorted.count - 1) / 2]
    }
}
