import Metal
import XCTest
@testable import LumenEngine

/// I-REN-14: a lens pipeline built without the features a draw does not use, and a pass drawn only inside the box a later
/// transform reads, give the pixels of the full render.
final class FragmentVariantTests: XCTestCase {
    private let size = RenderSize(width: 480, height: 270)

    /// A loud, steady voice: every audio-driven prop of the sermon videos sits well above its base.
    private func loudVoice(seconds: Double = 20) -> AudioAnalysis {
        let frames = Int(seconds * 30), bands = 16
        return AudioAnalysis(frameRate: 30, bandCount: bands, duration: seconds,
                             levels: [Float](repeating: 0.8, count: frames), bands: [Float](repeating: 0.6, count: frames * bands))
    }

    private func render(_ scene: Fixtures.AppScene, times: [Double], audio: AudioAnalysis?, variants: Bool, regions: Bool) throws
        -> (frames: [FrameReadback], demandBoxes: [Int]) {
        let renderer = try ShaderRenderer()
        renderer.variantsEnabled = variants
        renderer.regionsEnabled = regions
        try renderer.setScene(contentsOf: scene.file, assetDirectory: scene.assets)
        if let audio { renderer.setAudioAnalysis(audio) }
        var frames: [FrameReadback] = []
        var boxes: [Int] = []
        for time in times {
            renderer.setTime(time)
            frames.append(try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size)))
            boxes.append(renderer.lastFrameDemandBoxes)
        }
        return (frames, boxes)
    }

    /// One lens scene of each library category (at most 8), the sermon videos first.
    private func lensScenes() throws -> [Fixtures.AppScene] {
        var seen: Set<String> = []
        var result: [Fixtures.AppScene] = []
        let all = try Fixtures.appScenes(folder: "ncbf").sorted { ($0.library == "ncbf-sermon-videos" ? 0 : 1) < ($1.library == "ncbf-sermon-videos" ? 0 : 1) }
        for scene in all where result.count < 8 {
            guard seen.insert("\(scene.library)/\(scene.category)").inserted,
                  let text = try? String(contentsOf: scene.file, encoding: .utf8), text.contains("\"LensDistortion\"") else { continue }
            result.append(scene)
        }
        XCTAssertFalse(result.isEmpty, "no library scene uses LensDistortion")
        return result
    }

    func testLensVariantsGiveThePixelsOfTheFullShader() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for scene in try lensScenes() {
            let audio = scene.document.audio == nil ? nil : loudVoice()
            let full = try render(scene, times: [3, 7.5], audio: audio, variants: false, regions: true).frames
            let lean = try render(scene, times: [3, 7.5], audio: audio, variants: true, regions: true).frames
            for (a, b) in zip(full, lean) {
                var sum: Float = 0, over = 0, count = 0
                for (p, q) in zip(a.pixels, b.pixels) {
                    for d in [abs(p.x - q.x), abs(p.y - q.y), abs(p.z - q.z), abs(p.w - q.w)] {
                        sum += d
                        if d > 1e-3 { over += 1 }
                        count += 1
                    }
                }
                // Float rounding only: a pixel whose tap count sits on a rounding edge may take the next count.
                XCTAssertLessThan(sum / Float(count), 2e-5, "\(scene.id): mean difference")
                XCTAssertLessThan(Float(over) / Float(count), 0.005, "\(scene.id): share of channels off by more than 1e-3")
            }
        }
    }

    func testDemandBoxesGiveThePixelsOfTheFullRender() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let scene = try XCTUnwrap(try Fixtures.appScenes(folder: "ncbf").first { $0.library == "ncbf-sermon-videos" })
        let times = [3.0, 3.1, 7.5]
        let full = try render(scene, times: times, audio: loudVoice(), variants: false, regions: false)
        let boxed = try render(scene, times: times, audio: loudVoice(), variants: false, regions: true)
        XCTAssertGreaterThan(boxed.demandBoxes.max() ?? 0, 0, "the lens under the zoomed transform draws a box")
        for (index, (a, b)) in zip(full.frames, boxed.frames).enumerated() {
            XCTAssertTrue(a.pixels == b.pixels, "\(scene.id) frame \(index): a demand box changes no pixel")
        }
    }

    func testTransformReadBox() {
        var u = NodeUniforms()
        u.p0 = SIMD4(1.08, 0, 0, 0)
        u.p1 = SIMD4(0.5, 0.5, 2, 0)
        let box = PassExecutor.transformReadBox(u, aspect: 16.0 / 9.0, width: 1920, height: 1080)
        let inset = 0.5 - 0.5 / 1.08
        XCTAssertEqual(box, PassExecutor.PixelBox(x0: Int((inset * 1920).rounded(.down)) - 2, y0: Int((inset * 1080).rounded(.down)) - 2,
                                                  x1: Int(((1 - inset) * 1920).rounded(.up)) + 2, y1: Int(((1 - inset) * 1080).rounded(.up)) + 2))
        // Mirror edges past the texture can read anywhere.
        u.p0 = SIMD4(0.9, 0, 0, 0)
        XCTAssertNil(PassExecutor.transformReadBox(u, aspect: 16.0 / 9.0, width: 1920, height: 1080))
        // Transparent edges read only inside the unit square.
        u.p1.z = 1
        XCTAssertEqual(PassExecutor.transformReadBox(u, aspect: 16.0 / 9.0, width: 1920, height: 1080),
                       PassExecutor.PixelBox(x0: 0, y0: 0, x1: 1920, y1: 1080))
    }

    func testLensMaskFollowsTheShaderTests() {
        var call = DrawCall(targetKey: "rtt:a", entry: "fragment_LensDistortion", reads: [], uniforms: NodeUniforms(), label: "")
        call.extended = [SIMD4(0, 0.35, 0.4, 1), SIMD4(0, 0, -1, -1), SIMD4(1, 0, 0, 0)]
        call.uniforms.p0.w = 0
        XCTAssertEqual(FragmentVariant.mask(for: call), 0)
        call.extended[0].x = -0.2
        call.extended[1] = SIMD4(0, 1, -1, 3)
        call.uniforms.p3 = SIMD4(0.6, 0.1, 0, 0)
        call.uniforms.color = SIMD4(0.3, 0.5, 0.2, 0.1)
        call.uniforms.p0.w = -1
        typealias L = FragmentVariant.Lens
        XCTAssertEqual(FragmentVariant.mask(for: call),
                       L.edgePull | L.edgeChroma | L.tiltShift | L.circle | L.noise | L.grainMixer | L.grainOverlay | L.swirl | L.bias)
        XCTAssertEqual(FragmentVariant.constant(for: call, enabled: false), FragmentVariant.all)
        call.entry = "fragment_Vibrance"
        XCTAssertEqual(FragmentVariant.constant(for: call, enabled: true), 0)
    }
}
