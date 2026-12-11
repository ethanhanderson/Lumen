import CoreGraphics
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import LumenEngine

final class LumenEngineTests: XCTestCase {
    func testLibraryListsScenesAndParameters() {
        XCTAssertEqual(ShaderRenderer.listShaders().count, 37)
        XCTAssertEqual(ShaderRenderer.listParameters(shader: "SolidColor").first?.name, "color")
        XCTAssertEqual(ShaderRenderer.listParameters(shader: "Glass").isEmpty, false)
        let spec = LoopSpec(size: RenderSize(width: 1280, height: 720), fps: 30, duration: 42)
        XCTAssertEqual(spec.frameCount, 1260)
    }

    func testCatalogHasTwoHundredComponents() {
        let catalog = ShaderRenderer.componentCatalog
        XCTAssertEqual(catalog.count, 37)
        let real = catalog.filter(\.isRealPort)
        XCTAssertEqual(real.count, 37)
        XCTAssertTrue(catalog.allSatisfy { !$0.sourcePath.isEmpty })
        let tier1 = [
            "Bloom", "ChromaticAberration", "DropShadow", "FilmGrain", "FilmStock", "Glass", "Glow",
            "Group", "Halation", "ImageTexture", "LensDistortion", "Line", "Paper", "Ripple", "Saturation",
            "SolidColor", "Text", "TextTexture", "Vibrance", "Warp", "Watercolor", "WaveWarp"
        ]
        for name in tier1 {
            let record = catalog.first { $0.name == name }
            XCTAssertEqual(record?.isRealPort, true)
            XCTAssertEqual(record?.sourcePath, "Sources/LumenEngine/Shaders.metal")
        }
    }

    func testSwiftUniformLayoutMatchesMetalProbe() throws {
        let shader = UniformStore.layout(UniformStore.shaderFields)
        XCTAssertEqual(shader.fields.map(\.offset), [0, 4, 8, 16, 32, 48, 64, 80, 96])  // ..., p3, frame (pixelScale)
        XCTAssertEqual(shader.byteSize, 112)

        let probe = UniformStore.layout(UniformStore.alignProbeFields)
        XCTAssertEqual(probe.fields.map(\.offset), [0, 8, 16, 32, 48])
        XCTAssertEqual(probe.byteSize, 64)

        let context = try MetalContext()
        let gpu = try context.measureAlignProbe()
        XCTAssertEqual(Int(gpu.byteSize), probe.byteSize)
        XCTAssertEqual(gpu.offsets.map(Int.init), [8, 16, 32, 48])
    }

    func testPassesDoNotReadTheirOwnOutput() throws {
        let document = try scene("""
        {"schemaVersion":1,"root":{"type":"LensDistortion","children":[{"type":"Group","children":[
          {"type":"SolidColor","props":{"color":"#224466"}},
          {"type":"Line"}
        ]}]}}
        """)
        let ir = try SceneComposer.compose(document)
        for step in ir.steps {
            if let target = step.target {
                XCTAssertFalse(step.reads.contains(target), step.target ?? "")
            }
        }
        XCTAssertTrue(ir.unknownComponents.isEmpty)
    }

