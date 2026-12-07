import XCTest
import simd
@testable import LumenEngine

/// Text edge shaping (web shaders v5.0.1 `TEXT_EDGE_GAMMA`): coverage is reshaped by the colour's lightness
/// before the colour alpha applies.
final class TextEdgeShapingTests: XCTestCase {
    func testWhiteTextGetsLeanerEdges() {
        let shaped = TextRaster.shapeCoverage(0.5, rgb: SIMD3(1, 1, 1))
        XCTAssertEqual(shaped, powf(0.5, 1.8), accuracy: 1e-4)
        XCTAssertEqual(shaped, 0.287, accuracy: 1e-3)
    }

    func testBlackTextGetsFullerEdges() {
        let shaped = TextRaster.shapeCoverage(0.5, rgb: SIMD3(0, 0, 0))
        XCTAssertEqual(shaped, 1 - powf(0.5, 1.8), accuracy: 1e-4)
        XCTAssertEqual(shaped, 0.713, accuracy: 1e-3)
    }

    func testMidGreyMixesByLightness() {
        let grey = Float(0.2)
        let lightness = powf(grey, 1 / 2.2)
        let fuller = 1 - powf(0.5, 1.8), leaner = powf(0.5, 1.8)
        let expected = fuller + (leaner - fuller) * lightness
        XCTAssertEqual(TextRaster.shapeCoverage(0.5, rgb: SIMD3(repeating: grey)), expected, accuracy: 1e-4)
        XCTAssertGreaterThan(TextRaster.shapeCoverage(0.5, rgb: SIMD3(repeating: grey)), leaner)
        XCTAssertLessThan(TextRaster.shapeCoverage(0.5, rgb: SIMD3(repeating: grey)), fuller)
    }

    func testEndpointsAreUnchanged() {
        for rgb in [SIMD3<Float>(0, 0, 0), SIMD3(0.2, 0.2, 0.2), SIMD3(1, 1, 1)] {
            XCTAssertEqual(TextRaster.shapeCoverage(0, rgb: rgb), 0, accuracy: 1e-6)
            XCTAssertEqual(TextRaster.shapeCoverage(1, rgb: rgb), 1, accuracy: 1e-6)
        }
    }

    private func spec(color: String = "#ffffff", alpha: Double = 1) -> TextSpec {
        let props = Props(raw: [
            "text": .string("HIl"), "fontSize": .number(80), "fontFamily": .string("Helvetica"),
            "fontWeight": .number(700), "color": .string(color),
        ])
        var spec = TextSpec(props: props, fonts: [:])
        spec.color.w = Float(alpha)
        return spec
    }

    /// Mean alpha of the texels that are neither empty nor fully covered, and the count of full texels.
    private func edgeStats(_ bytes: [UInt8]) -> (mean: Double, edges: Int, full: Int) {
        var sum = 0.0, edges = 0, full = 0
        for index in stride(from: 3, to: bytes.count, by: 4) {
            let a = bytes[index]
            if a == 255 { full += 1 } else if a > 0 { sum += Double(a); edges += 1 }
        }
        return (edges > 0 ? sum / Double(edges) : 0, edges, full)
    }

    func testWhiteTextHasLowerEdgeCoverageAndSameInterior() throws {
        let s = spec()
        let plain = try XCTUnwrap(TextRaster.bytes(s, width: 400, height: 200, shapeEdges: false))
        let shaped = try XCTUnwrap(TextRaster.bytes(s, width: 400, height: 200))
        let before = edgeStats(plain), after = edgeStats(shaped)
        XCTAssertGreaterThan(before.edges, 50)
        XCTAssertLessThan(after.mean, before.mean)
        XCTAssertEqual(after.full, before.full, "Fully covered texels stay fully covered.")
        // An interior texel is unchanged, byte for byte.
        let index = try XCTUnwrap(stride(from: 3, to: plain.count, by: 4).first { plain[$0] == 255 })
        XCTAssertEqual(Array(shaped[(index - 3)...index]), Array(plain[(index - 3)...index]))
    }

    func testBlackTextHasHigherEdgeCoverage() throws {
        let s = spec(color: "#000000")
        let plain = try XCTUnwrap(TextRaster.bytes(s, width: 400, height: 200, shapeEdges: false))
        let shaped = try XCTUnwrap(TextRaster.bytes(s, width: 400, height: 200))
        XCTAssertGreaterThan(edgeStats(shaped).mean, edgeStats(plain).mean)
    }

    func testColourAlphaAppliesAfterShapingAndStaysPremultiplied() throws {
        let opaque = try XCTUnwrap(TextRaster.bytes(spec(), width: 400, height: 200))
        let half = try XCTUnwrap(TextRaster.bytes(spec(alpha: 0.5), width: 400, height: 200))
        for index in stride(from: 3, to: opaque.count, by: 4) {
            XCTAssertEqual(Double(half[index]), Double(opaque[index]) * 0.5, accuracy: 1.0)
            for channel in 1...3 { XCTAssertLessThanOrEqual(half[index - channel], half[index]) }
        }
    }
}
