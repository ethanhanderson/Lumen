import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// Three web `shaders` v5.0.1 changes: the ACES negative clamp, the strided fixed Gaussian of the Glass frost,
/// and the secant step of the Glass ray march.
final class WebV5PortTests: XCTestCase {
    private func device() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        return device
    }

    // MARK: ACES (kit/tonemap.ts, v5 `std.max(color, 0) / 0.6`)

    /// Run the output stage on one pixel with the ACES curve and a linear encoding.
    private func aces(_ pixel: SIMD4<Float>) throws -> SIMD4<Float> {
        let device = try device()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        func texture(_ usage: MTLTextureUsage) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
            descriptor.usage = usage
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        let source = try texture(.shaderRead)
        let destination = try texture(.shaderWrite)
        var value = pixel
        source.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &value, bytesPerRow: 16)
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        try OutputTransform(device: device).encode(
            source: source, destination: destination,
            encoding: OutputEncoding(transfer: .linear, toneMap: .aces, alpha: .premultiplied), commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
        var out = SIMD4<Float>.zero
        destination.getBytes(&out, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return out
    }

    func testAcesOutputStageClampsANegativeChannelToZeroFirst() throws {
        // Unclamped, the numerator of the fit is positive for a large negative channel and the result came out bright.
        let negative = try aces(SIMD4(-2, 0.5, 0.25, 1))
        let clamped = try aces(SIMD4(0, 0.5, 0.25, 1))
        for channel in 0..<3 {
            XCTAssertEqual(negative[channel], clamped[channel], accuracy: 1e-6, "channel \(channel)")
        }
        XCTAssertLessThan(try aces(SIMD4(-2, -2, -2, 1)).x, 1e-6, "a black-or-below pixel stays black")
    }

    /// The baked pass `fragment_ToneMapAces` and the output stage must clamp the same way. The baked pass cannot be
    /// fed a negative colour from a scene, so the shader sources are checked.
    func testBakedAndOutputAcesBothClampBeforeTheDivision() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LumenEngine", isDirectory: true)
        let baked = try String(contentsOf: sources.appendingPathComponent("Shaders.metal"), encoding: .utf8)
        let output = try String(contentsOf: sources.appendingPathComponent("Shaders/Core/Output.metal"), encoding: .utf8)
        XCTAssertTrue(baked.contains("acesInput * (max(c.rgb, float3(0.0)) / 0.6)"))
        XCTAssertTrue(output.contains("acesInput * (max(color, float3(0.0)) / 0.6)"))
    }

    // MARK: Fixed Gaussian plan (kit/blur.ts buildFixedBlurPassPlan)

    func testFixedPlanMatchesTheV5Formula() {
        for sigma in [4.0, 8.0, 20.0] {
            let plan = BlurKit.fixedPassPlan(sigma: sigma)
            let stride = max(1.0, sigma * 3 / 24)
            let planned = sigma / stride
            let half = max(1, min(24, Int((planned * 3).rounded(.up))))
            XCTAssertEqual(plan.stride, stride, accuracy: 1e-12, "stride at sigma \(sigma)")
            XCTAssertEqual(plan.activeHalf, half, "active half at sigma \(sigma)")
            XCTAssertEqual(plan.weights.count, 49)
            var total = 0.0
            for i in -24...24 where abs(i) <= half { total += exp(-Double(i * i) / (2 * planned * planned)) }
            for i in -24...24 {
                let expected = abs(i) <= half ? exp(-Double(i * i) / (2 * planned * planned)) / total : 0
                XCTAssertEqual(Double(plan.weights[i + 24]), expected, accuracy: 1e-6, "weight \(i) at sigma \(sigma)")
            }
        }
        XCTAssertEqual(BlurKit.fixedPassPlan(sigma: 4).stride, 1)
        XCTAssertEqual(BlurKit.fixedPassPlan(sigma: 8).stride, 1)
        XCTAssertEqual(BlurKit.fixedPassPlan(sigma: 20).stride, 2.5, accuracy: 1e-12)
        XCTAssertEqual(BlurKit.fixedPassPlan(sigma: 20).activeHalf, 24, "a large sigma still uses the whole tap budget")
    }

    // MARK: Frost render

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    /// Left half white, right half black, under a clear flat glass with a frost blur.
    private func frostRow(blur: Int, size: Int = 512) throws -> [Float] {
        _ = try device()
        let json = """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Group","children":[
          {"type":"Glass","id":"g","props":{"blur":\(blur),"scale":4,"shapeType":"circleSDF","refraction":0,"aberration":0,
            "highlight":0,"fresnel":0,"edgeSoftness":0.1},"children":[
            {"type":"Group","id":"plate","children":[
              {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
              {"type":"Line","id":"half","props":{"color":"#ffffff","thickness":0.5,"pointA":{"x":0.25,"y":-0.5},"pointB":{"x":0.25,"y":1.5}}}]}]}]}}
        """
        let frame = try render(json, size: size)
        return (0..<size).map { frame.pixels[(size / 2) * size + $0].x }
    }

    /// Sigma is 20 px at blur 20. Before v5 the kernel stopped 24 px from the edge; a Gaussian has 1 - Phi(1.5) = 6.7%
    /// of the white 30 px away.
    func testLargeFrostBlurKeepsItsGaussianTail() throws {
        let row = try frostRow(blur: 20)
        let edge = 256
        XCTAssertEqual(row[edge], 0.5, accuracy: 0.06, "the edge is at one half")
        XCTAssertEqual(row[edge + 30], 0.0668, accuracy: 0.02, "30 px out is 1.5 sigma")
        XCTAssertGreaterThan(row[edge + 40], 0.01, "a truncated kernel is exactly 0 from 24 px on")
    }

    // MARK: Secant step of the ray march

    /// The march lives in a shader and its error is below what a picture shows: with the secant step on or off a
    /// 384 px extruded glass differs by about 1e-6 in a smoothness measure. So the test checks the source: both
    /// bisections keep their field values, and both crossings use the secant formula, not the bracket midpoint.
    func testRayMarchEntryAndExitUseTheSecantStep() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LumenEngine/Shaders.metal")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "GlassHit glassMarchField("))
        let end = try XCTUnwrap(source.range(of: "Premul glassShade(", range: start.upperBound..<source.endIndex))
        let march = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(march.contains("float tEnter = eLo + (eHi - eLo) * clamp(dLo / max(dLo - dHi, 0.000000001), 0.0, 1.0);"))
        XCTAssertTrue(march.contains("float tExit = fLo + (fHi - fLo) * clamp(gLo / min(gLo - gHi, -0.000000001), 0.0, 1.0);"))
        XCTAssertEqual(march.components(separatedBy: "for (int i = 0; i < 10; i++)").count - 1, 2, "ten bisection steps at each crossing")
        XCTAssertFalse(march.contains("(eLo + eHi) * 0.5;\n    float"), "the entry is no longer the bracket midpoint")
        XCTAssertFalse(march.contains("tExit = (fLo + fHi) * 0.5"))
    }
}
