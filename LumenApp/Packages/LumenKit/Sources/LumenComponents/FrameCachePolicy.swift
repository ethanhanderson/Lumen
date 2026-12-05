import Foundation

/// How large the cached picture of each frame is (I-APP-PAGE-3). Pure, so a test can check it.
public enum FrameCachePolicy {
    public struct Request: Equatable, Sendable {
        public var sceneID: String
        public var nativeWidth: Int
        public var nativeHeight: Int
        /// The frame's size on screen in pixels (view points times the backing scale). 0 when it is off screen.
        public var screenWidth: Double
        public var screenHeight: Double
        public var isFocused: Bool
        /// View points from the view centre to the centre of the frame. It orders the renders.
        public var distanceFromCenter: Double

        public init(sceneID: String, nativeWidth: Int, nativeHeight: Int, screenWidth: Double, screenHeight: Double, isFocused: Bool, distanceFromCenter: Double) {
            self.sceneID = sceneID
            self.nativeWidth = nativeWidth
            self.nativeHeight = nativeHeight
            self.screenWidth = screenWidth
            self.screenHeight = screenHeight
            self.isFocused = isFocused
            self.distanceFromCenter = distanceFromCenter
        }
    }

    public struct PixelSize: Equatable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Scene id -> the pixel size of its cached texture. A scene that is not in the map has no texture.
        public var sizes: [String: PixelSize]
        /// The scene ids of `sizes` in the order to render them: the focused frame first, then frames on screen by
        /// rising `distanceFromCenter`, then frames off screen by rising `distanceFromCenter` (a tie keeps the input
        /// order). A frame with no texture is not listed.
        public var order: [String]
        /// True only when the sum is still above `budgetBytes` after every reduction (see `plan`).
        public var overBudget: Bool

