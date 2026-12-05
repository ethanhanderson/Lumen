import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// `SceneTimeline` evaluation, node opacity, and the animated Live/Service plates.
final class TimelineTests: XCTestCase {
    // MARK: Evaluation

    func testKeyframesHoldEaseAndLoop() {
        let track = TimelineTrack(target: "n.opacity", keys: [
            TimelineKey(t: 0, v: 0, ease: .hold),
            TimelineKey(t: 7, v: 0, ease: .smooth),
            TimelineKey(t: 8.4, v: 1)
        ], loop: 8.4)
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 3), 0)
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 7.7)!, 0.5, accuracy: 1e-9)     // smoothstep(0.5)
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 7.35)!, 0.15625, accuracy: 1e-9) // smoothstep(0.25)
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 8.4 + 7.7)!, 0.5, accuracy: 1e-9) // loops
    }

    /// A hold segment ends in a switch (a layer turns on): its end time is warmed; an eased segment's middle is.
    func testWarmupTimesIncludeHoldSwitches() throws {
        let json = #"""
        {"schemaVersion":1,"canvas":{"width":8,"height":8},"root":{"type":"SolidColor","id":"s"},
         "timeline":{"tracks":[
           {"target":"s.opacity","keys":[{"t":0,"v":0,"ease":"hold"},{"t":4.95,"v":1}]},
           {"target":"s.scale","keys":[{"t":2,"v":0,"ease":"smooth"},{"t":4,"v":1}]}]}}
        """#
        let document = try SceneDocument.decode(json: Data(json.utf8))
        XCTAssertEqual(TimelineEvaluator.warmupTimes(document), [0, 3, 4.95])
    }

    func testWaveIsClamped() {
        let track = TimelineTrack(target: "lens.center.x", wave: TimelineWave(shape: .sin, base: 0.7, amplitude: 0.03, rate: 0.07,
                                                                             min: 0.28, max: 0.72))
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 0)!, 0.7, accuracy: 1e-12)
        // sin peaks at t = π / (2 × 0.07): 0.7 + 0.03 clamps to 0.72.
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: Double.pi / 0.14)!, 0.72, accuracy: 1e-12)
    }

    func testAutoAnimateMatchesLibraryFormula() {
        // kit/sdf3d.ts: globalT = t × speed × 0.2; ping-pong folds; sine easing; min + phase × (max − min).
        let fields: [String: JSONValue] = ["type": .string("auto-animate"), "mode": .string("ping-pong"),
                                           "outputMin": .number(6), "outputMax": .number(14),
                                           "speed": .number(5.0 / 42), "easing": .string("sine")]
        XCTAssertEqual(TimelineEvaluator.autoAnimate(fields, time: 0)!, 6, accuracy: 1e-9)
        XCTAssertEqual(TimelineEvaluator.autoAnimate(fields, time: 21)!, 14, accuracy: 1e-9)   // halfway: peak
        XCTAssertEqual(TimelineEvaluator.autoAnimate(fields, time: 42)!, 6, accuracy: 1e-9)    // full cycle
        XCTAssertEqual(TimelineEvaluator.autoAnimate(fields, time: 10.5)!, 10, accuracy: 1e-9) // sine(0.5) = 0.5
    }

    func testEvaluateWritesNestedFieldsAndResolvesAutoAnimate() {
        let document = SceneDocument(
            root: SceneNode(type: "Group", id: "root", props: [:], children: [
                SceneNode(type: "LensDistortion", id: "lens", props: ["center": .object(["x": .number(0.5), "y": .number(0.5)])]),
                SceneNode(type: "Glass", id: "glass", props: ["shape": .object([
                    "type": .string("svgExtrude3D"),
                    "rotX": .object(["type": .string("auto-animate"), "outputMin": .number(0), "outputMax": .number(10),
                                     "speed": .number(1), "mode": .string("loop"), "easing": .string("linear")])
                ])])
            ]),
            timeline: SceneTimeline(tracks: [TimelineTrack(target: "lens.center.x", keys: [TimelineKey(t: 0, v: 0.3)])])
        )
        XCTAssertTrue(TimelineEvaluator.isAnimated(document))
        let evaluated = TimelineEvaluator.evaluate(document, at: 2.5)    // loop: 2.5 × 0.2 = 0.5 → 5
        let lens = evaluated.root.children![0].props!["center"]!
        XCTAssertEqual(lens, .object(["x": .number(0.3), "y": .number(0.5)]))
        guard case .object(let shape) = evaluated.root.children![1].props!["shape"]!,
              case .number(let rotX) = shape["rotX"]! else { return XCTFail("rotX was not resolved") }
        XCTAssertEqual(rotX, 5, accuracy: 1e-9)
    }

    func testOldScenesStillDecode() throws {
        let json = ##"{"schemaVersion":1,"root":{"type":"SolidColor","props":{"color":"#ff0000"}}}"##
        let document = try SceneDocument.decode(json: Data(json.utf8))
        XCTAssertNil(document.timeline)
        XCTAssertFalse(TimelineEvaluator.isAnimated(document))
    }

    // MARK: Opacity

    private func centerPixel(_ json: String, time: Double = 0) throws -> SIMD4<Float> {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        renderer.setTime(time)
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 64, height: 64)))
        return frame.pixels[32 * 64 + 32]
    }

    func testNodeOpacity() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func scene(_ opacity: Double) -> String {
            """
            {"schemaVersion":1,"root":{"type":"Group","id":"root","children":[
              {"type":"SolidColor","id":"under","props":{"color":"#0000ff"}},
              {"type":"Group","id":"layer","props":{"opacity":\(opacity)},"children":[
                {"type":"SolidColor","id":"over","props":{"color":"#ff0000"}}]}]}}
            """
        }
        // Colors read in the renderer's working space (linear Display P3), so compare against the full layer.
        let full = try centerPixel(scene(1))
        let hidden = try centerPixel(scene(0))
        XCTAssertEqual(hidden.x, 0, accuracy: 1e-3)
        XCTAssertGreaterThan(full.x, 0.5)
        let half = try centerPixel(scene(0.5))
        XCTAssertEqual(half.x, (full.x + hidden.x) / 2, accuracy: 4e-3)
        XCTAssertEqual(half.z, (full.z + hidden.z) / 2, accuracy: 4e-3)
        XCTAssertGreaterThan(hidden.z, full.z)
    }

    func testTimelineDrivesRender() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let json = """
        {"schemaVersion":1,"root":{"type":"Group","id":"root","children":[
          {"type":"SolidColor","id":"under","props":{"color":"#0000ff"}},
          {"type":"Group","id":"layer","props":{"opacity":0},"children":[
            {"type":"SolidColor","id":"over","props":{"color":"#ff0000"}}]}]},
         "timeline":{"tracks":[{"target":"layer.opacity","keys":[{"t":0,"v":0},{"t":2,"v":1}]}]}}
        """
        let start = try centerPixel(json, time: 0).x
        let middle = try centerPixel(json, time: 1).x
        let end = try centerPixel(json, time: 2).x
        XCTAssertEqual(start, 0, accuracy: 1e-3)
        XCTAssertEqual(middle, end * 0.5, accuracy: 4e-3)
        XCTAssertGreaterThan(end, 0.5)
    }

    // MARK: Plates

    func testWelcomeCyclesThroughEveryPhoto() throws {
        let document = try Fixtures.document("welcome")
        guard let timeline = document.timeline else {
            return XCTFail("welcome has no timeline")
        }
        let photos = document.root.allNodes.filter { $0.type == "ImageTexture" }
        XCTAssertEqual(photos.count, 5)
        // One photo per slot of loop / 5 seconds; photos dissolve slowly, so check the top layer that is more than
        // half visible (layers later in the list draw over earlier ones).
        let span = try XCTUnwrap(timeline.tracks.compactMap(\.loop).first) / 5
        for slot in 0..<5 {
            let evaluated = TimelineEvaluator.evaluate(document, at: Double(slot) * span + 3)
            let shown = evaluated.root.allNodes.filter { node in
                guard node.id?.hasPrefix("welcome-photo-layer-") == true else { return false }
                if case .number(let o) = node.props?["opacity"] { return o > 0.5 }
                return true
            }.compactMap(\.id)
            XCTAssertEqual(shown.last, "welcome-photo-layer-\(slot)", "slot \(slot): \(shown)")
        }
        XCTAssertFalse(timeline.tracks.isEmpty)
    }

    func testPhotoGroupsHoldTheirOwnLook() throws {
        for scene in try Fixtures.appScenes(folder: "ncbf", category: "live") + Fixtures.appScenes(folder: "ncbf", category: "services") where scene.id != "series" {
            let nodes = scene.document.root.allNodes
            let layers = nodes.filter { $0.id?.contains("-photo-layer-") == true }
            XCTAssertFalse(layers.isEmpty, scene.id)
            for layer in layers {
                // One group per photo: image, then film stock, then lens distortion, and nothing else.
                let chain = layer.allNodes.map(\.type).filter { $0 != "Group" }
                XCTAssertEqual(chain, ["LensDistortion", "FilmStock", "ImageTexture"], "\(scene.id) \(layer.id ?? "")")
            }
            // Each photo has its own lens, and it does not move.
            let lenses = nodes.filter { $0.type == "LensDistortion" }
            XCTAssertEqual(lenses.count, layers.count, scene.id)
            let looks = Set(lenses.map { "\($0.props?["spread"] ?? .null)|\($0.props?["lensBulge"] ?? .null)|\($0.props?["center"] ?? .null)" })
            XCTAssertEqual(looks.count, lenses.count, "\(scene.id): each photo has its own lens look")
            for track in scene.document.timeline?.tracks ?? [] {
                XCTAssertTrue(track.target.hasSuffix(".opacity") || track.target.contains("glass"),
                              "\(scene.id): only the cross fade (and glass tilt) animates: \(track.target)")
            }
        }
    }

    func testToneIsAFilterOnGlassOnly() throws {
        do {
            for scene in try Fixtures.allAppScenes() {
                let nodes = scene.document.root.allNodes
                XCTAssertFalse(nodes.contains { $0.type == "Saturation" || $0.type == "Vibrance" },
                               "\(scene.id): tone is not applied to a whole subtree")
                for glass in nodes where glass.type == "Glass" {
                    XCTAssertEqual(glass.filters?.map(\.type), ["Saturation", "Vibrance"], "\(scene.id) \(glass.id ?? "")")
                }
            }
        }
    }

    func testAnimatedFramesAreDeterministic() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        func frame(_ time: Double) throws -> [SIMD4<Float>] {
            // Photos are bare file names. The scene finds them in its own asset folder.
            let renderer = try Fixtures.renderer("welcome")
            renderer.setTime(time)
            return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 96, height: 54))).pixels
        }
        XCTAssertEqual(try frame(7.7), try frame(7.7))
        XCTAssertNotEqual(try frame(3), try frame(11), "a different slot shows a different photo")
    }
}

// MARK: Eases, markers and the audio drive
extension TimelineTests {
    func testEaseEndpoints() {
        for ease in [TimelineKey.Ease.linear, .smooth, .sine, .quad, .expo, .bezier, .back, .spring] {
            XCTAssertEqual(TimelineEvaluator.ease(ease, 0), 0, accuracy: 1e-9, "\(ease) f(0)")
            XCTAssertEqual(TimelineEvaluator.ease(ease, 1), 1, accuracy: 1e-9, "\(ease) f(1)")
        }
        XCTAssertEqual(TimelineEvaluator.ease(.hold, 0.99), 0)
        XCTAssertEqual(TimelineEvaluator.ease(.hold, 1), 0, "hold is 0 for u < 1; the segment end takes the next key")
    }

    func testBackOvershootsAndSpringSettles() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.01).map { TimelineEvaluator.ease(.back, $0) }
        XCTAssertGreaterThan(samples.max() ?? 0, 1.05, "back overshoots past the target")
        XCTAssertLessThan(samples.min() ?? 0, -0.05, "back dips below the start")
        let spring = stride(from: 0.0, through: 1.0, by: 0.01).map { TimelineEvaluator.ease(.spring, $0) }
        XCTAssertGreaterThan(spring.max() ?? 0, 1.0, "spring overshoots")
        XCTAssertEqual(TimelineEvaluator.ease(.spring, 1), 1)
    }

    func testBezierHandlesAndDefault() {
        XCTAssertEqual(TimelineEvaluator.ease(.bezier, 0.5, bezier: [0.5, 0.5, 0.5, 0.5]), 0.5, accuracy: 1e-5, "diagonal handles are linear")
        let css = TimelineEvaluator.ease(.bezier, 0.5)
        XCTAssertEqual(css, 0.8024, accuracy: 1e-3, "the CSS ease curve at 0.5")
        XCTAssertEqual(TimelineEvaluator.ease(.bezier, 0.5, bezier: [0.5, 0.5]), css, "malformed: default")
        XCTAssertEqual(TimelineEvaluator.ease(.bezier, 0.5, bezier: [1.5, 0, 0.5, 1]), css, "x outside 0...1: default")
        let track = TimelineTrack(target: "n.v", keys: [TimelineKey(t: 0, v: 0, ease: .bezier, bezier: [0.5, 0.5, 0.5, 0.5]), TimelineKey(t: 2, v: 10)])
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 1)!, 5, accuracy: 1e-4)
    }

    func testMarkersDecodeAndChangeNothing() throws {
        let json = ##"{"schemaVersion":1,"root":{"type":"SolidColor","id":"a"},"timeline":{"tracks":[],"markers":[{"name":"verse","t":4.5}]}}"##
        let document = try SceneDocument.decode(json: Data(json.utf8))
        XCTAssertEqual(document.timeline?.markers, [TimelineMarker(name: "verse", t: 4.5)])
        XCTAssertEqual(TimelineEvaluator.evaluate(document, at: 4.5), document)
    }

    func testAudioDriveAddsTheBandAndIsAnimated() {
        let drive = TimelineAudioDrive(band: .level, base: 0.2, gain: 2, min: 0, max: 1)
        let track = TimelineTrack(target: "n.v", audio: drive)
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 0.5)!, 0.2, accuracy: 1e-9, "no analysis: the drive adds 0")
        let analysis = AudioAnalysis(frameRate: 10, bandCount: 2, duration: 1, levels: [Float](repeating: 0.25, count: 10),
                                     bands: [Float](repeating: 0.25, count: 20))
        XCTAssertEqual(TimelineEvaluator.value(of: track, at: 0.5, audio: analysis)!, 0.7, accuracy: 1e-6)
        let loud = TimelineTrack(target: "n.v", audio: TimelineAudioDrive(band: .level, base: 0.9, gain: 4, max: 1))
        XCTAssertEqual(TimelineEvaluator.value(of: loud, at: 0.5, audio: analysis)!, 1, accuracy: 1e-9, "clamped")
        let keyed = TimelineTrack(target: "n.v", keys: [TimelineKey(t: 0, v: 1)], audio: TimelineAudioDrive(band: .low, base: 0, gain: 1))
        XCTAssertEqual(TimelineEvaluator.value(of: keyed, at: 0.5, audio: analysis)!, 1.25, accuracy: 1e-6, "keys, not base, plus the drive")
        let document = SceneDocument(root: SceneNode(type: "SolidColor", id: "n"), timeline: SceneTimeline(tracks: [track]))
        XCTAssertTrue(TimelineEvaluator.isAnimated(document))
    }
}

private extension SceneNode {
    var allNodes: [SceneNode] { [self] + (children ?? []).flatMap(\.allNodes) }
}
