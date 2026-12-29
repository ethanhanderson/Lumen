import Foundation
import LumenComponents
import Testing

private let librariesFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Libraries")

private func scene(root: String = #"{"type":"SolidColor","id":"s"}"#, timeline: String = "", duration: Double = 0) throws -> SceneDocument {
    let timelinePart = timeline.isEmpty ? "" : #","timeline":{"tracks":[\#(timeline)]}"#
    let json = #"{"schemaVersion":1,"id":"a","canvas":{"width":8,"height":8,"durationSeconds":\#(duration)},"root":\#(root)\#(timelinePart)}"#
    return try SceneStore.decoder().decode(SceneDocument.self, from: Data(json.utf8))
}

@Suite("SceneMotion: which scenes move (I-APP-PAGE-5)")
struct SceneMotionTests {
    @Test("a scene with no animation is not dynamic")
    func staticScene() throws {
        #expect(try !SceneMotion.isDynamic(scene()))
    }

    @Test("keys that hold two different values are dynamic; one value is not")
    func keys() throws {
        let moving = #"{"target":"s.opacity","keys":[{"t":0,"v":0},{"t":1,"v":1}]}"#
        let flat = #"{"target":"s.opacity","keys":[{"t":0,"v":1},{"t":2,"v":1}]}"#
        let single = #"{"target":"s.opacity","keys":[{"t":0,"v":1}]}"#
        #expect(try SceneMotion.isDynamic(scene(timeline: moving)))
        #expect(try !SceneMotion.isDynamic(scene(timeline: flat)))
        #expect(try !SceneMotion.isDynamic(scene(timeline: single)))
    }

    @Test("a wave is dynamic unless its amplitude or its rate is 0")
    func waves() throws {
        func wave(amplitude: Double, rate: Double) -> String {
            #"{"target":"s.opacity","wave":{"shape":"sin","base":0.5,"amplitude":\#(amplitude),"rate":\#(rate)}}"#
        }
        #expect(try SceneMotion.isDynamic(scene(timeline: wave(amplitude: 0.5, rate: 2))))
        #expect(try !SceneMotion.isDynamic(scene(timeline: wave(amplitude: 0, rate: 2))))
        #expect(try !SceneMotion.isDynamic(scene(timeline: wave(amplitude: 0.5, rate: 0))))
    }

    @Test("an audio track alone is not dynamic: the page view plays no sound")
    func audioOnly() throws {
        let audio = #"{"target":"s.opacity","audio":{"band":"low","base":0.5,"gain":1}}"#
        #expect(try !SceneMotion.isDynamic(scene(timeline: audio)))
    }

    @Test("an auto-animate prop is dynamic, also under children and filters, nested in an object or an array")
    func autoAnimate() throws {
        let moving = #"{"type":"auto-animate","speed":1,"outputMin":0,"outputMax":1}"#
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Blur","props":{"radius":\#(moving)}}"#)))
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Group","children":[{"type":"Blur","props":{"radius":\#(moving)}}]}"#)))
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Group","filters":[{"type":"Blur","props":{"radius":\#(moving)}}]}"#)))
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Shape","props":{"offset":{"x":\#(moving),"y":0}}}"#)))
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Shape","props":{"offset":[0,\#(moving)]}}"#)))
    }

    @Test("an auto-animate prop that cannot change its value is not dynamic")
    func autoAnimateConstant() throws {
        let still = #"{"type":"auto-animate","speed":0,"outputMin":0,"outputMax":1}"#
        let flat = #"{"type":"auto-animate","speed":1,"outputMin":0.5,"outputMax":0.5}"#
        let bare = #"{"type":"auto-animate"}"#
        for prop in [still, flat, bare] {
            #expect(try !SceneMotion.isDynamic(scene(root: #"{"type":"Blur","props":{"radius":\#(prop)}}"#)), "\(prop)")
        }
    }

    @Test("a countdown text is dynamic; a drivers entry is not (the engine never evaluates it)")
    func clockAndDrivers() throws {
        #expect(try SceneMotion.isDynamic(scene(root: #"{"type":"Text","props":{"text":"05:00","clock":{"seconds":300,"lead":0}}}"#)))
        #expect(try !SceneMotion.isDynamic(scene(root: #"{"type":"Text","props":{"text":"x"},"drivers":[{"type":"clock"}]}"#)))
    }