        public init(sizes: [String: PixelSize], order: [String], overBudget: Bool = false) {
            self.sizes = sizes
            self.order = order
            self.overBudget = overBudget
        }
    }

    /// One texture that the cache holds.
    public struct CachedFrame: Equatable, Sendable {
        public var width: Int
        public var height: Int
        /// The scene digest of the document that the texture shows.
        public var digest: String

        public init(width: Int, height: Int, digest: String) {
            self.width = width
            self.height = height
            self.digest = digest
        }
    }

    /// Chooses a texture size for each frame within a memory budget (I-APP-PAGE-3).
    /// - Ensures (a): the focused frame gets its on-screen pixel size, capped at native times `maxOversample`: scaled down
    ///   keeping the aspect so that neither side exceeds native times `maxOversample`. It never shrinks for the budget.
    /// - Ensures (b): a frame on screen: let `s = max(screenWidth / nativeWidth, screenHeight / nativeHeight)`. With `s >= 1`
    ///   the size is native. Else it is native divided by the largest `d` in 1, 2, 4, 8, 16, 32, 64 with `1 / d >= s`
    ///   (so the texture is at least as large as the frame on screen, when `d` allows).
    /// - Ensures (c): a frame off screen (`screenWidth == 0` or `screenHeight == 0`) gets native / 8, only while the budget allows.
    /// - Ensures (d): the cost is the sum of `width * height * bytesPerPixel` (times 4/3 for a frame that is not focused: its
    ///   mip levels). When the sum is above `budgetBytes`: first drop the textures of frames off screen, in reverse `order`;
    ///   then step frames on screen to the next larger `d`, the frame with the largest texture first, until `d == 64`. If the
    ///   sum is still above the budget the plan is returned as it is and `overBudget` is true. `overBudget` is true only then.
    /// - Ensures (e): every size is rounded up to whole pixels and is at least 1 x 1.
    /// - Ensures: `order` lists the focused frame first, then frames on screen, then frames off screen, each group by rising
    ///   `distanceFromCenter`; equal distances keep the order of `requests`.
    /// - Ensures: a non-finite `screenWidth` or `screenHeight` counts as 0 (the frame is off screen, or its texture is the native
    ///   size when focused) and a non-finite `distanceFromCenter` as `.greatestFiniteMagnitude`; it never traps.
    public static func plan(_ requests: [Request], budgetBytes: Int, bytesPerPixel: Int, maxOversample: Double) -> Plan {
        var entries = requests.enumerated().map { Entry(index: $0.offset, request: $0.element) }
        func total() -> Double { entries.reduce(0) { $0 + $1.cost(bytesPerPixel: bytesPerPixel) } }
        for position in entries.indices where entries[position].request.isFocused {
            entries[position].focusedSize = focusedSize(entries[position].request, maxOversample: maxOversample)
        }
        let budget = Double(budgetBytes)
        // (d), first: drop the textures of frames off screen, the last in `order` first.
        let offScreen = ordered(entries).filter { entries[$0].group == 2 }
        for position in offScreen.reversed() where total() > budget {
            entries[position].isDropped = true
        }
        // (d), then: step frames on screen to the next larger d, the largest texture first.
        while total() > budget, let next = steppable(entries) {
            entries[next].divisor *= 2
        }
        let order = ordered(entries).filter { !entries[$0].isDropped }
        var sizes: [String: PixelSize] = [:]
        for position in order { sizes[entries[position].request.sceneID] = entries[position].size }
        return Plan(sizes: sizes, order: order.map { entries[$0].request.sceneID }, overBudget: total() > budget)
    }

    /// The scene ids that need a render: the I-APP-PAGE-4 rule in a form a test can check.
    /// - Ensures: the ids of `plan.order`, in that order, whose cached frame is missing from `cached`, has another digest
    ///   than `digests[id]` (also when `digests` has no entry), or is SMALLER than planned (width or height below the planned
    ///   size), or is more than twice as wide or twice as high as planned (`evictable` frees it, so it is rendered at the planned
    ///   size). A cached texture that is larger than planned by no more than twice on both sides is kept: no render.
    public static func stale(_ plan: Plan, cached: [String: CachedFrame], digests: [String: String]) -> [String] {
        plan.order.filter { id in
            guard let planned = plan.sizes[id] else { return false }
            guard let frame = cached[id], frame.digest == digests[id] else { return true }
            return frame.width < planned.width || frame.height < planned.height || isOversized(frame, planned)
        }
    }

    /// The cached scene ids that the cache frees, sorted: a scene that is not in `plan.sizes`, or whose cached texture is more
    /// than twice as wide or twice as high as planned (a texture that large is replaced by a render at the planned size: `stale`
    /// lists it too).
    /// - Ensures: the ids are in `cached` and sorted by `<`; a cached texture of at most twice the planned size on both sides is kept.
    public static func evictable(_ plan: Plan, cached: [String: CachedFrame]) -> [String] {
        cached.filter { id, frame in
            guard let planned = plan.sizes[id] else { return true }
            return isOversized(frame, planned)
        }.keys.sorted()
    }

    private static func isOversized(_ frame: CachedFrame, _ planned: PixelSize) -> Bool {
        frame.width > 2 * planned.width || frame.height > 2 * planned.height
    }

    // MARK: helpers

    /// The working state of one request while a plan is built.
    private struct Entry {
        var index: Int
        var request: Request
        /// 0: focused, 1: on screen, 2: off screen.
        var group: Int
        var divisor: Int
        var focusedSize: PixelSize?
        var isDropped = false

        init(index: Int, request: Request) {
            self.index = index
            var request = request
            if !request.screenWidth.isFinite { request.screenWidth = 0 }
            if !request.screenHeight.isFinite { request.screenHeight = 0 }
            if !request.distanceFromCenter.isFinite { request.distanceFromCenter = .greatestFiniteMagnitude }
            self.request = request
            let onScreen = request.screenWidth > 0 && request.screenHeight > 0
            group = request.isFocused ? 0 : (onScreen ? 1 : 2)
            divisor = group == 1 ? onScreenDivisor(request) : 8
        }

        var size: PixelSize {
            if let focusedSize { return focusedSize }
            return PixelSize(width: roundedUp(Double(request.nativeWidth) / Double(divisor)),
                             height: roundedUp(Double(request.nativeHeight) / Double(divisor)))
        }

        func cost(bytesPerPixel: Int) -> Double {
            if isDropped { return 0 }
            let bytes = Double(size.width) * Double(size.height) * Double(bytesPerPixel)
            return request.isFocused ? bytes : bytes * 4 / 3
        }
    }

    private static let maxDivisor = 64

    /// Whole pixels, at least 1. The small bias keeps a float product such as 480.00000000000006 from rounding to 481.
    private static func roundedUp(_ value: Double) -> Int {
        max(1, Int((value - 1e-6).rounded(.up)))
    }

    /// The largest d in 1, 2, 4 ... 64 with `1 / d >= s`; 64 when even that is too large.
    private static func onScreenDivisor(_ request: Request) -> Int {
        let scale = max(request.screenWidth / Double(max(request.nativeWidth, 1)), request.screenHeight / Double(max(request.nativeHeight, 1)))
        var divisor = 1
        while divisor < maxDivisor, 1 / Double(divisor * 2) >= scale { divisor *= 2 }
        return scale >= 1 ? 1 : divisor
    }

    private static func focusedSize(_ request: Request, maxOversample: Double) -> PixelSize {
        let limitWidth = Double(request.nativeWidth) * maxOversample
        let limitHeight = Double(request.nativeHeight) * maxOversample
        var width = request.screenWidth
        var height = request.screenHeight
        if !(width > 0 && height > 0) {
            width = Double(request.nativeWidth)
            height = Double(request.nativeHeight)
        }
        if width > limitWidth || height > limitHeight {
            let factor = min(limitWidth / width, limitHeight / height)
            width = min(width * factor, limitWidth)
            height = min(height * factor, limitHeight)
        }
        return PixelSize(width: roundedUp(width), height: roundedUp(height))
    }

    /// Positions of `entries` in render order: focused, on screen, off screen; each by rising distance, then input order.
    private static func ordered(_ entries: [Entry]) -> [Int] {
        entries.indices.sorted { left, right in
            let first = entries[left]
            let second = entries[right]
            if first.group != second.group { return first.group < second.group }
            if first.request.distanceFromCenter != second.request.distanceFromCenter {
                return first.request.distanceFromCenter < second.request.distanceFromCenter
            }
            return first.index < second.index
        }
    }

    /// The frame on screen, below the largest divisor, with the largest texture (the first one among equals).
    private static func steppable(_ entries: [Entry]) -> Int? {
        var best: Int?
        var bestArea = 0
        for position in entries.indices {
            let entry = entries[position]
            guard entry.group == 1, !entry.isDropped, entry.divisor < maxDivisor else { continue }
            let area = entry.size.width * entry.size.height
            if best == nil || area > bestArea {
                best = position
                bestArea = area
            }
        }
        return best
    }
}
