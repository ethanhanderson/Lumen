import Metal
import XCTest
@testable import LumenEngine

/// Step reuse between frames and region-limited text passes: a frame drawn with them must equal the frame drawn without.
final class StepReuseTests: XCTestCase {
    private func frames(scene: URL, assets: URL, optimized: Bool, times: [Double], size: RenderSize) throws -> ([FrameReadback], [(executed: Int, skipped: Int)]) {
        let renderer = try ShaderRenderer()
        renderer.stepCacheEnabled = optimized
        renderer.regionsEnabled = optimized
        try renderer.setScene(contentsOf: scene, assetDirectory: assets)
        var out: [FrameReadback] = []
        var counts: [(executed: Int, skipped: Int)] = []
        for time in times {
            renderer.setTime(time)
            out.append(try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size)))
            counts.append(renderer.lastFrameStepCounts)
        }
        return (out, counts)
    }

    private func check(scene: URL, assets: URL, times: [Double], expectReuse: Bool = true) throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let size = RenderSize(width: 480, height: 270)
        let (reference, _) = try frames(scene: scene, assets: assets, optimized: false, times: times, size: size)
        let (reused, counts) = try frames(scene: scene, assets: assets, optimized: true, times: times, size: size)
        for (index, (a, b)) in zip(reference, reused).enumerated() {
            var worst: Float = 0
            for (p, q) in zip(a.pixels, b.pixels) {
                worst = max(worst, abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z), abs(p.w - q.w))
            }
            XCTAssertLessThan(worst, 2e-3, "\(scene.lastPathComponent) frame \(index) at t=\(times[index]) differs from the full render")
        }
        if expectReuse {
            XCTAssertGreaterThan(counts.dropFirst(2).map(\.skipped).max() ?? 0, 5, "\(scene.lastPathComponent): later frames reuse steps")
        }
    }

    /// Before, during and after the first photo fade, with the glass tilt moving all the time.
    private var fadeTimes: [Double] { stride(from: 5.0, through: 10.0, by: 0.25).map { $0 } }

    func testWelcomeFramesEqualTheFullRender() throws {
        try check(scene: Fixtures.sceneURL("welcome"), assets: Fixtures.assets("welcome"), times: fadeTimes)
    }

    func testSupperFramesEqualTheFullRender() throws {
        try check(scene: Fixtures.sceneURL("supper"), assets: Fixtures.assets("supper"), times: fadeTimes)
    }

    /// `releaseIdle` frees the per-pass textures and the step cache: the next frame is a full render with the same pixels.
    func testReleaseIdleKeepsPixelsAndDropsStepReuse() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let size = RenderSize(width: 480, height: 270)
        let renderer = try ShaderRenderer()
        try renderer.setScene(contentsOf: Fixtures.sceneURL("welcome"), assetDirectory: Fixtures.assets("welcome"))
        renderer.setTime(7)
        let first = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size))
        _ = try renderer.renderOffscreen(size: size)
        XCTAssertGreaterThan(renderer.lastFrameStepCounts.skipped, 0, "a second frame at the same time reuses steps")
        renderer.releaseIdle()
        let after = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size))
        XCTAssertEqual(renderer.lastFrameStepCounts.skipped, 0, "the frame after releaseIdle is a full render")
        XCTAssertEqual(first.pixels.count, after.pixels.count)
        var worst: Float = 0
        for (p, q) in zip(first.pixels, after.pixels) { worst = max(worst, abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z), abs(p.w - q.w)) }
        XCTAssertLessThan(worst, 2e-3, "releaseIdle changes no pixel")
    }

    /// The scenes of the app library (shadows, text layers with a fringe, a clock that turns over every second).
    func testLibrarySceneFramesEqualTheFullRender() throws {
        for name in ["welcome", "service", "supper"] {
            let scene = try Fixtures.appScene(name)
            // Across a second boundary (the clock), and a fade.
            let times = stride(from: 5.6, through: 7.4, by: 0.1).map { $0 }
            try check(scene: scene.file, assets: scene.assets, times: times)
        }
    }
}
