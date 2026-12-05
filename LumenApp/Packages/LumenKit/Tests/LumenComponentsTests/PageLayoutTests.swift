import Foundation
import Testing

@testable import LumenComponents

// Contract tests for `PageLayout` and `FrameRect` (I-APP-PAGE-1). Written from the `///` contracts only.
// A page layout is always computed: `PageLayout.automatic(_:aspect:)`. Nothing stores a place.

private func uniform(_ count: Int, _ width: Int, _ height: Int) -> [FrameSize] {
    (0..<count).map { FrameSize(sceneID: "s\($0)", width: width, height: height) }
}

struct SizeTable: Sendable, CustomTestStringConvertible {
    var name: String
    var sizes: [FrameSize]
    var isUniform: Bool
    var testDescription: String { name }
}

/// The scene canvas sizes of the shipped pages.
let sizeTables: [SizeTable] = [
    SizeTable(name: "41 x 1920x1080", sizes: uniform(41, 1920, 1080), isUniform: true),
    SizeTable(name: "39 x 2160x2160", sizes: uniform(39, 2160, 2160), isUniform: true),
    SizeTable(name: "4 x 1920x1080", sizes: uniform(4, 1920, 1080), isUniform: true),
    SizeTable(name: "mixed A", sizes: [
        FrameSize(sceneID: "a0", width: 1500, height: 500), FrameSize(sceneID: "a1", width: 2560, height: 1440),
        FrameSize(sceneID: "a2", width: 2880, height: 400), FrameSize(sceneID: "a3", width: 3600, height: 600),
        FrameSize(sceneID: "a4", width: 851, height: 315)
    ], isUniform: false),
    SizeTable(name: "mixed B", sizes: [
        FrameSize(sceneID: "b0", width: 1200, height: 1200), FrameSize(sceneID: "b1", width: 700, height: 1000),
        FrameSize(sceneID: "b2", width: 736, height: 919), FrameSize(sceneID: "b3", width: 964, height: 1200)
    ], isUniform: false),
    SizeTable(name: "one frame", sizes: uniform(1, 1920, 1080), isUniform: true),
    SizeTable(name: "no frame", sizes: [], isUniform: true)
]

let testAspects: [Double] = [0.6, 1.0, 1.6, 2.4]

struct LayoutCase: Sendable, CustomTestStringConvertible {
    var table: SizeTable
    var aspect: Double
    var testDescription: String { "\(table.name) at \(aspect)" }
}

let layoutCases: [LayoutCase] = sizeTables.flatMap { table in testAspects.map { LayoutCase(table: table, aspect: $0) } }

private func anyOverlap(_ frames: [PageFrame]) -> Bool {
    !PageLayout.overlaps(in: frames).isEmpty
}

/// The scale at which `bounds` fit into a view of `aspect` (width / height of 1 high): the largest scale that keeps the bounds inside.
private func fittedScale(width: Double, height: Double, aspect: Double) -> Double {
    min(aspect / width, 1 / height)
}

private func fittedScale(of frames: [PageFrame], aspect: Double) -> Double {
    guard let bounds = PageLayout.bounds(of: frames) else { return 0 }
    return fittedScale(width: bounds.width, height: bounds.height, aspect: aspect)
}

/// The number of frames in the first row.
private func columns(of frames: [PageFrame]) -> Int {
    frames.filter { $0.rect.y == 0 }.count
}

/// The lower middle value of the sorted values.
private func lowerMedian(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted[(sorted.count - 1) / 2]
}

/// The fitted scale of `count` same-size frames in `columns` columns, from the gap constants.
private func gridScale(count: Int, columns: Int, width: Double, height: Double, aspect: Double) -> Double {
    let cols = Double(min(columns, count))
    let rows = Double((count + columns - 1) / columns)
    let totalWidth = cols * width + (cols - 1) * PageLayout.columnGap * width
    let totalHeight = rows * height + (rows - 1) * PageLayout.rowGap * height
    return fittedScale(width: totalWidth, height: totalHeight, aspect: aspect)
}

