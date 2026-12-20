import Foundation

/// Which scenes change with time, and how fast the frames of a page move (I-APP-PAGE-5). Pure rules, so a test can check them.
///
/// A scene is dynamic when its picture at one time differs from its picture at another time, with no sound and no input.
/// The page view plays the animation of a dynamic frame; it draws a frame that is not dynamic once (I-APP-PAGE-4).
/// `meta.kind` is not the rule: a `still` scene with an `auto-animate` prop moves, and a `timed` scene with no changing prop does not.
public enum SceneMotion {
    /// True when the scene has at least one property that changes over time:
    /// - a timeline track with `keys` that hold two or more different values, or a `wave` with a non-zero amplitude and rate;
    /// - an `auto-animate` prop value (speed not 0, `outputMin` not `outputMax`) anywhere in the tree, in props, children and filters;
    /// - a `Text` node with a `clock` prop (a countdown);
    /// - a component whose shader reads the clock through a prop that is on (`timeComponents`).
    /// - An `audio` track is NOT dynamic: the page view plays no sound, so its value stays constant.
    /// - `drivers` are NOT dynamic: the engine decodes them and never evaluates them.
    public static func isDynamic(_ document: SceneDocument) -> Bool {
        if document.timeline?.tracks.contains(where: isChanging) == true { return true }
        return nodeIsDynamic(document.root)
    }

    /// The time in seconds after which the animation of the scene repeats, or nil when the clock runs on with no wrap.
    /// - Ensures: `canvas.durationSeconds` when it is above 0, else nil.
    public static func loopDuration(_ document: SceneDocument) -> Double? {
        document.canvas.durationSeconds > 0 ? document.canvas.durationSeconds : nil
    }

    private static func isChanging(_ track: TimelineTrack) -> Bool {
        if let wave = track.wave, wave.amplitude != 0, wave.rate != 0 { return true }
        guard let keys = track.keys else { return false }
        return Set(keys.map(\.v)).count >= 2
    }

    private static func nodeIsDynamic(_ node: SceneNode) -> Bool {
        if node.type == "Text", case .object? = node.props["clock"] { return true }
        if usesTheClock(node) { return true }
        if node.props.values.contains(where: valueIsAutoAnimate) { return true }
        return node.children.contains(where: nodeIsDynamic) || (node.filters ?? []).contains(where: nodeIsDynamic)
    }

    /// A component whose shader reads the clock (`u.time` in `Shaders.metal`) through a prop that is on. Read from the engine:
    /// `FilmGrain` and `TextTexture` re-seed each frame when `animated` is on (`TextTexture` defaults to on, at `fps` 12); `Bloom` pulses
    /// when `pulse` is above 0; `FilmStock` sways when `weave` is above 0; `WaveWarp` travels when `speed` is not 0; `Warp` drifts its
    /// `flow` when `flow.speed` is not 0; `Watercolor` always wobbles. The analogue video passes seed their noise from the frame number:
    /// `AnalogSignal` moves when `snow`, `jitter`, `sway`, `tear` or `roll` is not 0, or `glitch`, `degauss` or `static` is above 0
    /// (the defaults `snow` 0.03, `jitter` 0.5 and `sway` 0.6 move); `VHSTape` always moves (its clean signal adds snow each frame,
    /// whatever `wear`); `CRT` moves when `shutter` is above 0 and `shutterSpeed` is not a whole number (a whole number brings the
    /// shutter back to the same line each frame); `Dither` never reads the clock. An `fps` of 0 or below holds any of them on one frame.
    /// A prop that is missing has the engine default (`ShaderParameters.json`).
    private static func usesTheClock(_ node: SceneNode) -> Bool {
        let props = node.props
        func number(_ key: String) -> Double { props[key]?.motionNumber ?? 0 }
        switch node.type {
        case "FilmGrain": return props["animated"]?.motionTruthy ?? false
        case "TextTexture": return (props["animated"]?.motionTruthy ?? true) && (props["fps"]?.motionNumber ?? 12) > 0
        case "Bloom": return number("pulse") > 0
        case "FilmStock": return number("weave") > 0
        case "WaveWarp": return number("speed") != 0
        case "Warp": return flowSpeed(props["flow"]) != 0
        case "Watercolor": return true
        default: return analogueUsesTheClock(node.type, props)
        }
    }