    @Test("a component that reads the clock through an engine prop is dynamic only when the prop is on")
    func clockComponents() throws {
        func moves(_ node: String) throws -> Bool { try SceneMotion.isDynamic(scene(root: node)) }
        #expect(try moves(#"{"type":"FilmGrain","props":{"animated":true}}"#))
        #expect(try !moves(#"{"type":"FilmGrain","props":{"animated":false}}"#))
        #expect(try !moves(#"{"type":"FilmGrain"}"#))
        #expect(try moves(#"{"type":"TextTexture"}"#))
        #expect(try !moves(#"{"type":"TextTexture","props":{"animated":false}}"#))
        #expect(try !moves(#"{"type":"TextTexture","props":{"fps":0}}"#))
        #expect(try moves(#"{"type":"Bloom","props":{"pulse":0.4}}"#))
        #expect(try !moves(#"{"type":"Bloom","props":{"intensity":1}}"#))
        #expect(try moves(#"{"type":"FilmStock","props":{"weave":0.3}}"#))
        #expect(try moves(#"{"type":"WaveWarp","props":{"speed":1}}"#))
        #expect(try !moves(#"{"type":"WaveWarp","props":{"speed":0}}"#))
        #expect(try moves(#"{"type":"Warp","props":{"flow":{"amount":1,"speed":0.5}}}"#))
        #expect(try !moves(#"{"type":"Warp","props":{"flow":{"amount":1}}}"#))
        #expect(try moves(#"{"type":"Group","children":[{"type":"Watercolor"}]}"#))
    }