@Suite("PageLayout and FrameRect: contracts")
struct PageLayoutTests {
    @Test("I-APP-PAGE-1: automatic keeps scene order and sizes, starts at (0,0), has no overlap, is deterministic", arguments: layoutCases)
    func automaticPlacesEveryFrameWithoutOverlap(layout: LayoutCase) {
        let sizes = layout.table.sizes
        let frames = PageLayout.automatic(sizes, aspect: layout.aspect)
        #expect(frames.map(\.sceneID) == sizes.map(\.sceneID))
        #expect(frames.map(\.rect.width) == sizes.map { Double($0.width) })
        #expect(frames.map(\.rect.height) == sizes.map { Double($0.height) })
        if let first = frames.first {
            #expect(first.rect.x == 0 && first.rect.y == 0)
        }
        #expect(!anyOverlap(frames))
        #expect(PageLayout.automatic(sizes, aspect: layout.aspect) == frames)
    }

    @Test("automatic: reading order, each frame is right of the one before in its row, or at the start of a row below", arguments: layoutCases)
    func automaticIsInReadingOrder(layout: LayoutCase) {
        let frames = PageLayout.automatic(layout.table.sizes, aspect: layout.aspect)
        for (before, after) in zip(frames, frames.dropFirst()) {
            let sameRow = after.rect.y == before.rect.y && after.rect.x >= before.rect.maxX
            let nextRow = after.rect.x == 0 && after.rect.y >= before.rect.maxY
            #expect(sameRow || nextRow)
        }
    }

    @Test("automatic, same-size frames: no other column count fits the view better", arguments: layoutCases.filter { $0.table.isUniform && !$0.table.sizes.isEmpty })
    func automaticGridHasTheBestScale(layout: LayoutCase) {
        let sizes = layout.table.sizes
        let frames = PageLayout.automatic(sizes, aspect: layout.aspect)
        let count = sizes.count
        let width = Double(sizes[0].width)
        let height = Double(sizes[0].height)
        let used = columns(of: frames)
        let actual = fittedScale(of: frames, aspect: layout.aspect)
        #expect(used >= 1 && used <= count)
        #expect(abs(actual - gridScale(count: count, columns: used, width: width, height: height, aspect: layout.aspect)) <= actual * 1e-9)
        for other in 1...count {
            #expect(actual >= gridScale(count: count, columns: other, width: width, height: height, aspect: layout.aspect) * (1 - 1e-9))
        }
    }

    @Test("automatic, mixed sizes: the layout fits the view at least as well as one column and as one row",
          arguments: layoutCases.filter { !$0.table.isUniform && !$0.table.sizes.isEmpty })
    func automaticMixedBeatsTheExtremes(layout: LayoutCase) {
        let sizes = layout.table.sizes
        let widths = sizes.map { Double($0.width) }
        let heights = sizes.map { Double($0.height) }
        let columnGap = PageLayout.columnGap * lowerMedian(widths)
        let rowGap = PageLayout.rowGap * lowerMedian(heights)
        let count = Double(sizes.count)
        let oneColumn = fittedScale(width: widths.max() ?? 1, height: heights.reduce(0, +) + (count - 1) * rowGap, aspect: layout.aspect)
        let oneRow = fittedScale(width: widths.reduce(0, +) + (count - 1) * columnGap, height: heights.max() ?? 1, aspect: layout.aspect)
        let actual = fittedScale(of: PageLayout.automatic(sizes, aspect: layout.aspect), aspect: layout.aspect)
        #expect(actual >= oneColumn * (1 - 1e-9))
        #expect(actual >= oneRow * (1 - 1e-9))
    }

    @Test("automatic: a wider view never gives fewer columns", arguments: sizeTables.filter { !$0.sizes.isEmpty })
    func aWiderViewGivesAtLeastAsManyColumns(table: SizeTable) {
        let counts = testAspects.map { columns(of: PageLayout.automatic(table.sizes, aspect: $0)) }
        #expect(counts == counts.sorted())
    }

    @Test("automatic: the 5 social sizes at the default aspect are not one column")
    func socialSizesAreNotOneColumn() throws {
        let table = try #require(sizeTables.first { $0.name == "mixed A" })
        let frames = PageLayout.automatic(table.sizes, aspect: PageLayout.defaultAspect)
        #expect(columns(of: frames) > 1)
        #expect(Set(frames.map(\.rect.y)).count < frames.count)
    }

