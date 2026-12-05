import Foundation
import Testing

@testable import LumenComponents

// Contract tests for `CanvasViewport`.

struct ViewCase: Sendable, CustomTestStringConvertible {
    var bounds: FrameRect
    var viewWidth: Double
    var viewHeight: Double
    var padding: Double
    var testDescription: String { "\(bounds.width)x\(bounds.height) in \(viewWidth)x\(viewHeight)" }
}

let viewCases: [ViewCase] = [
    ViewCase(bounds: FrameRect(x: 0, y: 0, width: 1920, height: 1080), viewWidth: 1440, viewHeight: 900, padding: 24),
    ViewCase(bounds: FrameRect(x: 0, y: 0, width: 100, height: 100), viewWidth: 1440, viewHeight: 900, padding: 24),
    ViewCase(bounds: FrameRect(x: -500, y: -300, width: 12_000, height: 8000), viewWidth: 800, viewHeight: 600, padding: 40),
    ViewCase(bounds: FrameRect(x: 200, y: 100, width: 3600, height: 600), viewWidth: 390, viewHeight: 844, padding: 16),
    ViewCase(bounds: FrameRect(x: 0, y: 0, width: 8700, height: 6500), viewWidth: 1200, viewHeight: 800, padding: 0)
]

private let eps = 1e-6

@Suite("CanvasViewport: contracts")
struct CanvasViewportTests {
    @Test("fitting shows all of bounds inside the padded view, centred", arguments: viewCases)
    func fittingShowsWholeBoundsCentred(testCase: ViewCase) {
        for cap in [true, false] {
            let viewport = CanvasViewport.fitting(testCase.bounds, viewWidth: testCase.viewWidth,
                                                  viewHeight: testCase.viewHeight, padding: testCase.padding, capAtNativeSize: cap)
            #expect(viewport.scale >= CanvasViewport.minScale && viewport.scale <= CanvasViewport.maxScale)
            let shown = viewport.viewRect(of: testCase.bounds)
            let pad = testCase.padding
            #expect(shown.x >= pad - eps && shown.y >= pad - eps)
            #expect(shown.maxX <= testCase.viewWidth - pad + eps && shown.maxY <= testCase.viewHeight - pad + eps)
            #expect(abs((shown.x + shown.width / 2) - testCase.viewWidth / 2) <= 0.5)
            #expect(abs((shown.y + shown.height / 2) - testCase.viewHeight / 2) <= 0.5)
            let centre = viewport.pagePoint(viewX: testCase.viewWidth / 2, viewY: testCase.viewHeight / 2)
            #expect(abs(centre.x - (testCase.bounds.x + testCase.bounds.width / 2)) <= 0.5 / viewport.scale)
            #expect(abs(centre.y - (testCase.bounds.y + testCase.bounds.height / 2)) <= 0.5 / viewport.scale)
        }
    }

    @Test("fitting: capAtNativeSize keeps scale at or below 1; without it a small page is enlarged to the largest fit")
    func fittingCapAndLargestFit() {
        let small = FrameRect(x: 0, y: 0, width: 200, height: 200)
        let capped = CanvasViewport.fitting(small, viewWidth: 1440, viewHeight: 900, padding: 24, capAtNativeSize: true)
        #expect(capped.scale == 1)
        let free = CanvasViewport.fitting(small, viewWidth: 1440, viewHeight: 900, padding: 24, capAtNativeSize: false)
        #expect(abs(free.scale - (900.0 - 48) / 200) <= eps)

        let large = FrameRect(x: 0, y: 0, width: 4000, height: 2000)
        let largeCapped = CanvasViewport.fitting(large, viewWidth: 1000, viewHeight: 800, padding: 50, capAtNativeSize: true)
        let largeFree = CanvasViewport.fitting(large, viewWidth: 1000, viewHeight: 800, padding: 50, capAtNativeSize: false)
        #expect(abs(largeCapped.scale - 0.225) <= eps)
        #expect(largeCapped == largeFree)

        let huge = FrameRect(x: 0, y: 0, width: 1_000_000, height: 1_000_000)
        let clamped = CanvasViewport.fitting(huge, viewWidth: 800, viewHeight: 600, padding: 10, capAtNativeSize: true)
        #expect(clamped.scale == CanvasViewport.minScale)
    }