    /// The analogue passes seed their noise from the frame number (`fragment_AnalogSignal`, `fragment_VHSTape`, `fragment_CRT`).
    @Test("the analogue video passes: a signal with a time fault moves, a tape always moves, a tube moves with a turning shutter, a dither never")
    func analogueComponents() throws {
        func moves(_ node: String) throws -> Bool { try SceneMotion.isDynamic(scene(root: node)) }
        let quiet = #""snow":0,"jitter":0,"sway":0"#
        #expect(try moves(#"{"type":"AnalogSignal"}"#))
        #expect(try !moves(#"{"type":"AnalogSignal","props":{\#(quiet),"ghost":0.1,"smear":4,"hook":0.2,"slip":0.1,"raster":0.1}}"#))
        for (key, value) in [("snow", 0.02), ("jitter", 1), ("sway", -2), ("tear", 0.3), ("roll", -1), ("glitch", 0.5), ("degauss", 1), ("static", 0.4)] {
            let others = ["snow", "jitter", "sway"].filter { $0 != key }.map { #""\#($0)":0"# }
            let props = (others + [#""\#(key)":\#(value)"#]).joined(separator: ",")
            #expect(try moves(#"{"type":"AnalogSignal","props":{\#(props)}}"#), "\(key)")
        }
        #expect(try !moves(#"{"type":"AnalogSignal","props":{\#(quiet),"glitch":-1,"degauss":-1,"static":-1}}"#))
        #expect(try moves(#"{"type":"VHSTape"}"#))
        #expect(try moves(#"{"type":"VHSTape","props":{"wear":0,"tracking":0}}"#))
        #expect(try !moves(#"{"type":"CRT"}"#))
        #expect(try moves(#"{"type":"CRT","props":{"shutter":0.5}}"#))
        #expect(try !moves(#"{"type":"CRT","props":{"shutter":0.5,"shutterSpeed":0}}"#))
        #expect(try !moves(#"{"type":"CRT","props":{"shutter":0.5,"shutterSpeed":1}}"#))
        #expect(try !moves(#"{"type":"Dither","props":{"size":2,"levels":24}}"#))
        // `fps` 0 holds a pass on one frame.
        #expect(try !moves(#"{"type":"AnalogSignal","props":{"fps":0,"snow":0.2,"roll":1,"glitch":0.5}}"#))
        #expect(try !moves(#"{"type":"VHSTape","props":{"fps":0}}"#))
        #expect(try !moves(#"{"type":"CRT","props":{"fps":0,"shutter":0.5}}"#))
    }

    @Test("the loop is the scene duration when it is above 0, else none")
    func loop() throws {
        #expect(try SceneMotion.loopDuration(scene(duration: 24)) == 24)
        #expect(try SceneMotion.loopDuration(scene(duration: 0)) == nil)
    }

    /// The facts of 2026-12-03 (each scene rendered at 0.37 s and 1.91 s and compared), as rules that hold when scenes are added.
    /// On 2026-12-04 the lower thirds of `ncbf-live/overlays` became still assets: no prop of them moves.
    /// On 2026-12-06 the image page `ncbf-live/thumbnails` got the still `live-thumbnail`.
    /// On 2026-12-11 the video page `ncbf-sermons/sermon-videos` got its first scene.
    /// On 2026-12-14 the design file `ncbf-sermon-videos` got one moving video scene for each audio-only sermon.
    /// On 2026-12-19 the page `sermon-videos` with the design master moved to `ncbf-sermon-videos`: no `ncbf-sermons` scene moves.
    /// On 2026-12-19 the design file `ncbf-sermon-graphics` got the sermon title and callout stills and the Open Forum poster: none of them moves.
    /// On 2026-12-20 the page `sermon-2026-12-20-virgin-birth` got one analogue pass in each scene, held on one frame (`fps` 0): none moves.
    /// On 2026-12-27 the page `sermon-2026-12-27-understand-the-cost` got `Watercolor` behind the text of its ten slides. That shader
    /// always wobbles, so those ten move on the canvas; the live service uses their PNG exports. Its nine livestream callouts `understand-the-cost-overlay-<slide>` do not. No other sermon graphic moves.
    @Test("shipped scenes: live, services and sermon videos move; overlays, thumbnails, brand and the sermon series pages do not; examples move except gradient-maps")
    func shippedScenes() {
        let found = LibraryLoader.discover(in: [librariesFolder])
        let paintedSlides = Set([
            "title", "luke-9-51-56", "ephesians-5-17", "2-timothy-3-16-17", "luke-9-57-62", "matthew-10-34-39", "mark-10-29-31",
            "point-1", "compare", "context"
        ].map { "understand-the-cost-\($0)" })
        var counts: [String: Int] = [:]
        for library in found.libraries {
            for category in library.categories {
                let key = "\(library.id)/\(category.manifest.id)"
                counts[key] = category.scenes.count
                for item in category.scenes {
                    let expected: Bool
                    switch library.id {
                    case "ncbf-live": expected = !["overlays", "thumbnails"].contains(category.manifest.id)
                    case "ncbf-sermons", "ncbf-brand": expected = false
                    case "ncbf-sermon-graphics": expected = paintedSlides.contains(item.sceneID)
                    case "ncbf-sermon-videos": expected = true
                    default: expected = item.sceneID != "gradient-maps"
                    }
                    #expect(SceneMotion.isDynamic(item.document) == expected, "\(key)/\(item.sceneID)")
                }
            }
        }
        // Only that each kind of page was checked: the number of scenes comes from the files (I-APP-LIB-2).
        #expect(counts["ncbf-live/services", default: 0] > 0)
        #expect(counts["examples/effects"] != nil)
        #expect(counts.contains { $0.key.hasPrefix("ncbf-sermon-videos/") && $0.value > 0 })
        #expect(counts["ncbf-sermon-videos/sermon-videos"] == 1 && counts["ncbf-sermons/sermon-videos"] == nil)
    }
}

@Suite("FrameMotionPolicy: one rate for every moving frame (I-APP-PAGE-5)")
struct FrameMotionPolicyTests {
    private func frames(_ costs: [Double?]) -> [FrameMotionPolicy.Frame] {
        costs.enumerated().map { FrameMotionPolicy.Frame(id: "f\($0.offset)", lastRenderMs: $0.element) }
    }

    @Test("no frame, or no measured cost, gives 30")
    func unmeasured() {
        #expect(FrameMotionPolicy.rate(for: [], workers: 2, budgetMsPerWorker: 700) == 30)
        #expect(FrameMotionPolicy.rate(for: frames([nil, nil]), workers: 2, budgetMsPerWorker: 700) == 30)
    }

    @Test("a cheap page runs at 30")
    func fits() {
        // 6 frames x 10 ms x 30 = 1800 ms per second; 4 workers x 700 = 2800.
        #expect(FrameMotionPolicy.rate(for: frames(Array(repeating: 10.0, count: 6)), workers: 4, budgetMsPerWorker: 700) == 30)
    }

    @Test("the rate is the highest that fits, and it falls as the cost grows")
    func steps() {
        // Capacity 1400 ms per second: total 100 ms fits 12 (1200) and not 15 (1500).
        #expect(FrameMotionPolicy.rate(for: frames([50, 50]), workers: 2, budgetMsPerWorker: 700) == 12)
        var last = 30
        for cost in stride(from: 1.0, through: 400, by: 7) {
            let rate = FrameMotionPolicy.rate(for: frames(Array(repeating: cost, count: 6)), workers: 2, budgetMsPerWorker: 700)
            #expect(FrameMotionPolicy.rates.contains(rate))
            #expect(rate <= last)
            last = rate
        }
    }

    @Test("an overloaded page slows down to 6 and never stops")
    func overload() {
        #expect(FrameMotionPolicy.rate(for: frames([900, 900, 900]), workers: 1, budgetMsPerWorker: 700) == 6)
        #expect(FrameMotionPolicy.rate(for: frames([1e9]), workers: 1, budgetMsPerWorker: 1) == 6)
    }

    @Test("one frame that is not measured does not hold the others back")
    func partial() {
        #expect(FrameMotionPolicy.rate(for: frames([10, nil]), workers: 1, budgetMsPerWorker: 700) == 30)
    }
}
