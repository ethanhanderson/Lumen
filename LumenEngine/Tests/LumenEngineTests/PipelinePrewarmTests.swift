import Metal
import XCTest
@testable import LumenEngine

/// I-REN-12: a scene load compiles the pipelines its frames need, off the render thread.
final class PipelinePrewarmTests: XCTestCase {
    private func device() throws -> MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        return device
    }

    private func texture(_ device: MTLDevice, format: MTLPixelFormat, size: RenderSize) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    /// After a scene load and the end of the prewarm, rendering every warm-up moment of every library scene compiles nothing.
    func testPrewarmCoversEveryPipelineOfLibrarySceneFrames() throws {
        let device = try device()
        let size = RenderSize(width: 320, height: 180)
        var failures: [String] = []
        var scenes = 0
        for scene in try Fixtures.appScenes() {
            // A context of its own: its pipeline cache starts empty, so only the prewarm can fill it.
            let context = try MetalContext(device: device)
            let renderer = try ShaderRenderer(context: context)
            renderer.assetDirectory = scene.assets
            try renderer.setScene(scene.document)
            renderer.waitForPrewarm()
            let target = try texture(device, format: context.rttPixelFormat, size: size)
            context.pipelines.resetLookupMisses()
            for moment in renderer.warmupMoments {
                renderer.setTime(moment)
                try renderer.render(to: .texture(target))
            }
            let misses = context.pipelines.lookupMisses
            if misses > 0 { failures.append("\(scene.id): \(misses) pipelines compiled on the render thread") }
            scenes += 1
        }
        XCTAssertGreaterThan(scenes, 0)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// A frame drawn into a view drawable format needs the same prewarm.
    func testPrewarmCoversTheDrawableFormat() throws {
        let device = try device()
        let context = try MetalContext(device: device)
        let renderer = try ShaderRenderer(context: context)
        try renderer.setScene(contentsOf: Fixtures.sceneURL("welcome"), assetDirectory: Fixtures.assets("welcome"))
        renderer.waitForPrewarm()
        let target = try texture(device, format: context.previewPixelFormat, size: RenderSize(width: 320, height: 180))
        context.pipelines.resetLookupMisses()
        try renderer.render(to: .texture(target))
        XCTAssertEqual(context.pipelines.lookupMisses, 0)
    }

    /// The key list is not empty for a scene with passes, and it has no repeats.
    func testKeyListHasEachKeyOnce() throws {
        let document = try Fixtures.document("welcome")
        let composed = try SceneComposer.compose(document)
        let keys = composed.pipelineKeys(rttFormat: .rgba16Float, destinationFormats: [.rgba16Float, .bgra8Unorm_srgb])
        XCTAssertFalse(keys.isEmpty)
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    /// `prewarm` returns while the compiles run, and the cache holds every result when they end.
    func testPrewarmDoesNotBlock() throws {
        let device = try device()
        let context = try MetalContext(device: device)
        let cache = context.pipelines
        var names: [String] = []
        for name in context.library.functionNames where name.hasPrefix("fragment_") { names.append(name) }
        XCTAssertGreaterThan(names.count, 20)
        let keys = names.map { PipelineKey.render(entry: $0, format: .rgba16Float, blend: false) }
        cache.prewarm(keys)
        XCTAssertGreaterThan(cache.prewarmInFlight, 0, "prewarm returned before the compiles ended")
        // A lookup during the prewarm works: it compiles the key itself or finds the result.
        _ = try cache.pipeline(entry: names[0], format: .rgba16Float, blend: false)
        cache.waitForPrewarm()
        XCTAssertEqual(cache.prewarmInFlight, 0)
        cache.resetLookupMisses()
        for name in names { _ = try cache.pipeline(entry: name, format: .rgba16Float, blend: false) }
        XCTAssertEqual(cache.lookupMisses, 0, "a prewarmed key is cached")
    }

    /// A key whose function is missing is skipped without a crash, and a second prewarm of a cached key starts nothing.
    func testPrewarmSkipsMissingAndCachedKeys() throws {
        let device = try device()
        let cache = try MetalContext(device: device).pipelines
        cache.prewarm([.compute(name: "kernelDoesNotExist"), .render(entry: "fragment_DoesNotExist", format: .rgba16Float, blend: false)])
        cache.waitForPrewarm()
        XCTAssertThrowsError(try cache.compute(name: "kernelDoesNotExist"))
        let key = PipelineKey.render(entry: "fragment_Blit", format: .rgba16Float, blend: true)
        cache.prewarm([key])
        cache.waitForPrewarm()
        cache.prewarm([key])
        XCTAssertEqual(cache.prewarmInFlight, 0)
    }
}