    @Test("automatic: 41 frames of 1920x1080 in a view of 1.6 form a grid of more than one column and one row")
    func fortyOneFramesFormAGrid() {
        let frames = PageLayout.automatic(uniform(41, 1920, 1080), aspect: 1.6)
        let used = columns(of: frames)
        #expect(used > 1 && used < 41)
        #expect(Set(frames.map(\.rect.y)).count == (41 + used - 1) / used)
    }

    @Test("automatic: an aspect that is not finite or not above 0 counts as the default aspect", arguments: [0.0, -1.0, Double.nan, Double.infinity, -Double.infinity])
    func badAspectCountsAsTheDefault(aspect: Double) {
        for table in sizeTables {
            #expect(PageLayout.automatic(table.sizes, aspect: aspect) == PageLayout.automatic(table.sizes, aspect: PageLayout.defaultAspect))
        }
    }

    @Test("automatic: no frame gives no frame")
    func noFrameGivesNoFrame() {
        #expect(PageLayout.automatic([], aspect: 1.6).isEmpty)
    }

    @Test("bounds: the smallest rectangle that holds every frame; nil for none")
    func boundsHoldEveryFrame() {
        #expect(PageLayout.bounds(of: []) == nil)
        let frames = [
            PageFrame(sceneID: "a", rect: FrameRect(x: -100, y: 20, width: 300, height: 100)),
            PageFrame(sceneID: "b", rect: FrameRect(x: 500, y: -40, width: 100, height: 100))
        ]
        #expect(PageLayout.bounds(of: frames) == FrameRect(x: -100, y: -40, width: 700, height: 160))
        #expect(PageLayout.bounds(of: [frames[0]]) == frames[0].rect)
    }

    @Test("overlaps lists each overlapping pair once, in frame order; touching edges are not listed")
    func overlapsListsEachPairOnce() {
        func frame(_ id: String, _ x: Double, _ y: Double) -> PageFrame {
            PageFrame(sceneID: id, rect: FrameRect(x: x, y: y, width: 100, height: 100))
        }
        let frames = [frame("A", 0, 0), frame("B", 50, 50), frame("C", 120, 60), frame("D", 0, 0), frame("E", -100, 0)]
        let pairs = PageLayout.overlaps(in: frames).map { "\($0.0)|\($0.1)" }
        #expect(pairs == ["A|B", "A|D", "B|C", "B|D"])
        #expect(PageLayout.overlaps(in: []).isEmpty)
    }

    @Test("frame(atX:y:in:) returns the last frame that contains the point, nil in a gap")
    func frameAtPointIsTheTopOne() {
        let frames = [
            PageFrame(sceneID: "under", rect: FrameRect(x: 0, y: 0, width: 100, height: 100)),
            PageFrame(sceneID: "over", rect: FrameRect(x: 50, y: 50, width: 100, height: 100)),
            PageFrame(sceneID: "far", rect: FrameRect(x: 500, y: 0, width: 100, height: 100))
        ]
        #expect(PageLayout.frame(atX: 25, y: 25, in: frames) == "under")
        #expect(PageLayout.frame(atX: 75, y: 75, in: frames) == "over")
        #expect(PageLayout.frame(atX: 120, y: 120, in: frames) == "over")
        #expect(PageLayout.frame(atX: 550, y: 50, in: frames) == "far")
        #expect(PageLayout.frame(atX: 300, y: 50, in: frames) == nil)
        #expect(PageLayout.frame(atX: 25, y: 25, in: []) == nil)
    }

    @Test("FrameRect.overlaps: shared area only; touching edges do not count; symmetric")
    func rectOverlapRules() {
        let base = FrameRect(x: 0, y: 0, width: 100, height: 100)
        let cases: [(FrameRect, Bool)] = [
            (FrameRect(x: 100, y: 0, width: 50, height: 100), false),
            (FrameRect(x: 0, y: 100, width: 100, height: 50), false),
            (FrameRect(x: 100, y: 100, width: 50, height: 50), false),
            (FrameRect(x: 99, y: 0, width: 50, height: 100), true),
            (FrameRect(x: 25, y: 25, width: 10, height: 10), true),
            (FrameRect(x: 0, y: 0, width: 100, height: 100), true),
            (FrameRect(x: -50, y: -50, width: 400, height: 400), true),
            (FrameRect(x: 300, y: 300, width: 10, height: 10), false)
        ]
        for (other, expected) in cases {
            #expect(base.overlaps(other) == expected)
            #expect(other.overlaps(base) == expected)
        }
    }