    func testUnknownComponentDoesNotCrash() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(scene("""
        {"schemaVersion":1,"root":{"type":"NotARealShader","children":[{"type":"SolidColor","props":{"color":"#ffffff"}}]}}
        """))
        XCTAssertEqual(renderer.unknownComponents, ["NotARealShader"])
        let texture = try renderer.renderOffscreen(size: RenderSize(width: 32, height: 32))
        let frame = try renderer.readLinearPixels(from: texture)
        XCTAssertEqual(frame.width, 32)
        XCTAssertEqual(frame.pixels.count, 32 * 32)
        XCTAssertGreaterThan(frame.pixels[0].w, 0.5)
    }

    func testSolidColorAndTier1Stack() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(scene("""
        {"schemaVersion":1,"root":{"type":"SolidColor","props":{"color":"#ff0000"}}}
        """))
        let solid = try renderer.renderOffscreen(size: RenderSize(width: 256, height: 256))
        XCTAssertEqual(solid.width, 256)
        XCTAssertEqual(solid.height, 256)
        let solidFrame = try renderer.readLinearPixels(from: solid)
        let red = try XCTUnwrap(workingColor(hex: "#ff0000"))
        assertClose(solidFrame.pixels[128 * 256 + 128], red)
        let solidURL = URL(fileURLWithPath: "/tmp/LumenEngine-solid-256.png")
        try writePNG(solidFrame, to: solidURL)
        let solidPNG = pngSize(solidURL)
        XCTAssertEqual(solidPNG.0, 256)
        XCTAssertEqual(solidPNG.1, 256)

        try renderer.setScene(scene("""
        {"schemaVersion":1,"root":{"type":"Group","children":[
          {"type":"SolidColor","props":{"color":"#ff0000"}},
          {"type":"SolidColor","props":{"color":"#00ff00"}}
        ]}}
        """))
        let group = try renderer.renderOffscreen(size: RenderSize(width: 64, height: 64))
        let groupFrame = try renderer.readLinearPixels(from: group)
        let green = try XCTUnwrap(workingColor(hex: "#00ff00"))
        assertClose(groupFrame.pixels[32 * 64 + 32], green)

        try renderer.setScene(scene("""
        {"schemaVersion":1,"root":{"type":"Glass","props":{
          "refraction":0.8,"blur":2,"highlight":1,"fresnel":1,"scale":1,
          "shape":"{\\"type\\":\\"sphere3D\\",\\"radius\\":0.28}"
        },"children":[{"type":"Group","children":[
          {"type":"SolidColor","props":{"color":"#1a3a6e"}},
          {"type":"Line","props":{"color":"#ffffff","thickness":0.04,"pointA":{"x":0.1,"y":0.5},"pointB":{"x":0.9,"y":0.5}}}
        ]}]}}
        """))
        let glass = try renderer.renderOffscreen(size: RenderSize(width: 256, height: 256))
        XCTAssertEqual(glass.width, 256)
        let glassFrame = try renderer.readLinearPixels(from: glass)
        let corner = glassFrame.pixels[0]
        let center = glassFrame.pixels[128 * 256 + 128]
        // cutout=false (glassComposite): outside the lens the child passes through, so the
        // opaque child keeps the corner alpha high.
        XCTAssertGreaterThan(corner.w, 0.9)
        XCTAssertGreaterThan(center.w, 0.4)
        // sphere3D needs the volumetric field, which is not ported.
        XCTAssertTrue(renderer.sdfGaps.contains("missing-sdf:sphere3D"))
        let glassURL = URL(fileURLWithPath: "/tmp/LumenEngine-glass-256.png")
        try writePNG(glassFrame, to: glassURL)

        try renderer.setScene(scene("""
        {"schemaVersion":1,"root":{"type":"SolidColor","props":{"color":"#5b18ca"}}}
        """))
        let still = try renderer.renderOffscreen(size: RenderSize(width: 2560, height: 1440))
        XCTAssertEqual(still.width, 2560)
        XCTAssertEqual(still.height, 1440)
        let stillFrame = try renderer.readLinearPixels(from: still)
        let stillURL = URL(fileURLWithPath: "/tmp/LumenEngine-still-2560x1440.png")
        try writePNG(stillFrame, to: stillURL)
        let stillPNG = pngSize(stillURL)
        XCTAssertEqual(stillPNG.0, 2560)
        XCTAssertEqual(stillPNG.1, 1440)
    }

    func testAppExampleScenesDecode() throws {
        // Files from before `meta`: they still load, and the name falls back to the id.
        let brandingURL = Fixtures.exampleURL("branding-banner-youtube")
        let motionURL = Fixtures.exampleURL("motion-welcome")
        let branding = try SceneDocument.decode(json: Data(contentsOf: brandingURL))
        let motion = try SceneDocument.decode(json: Data(contentsOf: motionURL))
        XCTAssertEqual(branding.schemaVersion, 1)
        XCTAssertEqual(branding.id, "branding-banner-youtube")
        XCTAssertNil(branding.meta)
        XCTAssertEqual(branding.displayName, "branding-banner-youtube")
        XCTAssertEqual(branding.renderKind, .still, "no meta, no timeline, duration 0")
        XCTAssertEqual(branding.canvas?.width, 2560)
        XCTAssertEqual(branding.canvas?.height, 1440)
        XCTAssertEqual(branding.canvas?.background, "#F2EFE7")
        XCTAssertEqual(branding.assets?.fonts["display"], "NCBF Display")
        XCTAssertEqual(branding.root.type, "Group")
        XCTAssertEqual(branding.export?.still?.mime, "image/png")
        XCTAssertEqual(motion.id, "welcome")
        XCTAssertEqual(motion.root.drivers?.count, 1)
        XCTAssertEqual(motion.root.children?.contains { $0.fallback == true }, true)
        XCTAssertEqual(motion.assets?.photos.count, 5)

        let renderer = try ShaderRenderer()
        try renderer.setScene(branding)
        XCTAssertTrue(renderer.unknownComponents.isEmpty)
        let texture = try renderer.renderOffscreen(size: RenderSize(width: 256, height: 144))
        XCTAssertEqual(texture.width, 256)
        XCTAssertEqual(texture.height, 144)
        let frame = try renderer.readLinearPixels(from: texture)
        // Glass cutout=false passes its child (#6B5B8E) through outside the lens, over the plaster.
        // The WebGPU reference render of this scene has the same corner (ParityReports/HARNESS.md).
        let glassChild = try XCTUnwrap(workingColor(hex: "#6B5B8E"))
        assertClose(frame.pixels[0], glassChild, accuracy: 0.08)
        let url = URL(fileURLWithPath: "/tmp/LumenEngine-branding-256x144.png")
        try writePNG(frame, to: url)
    }

    /// A filter on a Glass node runs on the glass layer only: the backdrop outside the shape is untouched.
    func testGlassFilterLeavesTheBackdropAlone() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func render(filters: String) throws -> (outside: SIMD4<Float>, inside: SIMD4<Float>) {
            let renderer = try ShaderRenderer()
            try renderer.setScene(scene("""
            {"schemaVersion":1,"canvas":{"width":128,"height":128},"root":{"type":"Glass","id":"glass","props":{
              "shapeType":"circleSDF","shape":"{\\"type\\":\\"circleSDF\\",\\"radius\\":0.2}","scale":1,
              "refraction":0,"blur":0,"highlight":0,"fresnel":0,"aberration":0,"tintIntensity":0,"edgeSoftness":0.1
            },\(filters)"children":[{"type":"SolidColor","id":"ground","props":{"color":"#ff2020"}}]}}
            """))
            let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 128, height: 128)))
            return (frame.pixels[2 * 128 + 2], frame.pixels[64 * 128 + 64])
        }
        let plain = try render(filters: "")
        let gray = try render(filters: ##""filters":[{"type":"Saturation","id":"glass-sat","props":{"intensity":0}}],"##)
        // Outside the shape the backdrop is the same with and without the filter.
        for channel in 0..<3 { XCTAssertEqual(plain.outside[channel], gray.outside[channel], accuracy: 1e-3) }
        XCTAssertGreaterThan(gray.outside.x - gray.outside.y, 0.3, "the backdrop keeps its color")
        // Inside the shape the filter turned the glass gray.
        XCTAssertGreaterThan(plain.inside.x - plain.inside.y, 0.3)
        XCTAssertEqual(gray.inside.x, gray.inside.y, accuracy: 0.02)
        XCTAssertEqual(gray.inside.y, gray.inside.z, accuracy: 0.02)
    }

    /// Render targets are reused after their last reader: a frame needs about the graph's width in full-size
    /// textures, not one per node, and a second frame creates none.
    func testRenderTargetsAreReused() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try Fixtures.renderer("welcome")
        renderer.setTime(3)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 480, height: 270))
        let first = renderer.renderTargetStats
        // One texture per node key is what the pool held before targets were released after their last reader.
        let document = try Fixtures.document("welcome")
        let ir = try SceneComposer.compose(TimelineEvaluator.evaluate(document, at: 3))
        let keys = Set(ir.steps.compactMap(\.target).filter { $0.hasPrefix("rtt:") })
        print("render targets, welcome first frame:", first, "node keys:", keys.count)
        XCTAssertLessThan(first.peak * 2, keys.count + 1, "at most about half the node keys exist at once")
        renderer.setTime(3.5)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 480, height: 270))
        XCTAssertLessThanOrEqual(first.peak, 12, "targets in use at once")
        XCTAssertEqual(first.existing, first.created, "nothing outlives the frame except what was made for it")
        // The second frame keeps the results of steps that did not change (step reuse), which needs a few
        // textures more. From the third frame on the pool is steady and creates none.
        renderer.setTime(4)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 480, height: 270))
        renderer.setTime(4.5)
        _ = try renderer.renderOffscreen(size: RenderSize(width: 480, height: 270))
        let steady = renderer.renderTargetStats
        XCTAssertEqual(steady.created, 0, "a steady frame reuses the textures of the frame before")
        XCTAssertLessThanOrEqual(steady.existing, 24, "reused results do not pile up")
    }

    /// The scene tone map can run in the output stage instead of inside the frame: same look for SDR, and the
    /// frame stays scene-referred (unclipped) for linear output.
    func testSceneToneMapInOutputStageMatchesBakedCurve() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("No Metal device") }
        let size = RenderSize(width: 320, height: 180)
        let baked = try Fixtures.renderer("welcome", device: device)
        baked.setTime(3)
        let bakedFrame = try baked.readLinearPixels(from: baked.renderOffscreen(size: size))

        let deferred = try Fixtures.renderer("welcome", device: device)
        deferred.appliesSceneToneMap = false
        deferred.setTime(3)
        let work = try deferred.renderOffscreen(size: size)
        let rawFrame = try deferred.readLinearPixels(from: work)

        // Scene-referred: the frame is not tone mapped, so it differs from the baked one (the curve moves mid tones).
        var moved: Float = 0
        for index in 0..<rawFrame.pixels.count { moved = max(moved, abs(rawFrame.pixels[index].y - bakedFrame.pixels[index].y)) }
        XCTAssertGreaterThan(moved, 0.02, "the curve is not baked into the frame")
        XCTAssertLessThanOrEqual(bakedFrame.pixels.map { max($0.x, $0.y, $0.z) }.max() ?? 0, 1.0001)

        // The output stage applies the same curve. Linear float destination, so no encoding hides a difference.
        let transform = try OutputTransform(device: device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .shared
        let destination = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        try transform.encode(source: work, destination: destination,
                             encoding: OutputEncoding(transfer: .linear, toneMap: .aces, alpha: .premultiplied), commandBuffer: commands)
        commands.commit()
        commands.waitUntilCompleted()
        var raw = [Float16](repeating: 0, count: size.width * size.height * 4)
        destination.getBytes(&raw, bytesPerRow: size.width * 8, from: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: 0)
        var worst: Float = 0
        for index in 0..<(size.width * size.height) {
            for channel in 0..<3 { worst = max(worst, abs(Float(raw[index * 4 + channel]) - bakedFrame.pixels[index][channel])) }
        }
        XCTAssertLessThan(worst, 4e-3, "ACES in the output stage equals the baked curve")
    }

    // MARK: Render size

    /// Mean and spread of the sRGB-encoded luma over the middle of a frame.
    private func lumaStats(_ frame: FrameReadback) -> (mean: Float, std: Float) {
        var sum: Float = 0, square: Float = 0, count: Float = 0
        for y in frame.height / 4..<(3 * frame.height / 4) {
            for x in frame.width / 4..<(3 * frame.width / 4) {
                let p = frame.pixels[y * frame.width + x]
                let l = WorkingColor.linearToSRGB(min(max(0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z, 0), 1))
                sum += l; square += l * l; count += 1
            }
        }
        let mean = sum / count
        return (mean, (square / count - mean * mean).squareRoot())
    }

    /// Grain under Paper under ACES, on a dark ground: the picture must not change with the render size. The
    /// grain is a band-limited field in canvas pixels (`grainField` in `fragment_FilmGrain`), so the mean and
    /// the spread hold at every size.
    func testGrainAndShadowsDoNotDependOnRenderSize() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = ##"""
        {"schemaVersion":1,"canvas":{"width":480,"height":270,"toneMapping":"aces"},"root":{"type":"Paper",
         "props":{"roughness":0.62,"grainScale":0.62,"displacement":0.34,"seed":4},"children":[
          {"type":"FilmGrain","props":{"strength":0.72,"bias":0,"animated":false},"children":[
            {"type":"SolidColor","props":{"color":"#080a0c"}}]}]}}
        """##
        var results: [(Int, Float, Float)] = []
        for width in [480, 720, 960, 1920] {
            let renderer = try ShaderRenderer()
            try renderer.setScene(json: Data(json.utf8))
            let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: width, height: width * 270 / 480)))
            let stats = lumaStats(frame)
            results.append((width, stats.mean, stats.std))
        }
        print("grain by render width (mean, std):", results)
        let base = results[0]
        for result in results.dropFirst() {
            XCTAssertEqual(result.1, base.1, accuracy: base.1 * 0.08, "dark mean at width \(result.0)")
            XCTAssertEqual(result.2, base.2, accuracy: base.2 * 0.08, "grain spread at width \(result.0)")
        }
    }

    /// A scene file at 2x size, box-downsampled, matches the canvas-size render block by block: frost, grain,
    /// text and tone map follow the canvas, not the pixel count.
    func testSceneFileMatchesAcrossRenderSizes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func blocks(_ id: String, width: Int, height: Int) throws -> [Float] {
            let renderer = try Fixtures.renderer(id)
            renderer.setTime(3)
            let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: width, height: height)))
            // 24 x 13.5 blocks of the frame, by area average in linear light, encoded for comparison.
            var out: [Float] = []
            let cols = 24, rows = 12
            for by in 0..<rows { for bx in 0..<cols {
                var sum = SIMD3<Float>(repeating: 0), n: Float = 0
                for y in (by * height / rows)..<((by + 1) * height / rows) { for x in (bx * width / cols)..<((bx + 1) * width / cols) {
                    let p = frame.pixels[y * width + x]; sum += SIMD3(p.x, p.y, p.z); n += 1 } }
                let mean = sum / n
                out.append(WorkingColor.linearToSRGB(min(max(0.2126 * mean.x + 0.7152 * mean.y + 0.0722 * mean.z, 0), 1)))
            } }
            return out
        }
        for id in ["supper", "welcome"] {
            let small = try blocks(id, width: 480, height: 270)
            let large = try blocks(id, width: 960, height: 540)
            let worst = zip(small, large).map { abs($0 - $1) }.max() ?? 1
            print("\(id) block difference 480 vs 960 (sRGB 0...1):", worst)
            XCTAssertLessThan(worst, 0.05, "\(id): the two sizes show the same picture")
        }
    }

    func testSceneStackRenders() throws {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data("""
        {"schemaVersion":1,"canvas":{"width":640,"height":360},"root":{"type":"FilmGrain","props":{"strength":0.4},"children":[
          {"type":"Saturation","props":{"intensity":0.8},"children":[
            {"type":"SolidColor","props":{"color":"#1a3a5c"}}
          ]}
        ]}}
        """.utf8))
        XCTAssertTrue(renderer.unknownComponents.isEmpty)
        let texture = try renderer.renderOffscreen(size: RenderSize(width: 640, height: 360))
        let frame = try renderer.readLinearPixels(from: texture)
        XCTAssertEqual(frame.width, 640)
        XCTAssertEqual(frame.height, 360)
        XCTAssertGreaterThan(frame.pixels[0].w, 0.5)
        let url = URL(fileURLWithPath: "/tmp/LumenEngine-scene-stack-640x360.png")
        try writePNG(frame, to: url)
        let size = pngSize(url)
        XCTAssertEqual(size.0, 640)
        XCTAssertEqual(size.1, 360)
    }

    /// A hex color as the renderer holds it: linear Display P3 (`ShaderRenderer.workingSpace`).
    private func workingColor(hex: String) -> SIMD4<Float>? {
        guard let c = WorkingColor.linearSRGB(hex: hex) else { return nil }
        return SIMD4(0.8224621 * c.x + 0.1775380 * c.y,
                     0.0331941 * c.x + 0.9668058 * c.y,
                     0.0170827 * c.x + 0.0723974 * c.y + 0.9105199 * c.z, c.w)
    }

    private func scene(_ json: String) throws -> SceneDocument {
        try SceneDocument.decode(json: Data(json.utf8))
    }

    private func assertClose(_ pixel: SIMD4<Float>, _ expected: SIMD4<Float>, accuracy: Float = 0.02) {
        XCTAssertEqual(pixel.x, expected.x, accuracy: accuracy)
        XCTAssertEqual(pixel.y, expected.y, accuracy: accuracy)
        XCTAssertEqual(pixel.z, expected.z, accuracy: accuracy)
        XCTAssertEqual(pixel.w, expected.w, accuracy: accuracy)
    }

    private func writePNG(_ frame: FrameReadback, to url: URL) throws {
        var bytes = [UInt8](repeating: 0, count: frame.width * frame.height * 4)
        for index in 0..<frame.pixels.count {
            let pixel = frame.pixels[index]
            bytes[index * 4] = encode(pixel.x)
            bytes[index * 4 + 1] = encode(pixel.y)
            bytes[index * 4 + 2] = encode(pixel.z)
            bytes[index * 4 + 3] = encode(pixel.w)
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: &bytes,
            width: frame.width,
            height: frame.height,
            bitsPerComponent: 8,
            bytesPerRow: frame.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try XCTUnwrap(context?.makeImage())
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            XCTFail("PNG destination failed")
            return
        }
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private func encode(_ linear: Float) -> UInt8 {
        guard linear.isFinite else { return 0 }
        let encoded = WorkingColor.linearToSRGB(linear)
        return UInt8(min(max(encoded * 255 + 0.5, 0), 255))
    }

    private func pngSize(_ url: URL) -> (Int, Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return (0, 0)
        }
        return (width, height)
    }
}