    /// The analogue video passes of `usesTheClock` (`fragment_AnalogSignal`, `fragment_VHSTape`, `fragment_CRT`, `fragment_Dither`).
    private static func analogueUsesTheClock(_ type: String, _ props: [String: JSONValue]) -> Bool {
        func number(_ key: String, _ fallback: Double = 0) -> Double { props[key]?.motionNumber ?? fallback }
        if ["AnalogSignal", "VHSTape", "CRT"].contains(type), number("fps", 30) <= 0 { return false }
        switch type {
        case "AnalogSignal":
            let unguarded = ["snow": 0.03, "jitter": 0.5, "sway": 0.6, "tear": 0, "roll": 0]
            if unguarded.contains(where: { number($0.key, $0.value) != 0 }) { return true }
            return ["glitch", "degauss", "static"].contains { number($0) > 0 }
        case "VHSTape": return true
        case "CRT":
            let speed = number("shutterSpeed", 0.2)
            return number("shutter") > 0 && speed != speed.rounded()
        default: return false
        }
    }

    private static func flowSpeed(_ flow: JSONValue?) -> Double {
        guard case .object(let fields)? = flow else { return 0 }
        return fields["speed"]?.motionNumber ?? 0
    }

    /// An `auto-animate` object that moves: the same arithmetic as the engine (`TimelineEvaluator.autoAnimate`): the speed is 1 when
    /// missing, `outputMin` and `outputMax` are 0 when missing.
    private static func valueIsAutoAnimate(_ value: JSONValue) -> Bool {
        switch value {
        case .object(let fields):
            if fields["type"]?.string == "auto-animate" {
                let speed = fields["speed"]?.motionNumber ?? 1
                return speed != 0 && (fields["outputMin"]?.motionNumber ?? 0) != (fields["outputMax"]?.motionNumber ?? 0)
            }
            return fields.values.contains(where: valueIsAutoAnimate)
        case .array(let items):
            return items.contains(where: valueIsAutoAnimate)
        default:
            return false
        }
    }
}

/// The pace of all moving frames of a page: one rate for all of them (I-APP-PAGE-5).
public enum FrameMotionPolicy {
    /// One moving frame and the cost of its last render.
    public struct Frame: Equatable, Sendable {
        public var id: String
        /// Milliseconds of the last render of this frame. nil: not measured yet.
        public var lastRenderMs: Double?

        public init(id: String, lastRenderMs: Double?) {
            self.id = id
            self.lastRenderMs = lastRenderMs
        }
    }

    /// The rates in frames per second, highest first.
    public static let rates = [30, 24, 20, 15, 12, 10, 8, 6]

    /// The one rate for every moving frame.
    /// - Ensures: the highest of `rates` for which `rate x (sum of the costs) / workers <= budgetMsPerWorker`. When none fits, the lowest
    ///   rate (6): a frame slows down and never stops. No frame, or no measured cost, gives 30. Never 0.
    /// - Requires: `workers >= 1`.
    public static func rate(for frames: [Frame], workers: Int, budgetMsPerWorker: Double) -> Int {
        let total = frames.compactMap(\.lastRenderMs).reduce(0, +)
        guard total > 0, workers >= 1 else { return rates[0] }
        let capacity = budgetMsPerWorker * Double(workers)
        return rates.first { Double($0) * total <= capacity } ?? rates[rates.count - 1]
    }
}

private extension JSONValue {
    var motionNumber: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    /// A switch prop: `true`, or a number that is not 0.
    var motionTruthy: Bool? {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        default: return nil
        }
    }
}