    @Test("automatic, mixed sizes with an even count: the median is the LOWER middle value")
    func automaticMixedEvenCountUsesTheLowerMedian() {
        // Widths 1000, 1000, 3000, 3000 and one height: the lower median width is 1000, so the column gap is 80 and the row gap is 160.
        // The upper median (3000) would give a gap of 240.
        let sizes = [
            FrameSize(sceneID: "w0", width: 1000, height: 1000), FrameSize(sceneID: "w1", width: 1000, height: 1000),
            FrameSize(sceneID: "w2", width: 3000, height: 1000), FrameSize(sceneID: "w3", width: 3000, height: 1000)
        ]
        let frames = PageLayout.automatic(sizes, aspect: 1.6)
        #expect(frames[0].rect == FrameRect(x: 0, y: 0, width: 1000, height: 1000))
        #expect(frames[1].rect == FrameRect(x: 1080, y: 0, width: 1000, height: 1000))
        #expect(frames[2].rect == FrameRect(x: 0, y: 1160, width: 3000, height: 1000))
        #expect(frames[3].rect == FrameRect(x: 0, y: 2320, width: 3000, height: 1000))
    }

    @Test("automatic, mixed sizes: the frames of a row are top-aligned and a row is as high as its tallest frame")
    func rowsAreTopAlignedAndAsHighAsTheTallestFrame() {
        let sizes = [
            FrameSize(sceneID: "a", width: 1000, height: 400), FrameSize(sceneID: "b", width: 1000, height: 900),
            FrameSize(sceneID: "c", width: 1000, height: 500), FrameSize(sceneID: "d", width: 1000, height: 500)
        ]
        // Lower median height 500: the column gap is 80 and the row gap is 80. A very wide view gives one row, top-aligned.
        #expect(PageLayout.automatic(sizes, aspect: 1000).map(\.rect.y) == [0, 0, 0, 0])
        #expect(PageLayout.automatic(sizes, aspect: 1000).map(\.rect.x) == [0, 1080, 2160, 3240])
        // A very narrow view gives one column: each row is as high as its frame, plus the row gap.
        #expect(PageLayout.automatic(sizes, aspect: 0.01).map(\.rect.y) == [0, 480, 1460, 2040])
    }

    @Test("a frame with a non-positive width or height counts as 1 x 1")
    func nonPositiveSizesCountAsOne() {
        let sizes = [FrameSize(sceneID: "a", width: 0, height: 1080), FrameSize(sceneID: "b", width: -5, height: -5), FrameSize(sceneID: "c", width: 1920, height: 0)]
        let frames = PageLayout.automatic(sizes, aspect: 1.6)
        #expect(frames.count == 3)
        #expect(frames[0].rect.width == 1 && frames[0].rect.height == 1080)
        #expect(frames[1].rect.width == 1 && frames[1].rect.height == 1)
        #expect(frames[2].rect.width == 1920 && frames[2].rect.height == 1)
        #expect(PageLayout.overlaps(in: frames).isEmpty)
    }

    @Test("FrameRect.contains: left and top edges are inside; right and bottom edges are outside")
    func containsOnEachEdge() {
        let rect = FrameRect(x: 10, y: 20, width: 100, height: 50)
        #expect(rect.contains(x: 10, y: 20))
        #expect(rect.contains(x: 10, y: 69.999))
        #expect(rect.contains(x: 109.999, y: 20))
        #expect(!rect.contains(x: 110, y: 30))
        #expect(!rect.contains(x: 50, y: 70))
        #expect(!rect.contains(x: 110, y: 70))
        #expect(!rect.contains(x: 9.999, y: 30))
        #expect(!rect.contains(x: 50, y: 19.999))
    }
}
