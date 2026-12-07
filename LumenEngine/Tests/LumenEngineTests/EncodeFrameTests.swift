import Metal
import XCTest
@testable import LumenEngine

/// `ShaderRenderer.encode(to:in:)` (I-REN-13): the frame a host encodes into its own command buffer holds the same
/// pixels as `render(to: .texture)`, and frames of one queue keep their order without a CPU wait between them.
final class EncodeFrameTests: XCTestCase {
    private let size = RenderSize(width: 480, height: 270)

    private func target(_ device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    /// The renderer of fixture scene `id` at the test size.
    private func renderer(_ id: String, device: MTLDevice) throws -> ShaderRenderer {
        let value = try Fixtures.renderer(id, device: device)
        value.setRenderSize(size)
        return value
    }

    private func pixels(_ renderer: ShaderRenderer, _ texture: MTLTexture) throws -> [SIMD4<Float>] {
        try renderer.readLinearPixels(from: texture).pixels
    }

    /// Frames from `render(to:)` of a fresh renderer, in the order given.
    private func reference(_ id: String, times: [Double], device: MTLDevice) throws -> [[SIMD4<Float>]] {
        let renderer = try renderer(id, device: device)
        return try times.map { time in
            let texture = try target(device)
            renderer.setTime(time)
            try renderer.render(to: .texture(texture))
            return try pixels(renderer, texture)
        }
    }

    func testEncodeCommitWaitEqualsRender() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper"] {
            let expected = try reference(id, times: [0.0, 2.5], device: device)
            let renderer = try renderer(id, device: device)
            for (index, time) in [0.0, 2.5].enumerated() {
                let texture = try target(device)
                let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
                renderer.setTime(time)
                try renderer.encode(to: texture, in: buffer)
                buffer.commit()
                buffer.waitUntilCompleted()
                XCTAssertNil(buffer.error)
                XCTAssertEqual(try pixels(renderer, texture), expected[index], "\(id) at t=\(time): encode equals render")
                XCTAssertTrue(renderer.mediaWarnings.isEmpty)
            }
        }
    }

    func testTwoFramesEncodedWithoutWaitingComeOutRight() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper"] {
            let times = [0.0, 3.0, 5.0]
            let expected = try reference(id, times: times, device: device)
            let renderer = try renderer(id, device: device)
            var targets: [MTLTexture] = []
            var last: MTLCommandBuffer?
            for time in times {
                let texture = try target(device)
                let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
                renderer.setTime(time)
                try renderer.encode(to: texture, in: buffer)
                buffer.commit() // no wait: the next frame encodes while this one runs
                targets.append(texture)
                last = buffer
            }
            last?.waitUntilCompleted()
            XCTAssertNil(last?.error)
            for (index, texture) in targets.enumerated() {
                XCTAssertEqual(try pixels(renderer, texture), expected[index], "\(id) frame \(index): ordered frames of one queue")
            }
        }
    }

    func testABufferOfAnotherQueueGivesTheSamePixels() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let expected = try reference("welcome", times: [1.0], device: device)
        let renderer = try renderer("welcome", device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let texture = try target(device)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        renderer.setTime(1.0)
        try renderer.encode(to: texture, in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertNil(buffer.error)
        XCTAssertEqual(try pixels(renderer, texture), expected[0])
    }

    func testTheGPUTimeIsRecordedWhenTheBufferCompletes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let renderer = try renderer("welcome", device: device)
        let texture = try target(device)
        let buffer = try XCTUnwrap(renderer.commandQueue.makeCommandBuffer())
        try renderer.encode(to: texture, in: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        let deadline = Date().addingTimeInterval(2)
        while renderer.lastFrameMilliseconds.gpu == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertGreaterThan(renderer.lastFrameMilliseconds.gpu, 0)
    }
}
