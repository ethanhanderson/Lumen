import Metal
import XCTest
@testable import LumenEngine

/// Written from the contracts of `CanvasCompositor` (I-REN-10). They trap on the stubs until the body exists.
final class CanvasCompositorTests: XCTestCase {
    private let width = 128
    private let height = 96

    private struct Pixel: Equatable { var b: UInt8, g: UInt8, r: UInt8, a: UInt8 }

    private func device() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        return device
    }

    /// A shared `bgra8Unorm_srgb` target the compositor draws into and the test reads back.
    private func makeTarget(_ device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    private func readback(_ texture: MTLTexture) -> [Pixel] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        texture.getBytes(&bytes, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        return stride(from: 0, to: bytes.count, by: 4).map { Pixel(b: bytes[$0], g: bytes[$0 + 1], r: bytes[$0 + 2], a: bytes[$0 + 3]) }
    }

    /// The sRGB byte a linear value is stored as in a `bgra8Unorm_srgb` target.
    private func srgbByte(_ linear: Float) -> UInt8 {
        let encoded = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return UInt8((min(max(encoded, 0), 1) * 255).rounded())
    }

    private func expected(_ color: SIMD4<Float>) -> Pixel {
        Pixel(b: srgbByte(color.z), g: srgbByte(color.y), r: srgbByte(color.x), a: UInt8((color.w * 255).rounded()))
    }

    /// A frame texture from the compositor, filled with `pixels` (BGRA bytes) through a blit, mips built when it has them.
    private func makeFrame(_ compositor: CanvasCompositor, _ device: MTLDevice, width: Int, height: Int, mipmapped: Bool,
                           pixel: (Int, Int) -> Pixel) throws -> MTLTexture {
        let texture = try compositor.makeFrameTexture(width: width, height: height, mipmapped: mipmapped)
        var bytes: [UInt8] = []
        for y in 0..<height { for x in 0..<width { let p = pixel(x, y); bytes += [p.b, p.g, p.r, p.a] } }
        let buffer = try XCTUnwrap(device.makeBuffer(bytes: bytes, length: bytes.count, options: .storageModeShared))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: width * 4, sourceBytesPerImage: bytes.count,
                  sourceSize: MTLSize(width: width, height: height, depth: 1), to: texture, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if mipmapped { try compositor.generateMipmaps(for: texture) }
        return texture
    }

    private func pattern(_ x: Int, _ y: Int) -> Pixel {
        Pixel(b: UInt8((x * 4 + 1) & 255), g: UInt8((y * 5 + 2) & 255), r: UInt8((x * 3 + y * 7) & 255), a: 255)
    }

    /// I-REN-10 exact copy: the pattern is opaque (alpha 255 everywhere), the texture and the target are `bgra8Unorm_srgb`,
    /// `opacity == 1`, and the rect has the texture's size at a whole-pixel origin.
    func testOneToOneCopyIsExactInsideAndBackgroundOutside() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let frame = try makeFrame(compositor, device, width: 64, height: 48, mipmapped: false, pixel: pattern)
        XCTAssertEqual(frame.pixelFormat, .bgra8Unorm_srgb)
        XCTAssertTrue((0..<48).allSatisfy { y in (0..<64).allSatisfy { x in pattern(x, y).a == 255 } }, "the pattern is opaque")
        let target = try makeTarget(device)
        let background = SIMD4<Float>(0.1, 0.2, 0.3, 1)
        let rect = CGRect(x: 10, y: 7, width: 64, height: 48)
        try compositor.draw([CompositeQuad(texture: frame, rect: rect)], background: background, to: .texture(target))
        let out = readback(target)
        let backgroundPixel = expected(background)
        for y in 0..<height {
            for x in 0..<width {
                let inside = x >= 10 && x < 74 && y >= 7 && y < 55
                if inside {
                    XCTAssertEqual(out[y * width + x], pattern(x - 10, y - 7), "pixel \(x),\(y) is copied 1:1")
                } else {
                    let got = out[y * width + x]
                    XCTAssertEqual(Int(got.r), Int(backgroundPixel.r), accuracy: 1, "pixel \(x),\(y) is background")
                    XCTAssertEqual(Int(got.g), Int(backgroundPixel.g), accuracy: 1)
                    XCTAssertEqual(Int(got.b), Int(backgroundPixel.b), accuracy: 1)
                }
            }
        }
    }

    /// Alternating sRGB 0 and 255 pixels are linear 0 and 1; the mip chain averages them in linear light to 0.5 in every 2x2 block,
    /// and the sRGB target stores that as 188. The result is the linear-light average within 3/255 (filter and rounding).
    func testHalfSizeQuadReadsTheBlockAverageThroughMips() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let frame = try makeFrame(compositor, device, width: 64, height: 48, mipmapped: true) { x, y in
            let value: UInt8 = (x + y) % 2 == 0 ? 0 : 255
            return Pixel(b: value, g: value, r: value, a: 255)
        }
        XCTAssertGreaterThan(frame.mipmapLevelCount, 1)
        let target = try makeTarget(device)
        try compositor.draw([CompositeQuad(texture: frame, rect: CGRect(x: 8, y: 8, width: 32, height: 24))],
                            background: SIMD4<Float>(0, 0, 0, 1), to: .texture(target))
        let out = readback(target)
        let want = Int(srgbByte(0.5))
        for (x, y) in [(12, 12), (24, 20), (36, 28)] {
            let got = out[y * width + x]
            XCTAssertEqual(Int(got.r), want, accuracy: 3, "pixel \(x),\(y)")
            XCTAssertEqual(Int(got.g), want, accuracy: 3)
            XCTAssertEqual(Int(got.b), want, accuracy: 3)
        }
    }

    func testNilTextureDrawsThePlaceholder() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let target = try makeTarget(device)
        let placeholder = SIMD4<Float>(0.2, 0.4, 0.6, 1)
        try compositor.draw([CompositeQuad(texture: nil, rect: CGRect(x: 20, y: 20, width: 40, height: 30), placeholder: placeholder)],
                            background: SIMD4<Float>(0, 0, 0, 1), to: .texture(target))
        let got = readback(target)[35 * width + 40]
        let want = expected(placeholder)
        XCTAssertEqual(Int(got.r), Int(want.r), accuracy: 1)
        XCTAssertEqual(Int(got.g), Int(want.g), accuracy: 1)
        XCTAssertEqual(Int(got.b), Int(want.b), accuracy: 1)
    }

    func testOutlineLiesOutsideTheRect() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let target = try makeTarget(device)
        let placeholder = SIMD4<Float>(0, 0, 1, 1)
        let outline = SIMD4<Float>(1, 0, 0, 1)
        let quad = CompositeQuad(texture: nil, rect: CGRect(x: 30, y: 30, width: 40, height: 30), placeholder: placeholder,
                                 outlineWidth: 4, outlineColor: outline)
        try compositor.draw([quad], background: SIMD4<Float>(0, 0, 0, 1), to: .texture(target))
        let out = readback(target)
        let inside = out[45 * width + 50]
        XCTAssertEqual(inside, expected(placeholder), "inside the rect the picture is not covered by the outline")
        XCTAssertEqual(out[45 * width + 28], expected(outline), "2 px left of the rect is outline")
        XCTAssertEqual(out[45 * width + 25], expected(SIMD4<Float>(0, 0, 0, 1)), "5 px left of the rect is background")
        XCTAssertEqual(out[28 * width + 50], expected(outline), "2 px above the rect is outline")
    }

    func testQuadOutsideTheTargetChangesNothing() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let frame = try makeFrame(compositor, device, width: 64, height: 48, mipmapped: false, pixel: pattern)
        let background = SIMD4<Float>(0.1, 0.2, 0.3, 1)
        let plain = try makeTarget(device)
        let withOutside = try makeTarget(device)
        try compositor.draw([], background: background, to: .texture(plain))
        let outside = CompositeQuad(texture: frame, rect: CGRect(x: 500, y: 500, width: 64, height: 48))
        try compositor.draw([outside], background: background, to: .texture(withOutside))
        XCTAssertEqual(readback(plain), readback(withOutside))
    }

    /// I-REN-10 for every byte: a frame that holds all 256 values in each channel (alpha 255) comes back unchanged. This is the proof
    /// that the shader copy path (nearest read, source factor one) has no sRGB decode/encode drift on this GPU; if it failed, `draw`
    /// would need a blit for these quads.
    func testOneToOneCopyIsExactForEveryByteValue() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let side = 256
        let frame = try makeFrame(compositor, device, width: side, height: side, mipmapped: false) { x, y in
            Pixel(b: UInt8(x), g: UInt8(y), r: UInt8((x + y) & 255), a: 255)
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: side + 8, height: side + 8, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        try compositor.draw([CompositeQuad(texture: frame, rect: CGRect(x: 3, y: 5, width: side, height: side))],
                            background: SIMD4<Float>(0.5, 0.5, 0.5, 1), to: .texture(target))
        var bytes = [UInt8](repeating: 0, count: target.width * target.height * 4)
        target.getBytes(&bytes, bytesPerRow: target.width * 4, from: MTLRegionMake2D(0, 0, target.width, target.height), mipmapLevel: 0)
        var wrong = 0
        for y in 0..<side {
            for x in 0..<side {
                let at = ((y + 5) * target.width + x + 3) * 4
                let want = [UInt8(x), UInt8(y), UInt8((x + y) & 255), 255]
                if Array(bytes[at..<at + 4]) != want { wrong += 1 }
            }
        }
        XCTAssertEqual(wrong, 0, "\(wrong) of \(side * side) pixels differ from the source byte")
    }

    /// A later quad covers an earlier exact copy: the copy is not drawn after the other quads.
    func testLaterQuadCoversAnExactCopy() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let frame = try makeFrame(compositor, device, width: 64, height: 48, mipmapped: false, pixel: pattern)
        let target = try makeTarget(device)
        let cover = SIMD4<Float>(0, 1, 0, 1)
        try compositor.draw([CompositeQuad(texture: frame, rect: CGRect(x: 10, y: 7, width: 64, height: 48)),
                             CompositeQuad(texture: nil, rect: CGRect(x: 20, y: 15, width: 10, height: 10), placeholder: cover)],
                            background: SIMD4<Float>(0, 0, 0, 1), to: .texture(target))
        let out = readback(target)
        XCTAssertEqual(out[20 * width + 25], expected(cover))
        XCTAssertEqual(out[10 * width + 12], pattern(2, 3))
    }

    func testTextureWithAnotherPixelFormatIsRefused() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 8, height: 8, mipmapped: false)
        descriptor.usage = .shaderRead
        let wrong = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        XCTAssertThrowsError(try compositor.draw([CompositeQuad(texture: wrong, rect: CGRect(x: 0, y: 0, width: 8, height: 8))],
                                                 background: .zero, to: .texture(try makeTarget(device))))
        XCTAssertThrowsError(try compositor.makeFrameTexture(width: 0, height: 4, mipmapped: false))
    }

    /// A texture of another GPU is refused with `LumenEngineError.scene` (needs two devices; skipped on one).
    func testTextureOfAnotherDeviceIsRefused() throws {
        let devices = MTLCopyAllDevices()
        guard devices.count > 1 else { throw XCTSkip("Only one Metal device") }
        let compositor = try CanvasCompositor(device: devices[0])
        let other = try CanvasCompositor(device: devices[1])
        let foreign = try other.makeFrameTexture(width: 8, height: 8, mipmapped: false)
        XCTAssertThrowsError(try compositor.draw([CompositeQuad(texture: foreign, rect: CGRect(x: 0, y: 0, width: 8, height: 8))],
                                                 background: .zero, to: .texture(try makeTarget(devices[0])))) { error in
            guard case LumenEngineError.scene = error else { return XCTFail("expected .scene, got \(error)") }
        }
    }

    /// The `rgba16Float` target works with the pipeline built in `init`.
    func testHalfFloatTargetDraws() throws {
        let device = try device()
        let compositor = try CanvasCompositor(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 16, height: 16, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let color = SIMD4<Float>(0.25, 0.5, 0.75, 1)
        try compositor.draw([CompositeQuad(texture: nil, rect: CGRect(x: 0, y: 0, width: 16, height: 16), placeholder: color)],
                            background: .zero, to: .texture(target))
        var bytes = [Float16](repeating: 0, count: 16 * 16 * 4)
        target.getBytes(&bytes, bytesPerRow: 16 * 8, from: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0)
        XCTAssertEqual(Float(bytes[0]), 0.25, accuracy: 0.01)
        XCTAssertEqual(Float(bytes[2]), 0.75, accuracy: 0.01)
    }
}
