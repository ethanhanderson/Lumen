import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Metal
import XCTest
@testable import LumenEngine

/// Output transform math, still files, and video files (I-REN-1, I-EXP-1..3).
final class OutputTransformTests: XCTestCase {
    private var device: MTLDevice!
    private var queue: MTLCommandQueue!

    override func setUpWithError() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("No Metal device")
        }
        self.device = device
        self.queue = queue
    }

    private func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("lumenengine-export-\(UUID().uuidString)-\(name)")
    }

    // MARK: Output transform

    /// Run the transform on one pixel and return the float result.
    private func transform(_ pixel: SIMD4<Float>, _ encoding: OutputEncoding) throws -> SIMD4<Float> {
        let sourceDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
        sourceDescriptor.usage = [.shaderRead]
        let destinationDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
        destinationDescriptor.usage = [.shaderWrite]
        let source = try XCTUnwrap(device.makeTexture(descriptor: sourceDescriptor))
        let destination = try XCTUnwrap(device.makeTexture(descriptor: destinationDescriptor))
        var value = pixel
        source.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &value, bytesPerRow: 16)
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        try OutputTransform(device: device).encode(source: source, destination: destination, encoding: encoding, commandBuffer: commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        var out = SIMD4<Float>.zero
        destination.getBytes(&out, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return out
    }

    func testParamsLayoutMatchesMetal() {
        // float4 + float3x3 + 8 × uint + float = 100 bytes, rounded to the 16-byte alignment.
        XCTAssertEqual(MemoryLayout<OutputTransform.Params>.stride, 112)
    }

    func testTransferCurves() throws {
        let gray = SIMD4<Float>(0.5, 0.5, 0.5, 1)
        XCTAssertEqual(try transform(gray, OutputEncoding(transfer: .sRGB)).x, 0.7354, accuracy: 0.001)
        XCTAssertEqual(try transform(gray, OutputEncoding(transfer: .bt709)).x, 1.099 * pow(0.5, 0.45) - 0.099, accuracy: 0.001)
        XCTAssertEqual(try transform(gray, OutputEncoding(transfer: .linear)).x, 0.5, accuracy: 1e-6)
        // PQ: linear 1.0 = 203 nits ≈ 0.58 signal. HLG: linear 1.0 = 0.75 signal.
        let white = SIMD4<Float>(1, 1, 1, 1)
        XCTAssertEqual(try transform(white, OutputEncoding(transfer: .pq, gamut: .rec2020, toneMap: .none)).x, 0.5807, accuracy: 0.002)
        XCTAssertEqual(try transform(white, OutputEncoding(transfer: .hlg, gamut: .rec2020, toneMap: .none)).x, 0.75, accuracy: 0.002)
    }

    func testToneMapAndGamut() throws {
        let hot = SIMD4<Float>(2, 2, 2, 1)
        XCTAssertEqual(try transform(hot, OutputEncoding(transfer: .linear, toneMap: .clamp)).x, 1, accuracy: 1e-6)
        let neutral = try transform(hot, OutputEncoding(transfer: .linear, toneMap: .neutral)).x
        XCTAssertGreaterThan(neutral, 0.8)
        XCTAssertLessThan(neutral, 1.0)
        XCTAssertEqual(try transform(hot, OutputEncoding(transfer: .linear, toneMap: .none)).x, 2, accuracy: 1e-6)
        // Pure P3 red is outside sRGB: red > 1 clamps, green < 0 clamps to 0.
        let p3Red = try transform(SIMD4(1, 0, 0, 1), OutputEncoding(transfer: .linear, gamut: .rec709, toneMap: .clamp))
        XCTAssertEqual(p3Red.x, 1, accuracy: 1e-6)
        XCTAssertEqual(p3Red.y, 0, accuracy: 1e-6)
        // With no tone map, the extended value survives (EXR path).
        let extended = try transform(SIMD4(1, 0, 0, 1), OutputEncoding(transfer: .linear, gamut: .rec709, toneMap: .none))
        XCTAssertEqual(extended.x, 1.2249, accuracy: 0.001)
        XCTAssertLessThan(extended.y, 0)
    }

    func testAlphaModes() throws {
        let half = SIMD4<Float>(0.25, 0, 0, 0.5)   // premultiplied
        let opaque = try transform(half, OutputEncoding(transfer: .linear, alpha: .opaque(red: 0, green: 0, blue: 1)))
        XCTAssertEqual(opaque, SIMD4(0.25, 0, 0.5, 1))
        let straight = try transform(half, OutputEncoding(transfer: .linear, alpha: .straight))
        XCTAssertEqual(straight.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(straight.w, 0.5, accuracy: 1e-6)
    }

    // MARK: Glass edge (moved from the export tests; now on the renderer API)

    /// A marched glass silhouette is anti-aliased: the cutout marks of a lower third over a transparent
    /// background have partial alpha along their outline. One ray per pixel gave 14 such pixels at t = 0.
    func testMarchedGlassSilhouetteHasPartialCoverage() throws {
        let scene = try Fixtures.appScene("lower-third-lapis")
        let sceneURL = scene.file
        let renderer = try ShaderRenderer()
        renderer.assetDirectory = scene.assets
        _ = try renderer.setScene(contentsOf: sceneURL, assetDirectory: scene.assets)
        try renderer.setParameter("opacity", value: .number(0), nodeID: "lower-third-lapis-text")
        renderer.setTime(0)
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 1920, height: 1080)))
        let partial = frame.pixels.filter { $0.w > 13.0 / 255 && $0.w < 242.0 / 255 }.count
        XCTAssertGreaterThan(partial, 300, "the glass silhouette has hard edges")
    }
}