    @Test("viewRect and pagePoint are inverse")
    func viewRectAndPagePointAreInverse() {
        let viewport = CanvasViewport(scale: 0.37, originX: -1234.5, originY: 678.25)
        let rect = FrameRect(x: 300, y: -90, width: 1920, height: 1080)
        let shown = viewport.viewRect(of: rect)
        #expect(abs(shown.width - rect.width * 0.37) <= eps && abs(shown.height - rect.height * 0.37) <= eps)
        let topLeft = viewport.pagePoint(viewX: shown.x, viewY: shown.y)
        #expect(abs(topLeft.x - rect.x) <= eps && abs(topLeft.y - rect.y) <= eps)
        let bottomRight = viewport.pagePoint(viewX: shown.maxX, viewY: shown.maxY)
        #expect(abs(bottomRight.x - rect.maxX) <= eps && abs(bottomRight.y - rect.maxY) <= eps)
        let origin = viewport.pagePoint(viewX: 0, viewY: 0)
        #expect(abs(origin.x - viewport.originX) <= eps && abs(origin.y - viewport.originY) <= eps)
    }

    @Test("init clamps the scale and replaces non-finite values")
    func initClampsAndIgnoresNonFinite() {
        #expect(CanvasViewport(scale: 1000, originX: 1, originY: 2).scale == CanvasViewport.maxScale)
        #expect(CanvasViewport(scale: 0, originX: 1, originY: 2).scale == CanvasViewport.minScale)
        #expect(CanvasViewport(scale: .nan, originX: .infinity, originY: -.infinity) == CanvasViewport(scale: 1, originX: 0, originY: 0))
    }

    @Test("Codable round trip")
    func codableRoundTrip() throws {
        let viewport = CanvasViewport(scale: 0.125, originX: -42.5, originY: 1e5)
        let data = try JSONEncoder().encode(viewport)
        #expect(try JSONDecoder().decode(CanvasViewport.self, from: data) == viewport)
    }
    @Test("fitting: a view smaller than 2 * padding counts as 2 * padding + 1; the result is finite, also for zero sizes")
    func fittingIsFiniteForDegenerateInput() {
        let cases: [(FrameRect, Double, Double, Double)] = [
            (FrameRect(x: 0, y: 0, width: 1000, height: 1000), 0, 0, 24),
            (FrameRect(x: 0, y: 0, width: 1000, height: 1000), 10, 900, 24),
            (FrameRect(x: 5, y: 5, width: 0, height: 0), 0, 0, 24),
            (FrameRect(x: 5, y: 5, width: 0, height: 300), 800, 600, 0),
            (FrameRect(x: 0, y: 0, width: 1000, height: 1000), 0, 0, 0)
        ]
        for (bounds, width, height, padding) in cases {
            for cap in [true, false] {
                let viewport = CanvasViewport.fitting(bounds, viewWidth: width, viewHeight: height, padding: padding, capAtNativeSize: cap)
                #expect(viewport.scale.isFinite && viewport.originX.isFinite && viewport.originY.isFinite)
                #expect(viewport.scale >= CanvasViewport.minScale && viewport.scale <= CanvasViewport.maxScale)
            }
        }
        let flat = CanvasViewport.fitting(FrameRect(x: 5, y: 5, width: 0, height: 0), viewWidth: 800, viewHeight: 600, padding: 24, capAtNativeSize: true)
        #expect(flat.scale == 1)
    }

    @Test("decode clamps scale into minScale...maxScale")
    func decodeClampsScale() throws {
        let high = try JSONDecoder().decode(CanvasViewport.self, from: Data(#"{"scale":100,"originX":1,"originY":2}"#.utf8))
        #expect(high == CanvasViewport(scale: CanvasViewport.maxScale, originX: 1, originY: 2))
        let low = try JSONDecoder().decode(CanvasViewport.self, from: Data(#"{"scale":0.0001,"originX":-1,"originY":2}"#.utf8))
        #expect(low == CanvasViewport(scale: CanvasViewport.minScale, originX: -1, originY: 2))
    }

    @Test("decode replaces a non-finite value by scale 1 at origin 0")
    func decodeReplacesNonFinite() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        for text in [#"{"scale":"nan","originX":5,"originY":6}"#, #"{"scale":2,"originX":"inf","originY":6}"#, #"{"scale":2,"originX":5,"originY":"-inf"}"#] {
            #expect(try decoder.decode(CanvasViewport.self, from: Data(text.utf8)) == CanvasViewport(scale: 1, originX: 0, originY: 0))
        }
    }
}

@Test("CanvasView is one flat JSON object: a page key, and the focused scene id when a frame is focused")
func canvasViewCodesAsOneFlatObject() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let page = try encoder.encode(CanvasView.page("ncbf/live"))
    #expect(String(decoding: page, as: UTF8.self) == #"{"page":"ncbf/live"}"#)
    let focused = try encoder.encode(CanvasView.focused(page: "ncbf/live", sceneID: "welcome"))
    #expect(String(decoding: focused, as: UTF8.self) == #"{"focused":"welcome","page":"ncbf/live"}"#)
    #expect(try JSONDecoder().decode(CanvasView.self, from: focused) == .focused(page: "ncbf/live", sceneID: "welcome"))
    #expect(try JSONDecoder().decode(CanvasView.self, from: page) == .page("ncbf/live"))
}
