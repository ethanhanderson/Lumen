import CoreGraphics
import Foundation
import Metal
import Synchronization
import XCTest
@testable import LumenEngine

/// Vector and SDF code (I-SCN-3). Fixtures: SVGs from `ncbf/apps/branding/src/pack-shapes.ts`
/// and the `.bin` fields that the shaders.com `generate-sdf` tool made from them.
final class VectorSDFTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("TestFixtures/VectorSDF", isDirectory: true)

    static let marks = ["25", "37", "42", "46", "49", "52", "55", "60", "65", "67", "70", "71", "75", "82", "89", "92", "96", "100", "101"]

    /// The reference generator works from a raster. Where paths touch at a point (67, 82, 96),
    /// where shapes have sub-texel gaps (37), and at the zero-width slit in 89, it fills the notch.
    /// The engine field is the exact outline, so a few texels near those spots differ by up to
    /// 7 texels. Sign and mean error are still checked for these marks.
    static let referenceArtifacts: Set<String> = ["37", "67", "82", "89", "96"]

    private static let sharedCompiler = Mutex<SDFCompiler?>(nil)

    private func compiler() throws -> SDFCompiler {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        return try Self.sharedCompiler.withLock { shared in
            if let shared { return shared }
            let made = try SDFCompiler()
            shared = made
            return made
        }
    }

    private func svg(_ name: String) -> URL { Self.fixtures.appendingPathComponent("\(name).svg") }

    // MARK: Golden bins

    func testGoldenBinsMatchCompiledSVG() throws {
        let compiler = try compiler()
        let n = SDFFile.webSize
        var report: [String] = []
        for mark in Self.marks {
            let golden = try SDFFile.readWebBin(Data(contentsOf: Self.fixtures.appendingPathComponent("\(mark).bin"))).distances
            let field = try compiler.compile(.svg(svg(mark)), options: .webCompatible)
            let ours = try compiler.readDistances(field)
            var sum = 0.0, count = 0, worst = 0.0, signErrors = 0
            for i in 0..<(n * n) {
                let g = Double(golden[i]), o = Double(ours[i])
                // The web field saturates around ±0.3; compare where it is not clamped.
                if abs(g) < 0.25 {
                    let e = abs(g - o) * Double(n)
                    sum += e; count += 1; worst = max(worst, e)
                }
                if (g < 0) != (o < 0), abs(g) * Double(n) > 1.5 { signErrors += 1 }
            }
            let mean = sum / Double(max(count, 1))
            report.append("\(mark): mean \(String(format: "%.3f", mean)) max \(String(format: "%.3f", worst)) sign \(signErrors) segments \(field.segmentCount)")
            XCTAssertEqual(signErrors, 0, "mark \(mark): inside/outside differs from the .bin")
            XCTAssertLessThan(mean, 0.6, "mark \(mark): mean error \(mean) texels")
            if !Self.referenceArtifacts.contains(mark) {
                XCTAssertLessThan(worst, 2.0, "mark \(mark): max error \(worst) texels")
            }
        }
        print("VectorSDF golden report\n" + report.joined(separator: "\n"))
    }

    // MARK: Fill rules

    func testHoleAndTouchingPaths() throws {
        let compiler = try compiler()
        let n = 512
        // Mark 46 is a burst with a round hole in the middle.
        let burst = try compiler.readDistances(compiler.compile(.svg(svg("46")), options: .webCompatible))
        XCTAssertGreaterThan(burst[(n / 2) * n + n / 2], 0, "the hole center must be outside")
        // Mark 82 is four paths that touch. No texel inside the union may be far outside.
        let field = try compiler.compile(.svg(svg("82")), options: .webCompatible)
        let tiles = try compiler.readDistances(field)
        let union = try SVGParser.parse(data: Data(contentsOf: svg("82"))).path
        var placed = field.fitTransform
        let fieldPath = union.copy(using: &placed)!
        var interiorEdges = 0
        for y in stride(from: 0, to: n, by: 4) {
            for x in stride(from: 0, to: n, by: 4) {
                let p = CGPoint(x: (Double(x) + 0.5) / Double(n), y: (Double(y) + 0.5) / Double(n))
                if fieldPath.contains(p, using: .winding), tiles[y * n + x] > 1.0 / Float(n) { interiorEdges += 1 }
            }
        }
        XCTAssertEqual(interiorEdges, 0)
    }

    // MARK: Parser

    func testParserHandlesAllFixtures() throws {
        for name in Self.marks + ["wordmark-horizontal", "wordmark-reverse", "wordmark-stacked"] {
            let shape = try SVGParser.parse(data: Data(contentsOf: svg(name)))
            XCTAssertFalse(shape.path.isEmpty, name)
            XCTAssertGreaterThan(shape.viewBox.width, 0, name)
        }
    }

    func testParserShapesTransformsAndArcs() throws {
        let text = """
        <svg viewBox="0 0 100 100">
          <g transform="translate(10 10) scale(2)">
            <rect x="0" y="0" width="10" height="10" rx="2"/>
          </g>
          <circle cx="70" cy="30" r="10"/>
          <path d="M10 70 A 10 10 0 1 0 30 70 Z"/>
          <path d="M60 60 h20 v20 h-20 z" fill="none" stroke="black" stroke-width="4"/>
          <polygon points="0,0 1,0 1,1" style="display:none"/>
        </svg>
        """
        let shape = try SVGParser.parse(data: Data(text.utf8))
        XCTAssertTrue(shape.path.contains(CGPoint(x: 20, y: 20)), "scaled rect")
        XCTAssertTrue(shape.path.contains(CGPoint(x: 70, y: 30)), "circle")
        XCTAssertTrue(shape.path.contains(CGPoint(x: 20, y: 74)), "arc half disk")
        XCTAssertTrue(shape.path.contains(CGPoint(x: 60, y: 70)), "stroke outline")
        XCTAssertFalse(shape.path.contains(CGPoint(x: 70, y: 70)), "stroke-only square has no fill")
    }

    func testParserRejectsText() {
        let text = #"<svg viewBox="0 0 10 10"><text>Hi</text></svg>"#
        XCTAssertThrowsError(try SVGParser.parse(data: Data(text.utf8))) { error in
            guard case VectorError.unsupported = error else { return XCTFail("\(error)") }
        }
    }

    func testPathDataImplicitCommandsAndExponents() throws {
        let path = try PathData.parse("m0,0 10,0 0,10 -10,0z M2e1 0 l1e1-0 0 1.0e1z")
        XCTAssertTrue(path.contains(CGPoint(x: 5, y: 5)))
        XCTAssertTrue(path.contains(CGPoint(x: 25, y: 5)))
    }

    // MARK: Files

    func testWebBinRoundTrip() throws {
        let golden = try SDFFile.readWebBin(Data(contentsOf: Self.fixtures.appendingPathComponent("25.bin")))
        let encoded = try SDFFile.webBin(distances: golden.distances)
        let decoded = try SDFFile.readWebBin(encoded)
        for i in stride(from: 0, to: golden.distances.count, by: 97) {
            XCTAssertEqual(decoded.distances[i], golden.distances[i], accuracy: 2.0 / 65535)
        }
    }

    func testCacheRoundTripAndDeterminism() throws {
        let compiler = try compiler()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sdf-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try Data(contentsOf: svg("52"))
        let shape = try SVGParser.parse(data: bytes)
        let options = SDFCompileOptions(resolution: 256, format: .r32Float)
        let cache = SDFCache(compiler: compiler, directory: directory)
        let first = try cache.field(for: shape, sourceBytes: bytes, options: options)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.count, 1)
        let second = try cache.field(for: shape, sourceBytes: bytes, options: options)
        XCTAssertEqual(second.gpuMilliseconds, 0, "second call is a cache hit")
        XCTAssertEqual(try compiler.readDistances(first), try compiler.readDistances(second))
        let again = try compiler.readDistances(compiler.compile(shape, options: options))
        XCTAssertEqual(try compiler.readDistances(first), again, "compiles are deterministic")
    }

    // MARK: Tracing

    func testContourTraceRoundTrip() throws {
        let compiler = try compiler()
        let golden = try SDFFile.readWebBin(Data(contentsOf: Self.fixtures.appendingPathComponent("49.bin"))).distances
        let traced = ContourTracer.trace(distances: golden, size: 512)
        let svgText = ContourTracer.svg(from: traced)
        let rebuilt = try compiler.readDistances(compiler.compile(.svgText(svgText), options: .webCompatible))
        var sum = 0.0, count = 0
        for i in 0..<golden.count where abs(golden[i]) < 0.25 {
            sum += Double(abs(golden[i] - rebuilt[i])) * 512; count += 1
        }
        XCTAssertLessThan(sum / Double(count), 0.6, "traced outline stays within about half a texel")
    }

    // MARK: Glyphs and speed

    func testGlyphSource() throws {
        let shape = try VectorSource.glyphs("NCBF", fontName: "Helvetica-Bold", size: 100).load()
        XCTAssertGreaterThan(shape.path.boundingBoxOfPath.width, 100)
    }

    func testCompileSpeedAt2048() throws {
        let compiler = try compiler()
        let shape = try SVGParser.parse(data: Data(contentsOf: svg("46")))
        let field = try compiler.compile(shape, options: SDFCompileOptions(resolution: 2048))
        print("VectorSDF 46 at 2048²: \(String(format: "%.1f", field.gpuMilliseconds)) ms GPU, \(field.segmentCount) segments")
        XCTAssertLessThan(field.gpuMilliseconds, 100, "spec target is 50 ms; 100 allows for a busy GPU")
    }
}
