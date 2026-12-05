import Foundation

/// Time-varying props for a scene (`timeline` in Lumen `Schemas/scene.v1.schema.json`).
///
/// Evaluation is a pure function of scene time: the same time always gives the same props, so
/// preview, stills, and video frames agree. `ShaderRenderer` evaluates the timeline before each
/// frame and recomposes the graph from the result.
public struct SceneTimeline: Codable, Sendable, Equatable {
    public var tracks: [TimelineTrack]
    /// Named composition times, like After Effects markers. A marker does not change any value.
    public var markers: [TimelineMarker]?

    public init(tracks: [TimelineTrack], markers: [TimelineMarker]? = nil) {
        self.tracks = tracks
        self.markers = markers
    }
}

/// A named time in the composition, in seconds. Hosts use it to place cuts and cues.
public struct TimelineMarker: Codable, Sendable, Equatable {
    public var name: String
    public var t: Double

    public init(name: String, t: Double) {
        self.name = name
        self.t = t
    }
}

/// One animated value. `target` is `nodeID.prop` or `nodeID.prop.field` (for example
/// `welcome-lens-0.center.x`). A track has keyframes or a wave.
public struct TimelineTrack: Codable, Sendable, Equatable {
    public var target: String
    public var keys: [TimelineKey]?
    public var wave: TimelineWave?
    /// Keyframe tracks repeat with this period in seconds. nil = no repeat; the value holds
    /// before the first key and after the last.
    public var loop: Double?
    /// Adds the live audio level of a band to the value (see `TimelineAudioDrive`).
    public var audio: TimelineAudioDrive?

    public init(target: String, keys: [TimelineKey]? = nil, wave: TimelineWave? = nil, loop: Double? = nil,
                audio: TimelineAudioDrive? = nil) {
        self.target = target
        self.keys = keys
        self.wave = wave
        self.loop = loop
        self.audio = audio
    }
}

/// Drives a track value from the audio analysis.
/// - Ensures: the track value = (keys or wave value, else `base`) + `gain` × `AudioFrame.value(band)` at the
///   evaluated time, clamped to `min…max`. Without an analysis the drive adds 0.
public struct TimelineAudioDrive: Codable, Sendable, Equatable {
    public enum Band: String, Codable, Sendable { case level, low, mid, high }

    public var band: Band
    public var base: Double
    public var gain: Double
    public var min: Double?
    public var max: Double?

    public init(band: Band, base: Double, gain: Double, min: Double? = nil, max: Double? = nil) {
        self.band = band
        self.base = base
        self.gain = gain
        self.min = min
        self.max = max
    }
}

/// A keyframe. `ease` shapes the segment from this key to the next one.
public struct TimelineKey: Codable, Sendable, Equatable {
    /// Every ease has f(0) = 0 and f(1) = 1, except `hold` (f = 0 for u < 1).
    public enum Ease: String, Codable, Sendable {
        case linear, hold, smooth, sine, quad, expo
        /// CSS cubic-bezier through `TimelineKey.bezier`.
        case bezier
        /// easeInOutBack (c1 = 1.70158): overshoots past the target, then settles.
        case back
        /// An underdamped spring that ends exactly at 1 when u = 1.
        case spring
    }

    public var t: Double
    public var v: Double
    public var ease: Ease?
    /// `[x1, y1, x2, y2]` CSS cubic-bezier handles, used when `ease == .bezier`.
    /// - Requires: x1 and x2 in 0...1. A missing or malformed array gives the CSS `ease` curve (0.25, 0.1, 0.25, 1.0).
    public var bezier: [Double]?

    public init(t: Double, v: Double, ease: Ease? = nil, bezier: [Double]? = nil) {
        self.t = t
        self.v = v
        self.ease = ease
        self.bezier = bezier
    }
}

/// `base + amplitude × f(rate × t + phase)`, clamped to `min…max`. `rate` is in radians per second.
public struct TimelineWave: Codable, Sendable, Equatable {
    public enum Shape: String, Codable, Sendable { case sin, cos }

    public var shape: Shape
    public var base: Double
    public var amplitude: Double
    public var rate: Double
    public var phase: Double?
    public var min: Double?
    public var max: Double?

    public init(shape: Shape, base: Double, amplitude: Double, rate: Double, phase: Double? = nil,
                min: Double? = nil, max: Double? = nil) {
        self.shape = shape
        self.base = base
        self.amplitude = amplitude
        self.rate = rate
        self.phase = phase
        self.min = min
        self.max = max
    }
}

enum TimelineEvaluator {
    /// Moments worth drawing once before a live run: time 0, the middle of every eased segment of a keyframe
    /// track (a cross fade), and the end of every `hold` segment (a switch: a layer or an effect turns on), so
    /// the textures, pipelines and photos those moments need exist before they come.
    /// At most `limit` moments, spread over the list.
    static func warmupTimes(_ document: SceneDocument, limit: Int = 12) -> [Double] {
        var times: Set<Double> = [0]
        for track in document.timeline?.tracks ?? [] {
            guard let keys = track.keys, keys.count > 1 else { continue }
            for (a, b) in zip(keys, keys.dropFirst()) {
                if a.ease == .hold {
                    times.insert(b.t)
                } else if [.smooth, .sine, .quad, .expo, .bezier, .back, .spring].contains(a.ease) {
                    times.insert((a.t + b.t) / 2)
                }
            }
        }
        // A text with a clock changes its picture every second: draw two frames across the first turn-over.
        if containsClock(document.root) { times.formUnion([0.04, 1.02, 1.06]) }
        let sorted = times.sorted()
        guard sorted.count > limit else { return sorted }
        return (0..<limit).map { sorted[$0 * (sorted.count - 1) / (limit - 1)] }
    }

    static func containsClock(_ node: SceneNode) -> Bool {
        if node.type == "Text", node.props?["clock"] != nil { return true }
        return node.children?.contains(where: containsClock) ?? false
    }

    /// True when the document changes with time: a timeline, or a library `auto-animate` value.
    /// A track with an audio drive counts as animated.
    static func isAnimated(_ document: SceneDocument) -> Bool {
        if let timeline = document.timeline, !timeline.tracks.isEmpty { return true }
        return containsAutoAnimate(document.root)
    }

    /// The document at `time`: tracks written into props, `auto-animate` objects resolved to numbers.
    /// - Ensures: a pure function of (document, time, audio). With `audio` nil, a drive adds 0.
    static func evaluate(_ document: SceneDocument, at time: Double, audio: AudioAnalysis? = nil) -> SceneDocument {
        var result = document
        if let tracks = document.timeline?.tracks {
            for track in tracks {
                guard let value = value(of: track, at: time, audio: audio) else { continue }
                let parts = track.target.split(separator: ".").map(String.init)
                guard parts.count >= 2 else { continue }
                _ = write(&result.root, nodeID: parts[0], path: Array(parts.dropFirst()), value: value)
            }
        }
        result.root = resolveAutoAnimate(result.root, time: time)
        return result
    }

    /// The value of one track at `time`.
    /// - Ensures: with a drive, value = (keys or wave value, else `drive.base`) + `drive.gain` × frame value of
    ///   the band at `time`, clamped to the drive's `min…max`. Without `audio` the drive adds 0.
    static func value(of track: TimelineTrack, at time: Double, audio: AudioAnalysis? = nil) -> Double? {
        guard let drive = track.audio else { return baseValue(of: track, at: time) }
        var v = baseValue(of: track, at: time) ?? drive.base
        if let audio { v += drive.gain * audio.frame(at: time).value(drive.band) }
        if let low = drive.min { v = Swift.max(v, low) }
        if let high = drive.max { v = Swift.min(v, high) }
        return v
    }

    private static func baseValue(of track: TimelineTrack, at time: Double) -> Double? {
        if let wave = track.wave { return waveValue(wave, at: time) }
        guard let keys = track.keys, !keys.isEmpty else { return nil }
        var t = time
        if let period = track.loop, period > 0 {
            t = t.truncatingRemainder(dividingBy: period)
            if t < 0 { t += period }
        }
        return keyframeValue(keys, at: t)
    }

    private static func waveValue(_ wave: TimelineWave, at time: Double) -> Double {
        let x = wave.rate * time + (wave.phase ?? 0)
        var v = wave.base + wave.amplitude * (wave.shape == .sin ? sin(x) : cos(x))
        if let low = wave.min { v = Swift.max(v, low) }
        if let high = wave.max { v = Swift.min(v, high) }
        return v
    }

    /// `keys` is not empty and sorted by time. The value holds before the first key and after the last.
    private static func keyframeValue(_ keys: [TimelineKey], at t: Double) -> Double {
        guard let first = keys.first, let last = keys.last else { return 0 }
        if t <= first.t { return first.v }
        if t >= last.t { return last.v }
        var low = 0, high = keys.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if keys[mid].t <= t { low = mid } else { high = mid }
        }
        let a = keys[low], b = keys[high]
        let span = b.t - a.t
        guard span > 0 else { return b.v }
        let u = (t - a.t) / span
        return a.v + (b.v - a.v) * ease(a.ease ?? .linear, u, bezier: a.bezier)
    }

    static func ease(_ ease: TimelineKey.Ease, _ u: Double, bezier: [Double]? = nil) -> Double {
        let t = Swift.min(1, Swift.max(0, u))
        switch ease {
        case .linear: return t
        case .hold: return 0
        case .smooth: return t * t * (3 - 2 * t)
        case .sine: return (1 - cos(Double.pi * t)) / 2
        case .quad: return t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        case .expo: return expoInOut(t)
        case .back: return backInOut(t)
        case .spring: return spring(t)
        case .bezier: return cubicBezier(t, handles: bezier)
        }
    }

    private static func expoInOut(_ t: Double) -> Double {
        if t == 0 { return 0 }
        if t == 1 { return 1 }
        return t < 0.5 ? pow(2, 20 * t - 10) / 2 : (2 - pow(2, -20 * t + 10)) / 2
    }

    private static func backInOut(_ t: Double) -> Double {
        let c1 = 1.70158, c2 = c1 * 1.525
        if t < 0.5 { return (pow(2 * t, 2) * ((c2 + 1) * 2 * t - c2)) / 2 }
        return (pow(2 * t - 2, 2) * ((c2 + 1) * (t * 2 - 2) + c2) + 2) / 2
    }

    private static func spring(_ t: Double) -> Double {
        if t >= 1 { return 1 }
        return (1 - exp(-6 * t) * cos(3 * Double.pi * t)) / (1 + exp(-6))
    }

    private static let cssEase = [0.25, 0.1, 0.25, 1.0]

    private static func bezierCoordinate(_ s: Double, _ a: Double, _ b: Double) -> Double {
        let m = 1 - s
        return 3 * m * m * s * a + 3 * m * s * s * b + s * s * s
    }

    private static func bezierSlope(_ s: Double, _ a: Double, _ b: Double) -> Double {
        let m = 1 - s
        return 3 * m * m * a + 6 * m * s * (b - a) + 3 * s * s * (1 - b)
    }

    /// CSS `cubic-bezier(x1, y1, x2, y2)` solved for y at x = `u`. A missing or malformed `handles` array
    /// (not 4 finite values, or x1 or x2 outside 0...1) gives the CSS `ease` curve.
    static func cubicBezier(_ u: Double, handles: [Double]?) -> Double {
        var h = cssEase
        if let handles, handles.count == 4, handles.allSatisfy(\.isFinite),
           (0...1).contains(handles[0]), (0...1).contains(handles[2]) {
            h = handles
        }
        if u <= 0 { return 0 }
        if u >= 1 { return 1 }
        // Newton from s = u, then bisection on [0, 1].
        var s = u
        for _ in 0..<8 {
            let err = bezierCoordinate(s, h[0], h[2]) - u
            if abs(err) < 1e-7 { return bezierCoordinate(s, h[1], h[3]) }
            let slope = bezierSlope(s, h[0], h[2])
            if abs(slope) < 1e-6 { break }
            s -= err / slope
        }
        var low = 0.0, high = 1.0
        s = u
        while high - low > 1e-12 {
            let x = bezierCoordinate(s, h[0], h[2])
            if abs(x - u) < 1e-7 { break }
            if u > x { low = s } else { high = s }
            s = (high - low) / 2 + low
        }
        return bezierCoordinate(s, h[1], h[3])
    }

    /// Library `auto-animate` (kit/sdf3d.ts resolveShapeSubProp): phase = elapsed × speed × 0.2,
    /// folded for ping-pong, eased, mapped to outputMin…outputMax.
    static func autoAnimate(_ fields: [String: JSONValue], time: Double) -> Double? {
        guard case .string("auto-animate") = fields["type"] else { return nil }
        func number(_ key: String) -> Double? {
            if case .number(let value) = fields[key] { return value }
            return nil
        }
        func text(_ key: String) -> String? {
            if case .string(let value) = fields[key] { return value }
            return nil
        }
        let globalT = time * (number("speed") ?? 1) * 0.2
        let t01 = (globalT.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1)
        let t = text("mode") == "loop" ? t01 : (t01 < 0.5 ? t01 * 2 : (1 - t01) * 2)
        let phase = libraryEasing(t, text("easing") ?? text("waveform") ?? "sine")
        let low = number("outputMin") ?? 0, high = number("outputMax") ?? 0
        return low + phase * (high - low)
    }

    /// `applyEasing` in kit/sdf3d.ts.
    static func libraryEasing(_ t: Double, _ name: String) -> Double {
        switch name {
        case "linear": return t
        // Close to linear: 70 % linear, 30 % sine. The turn-around at each end is slightly softened.
        case "soft": return 0.7 * t + 0.3 * (1 - cos(Double.pi * t)) / 2
        case "quad": return t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        case "expo":
            if t == 0 { return 0 }
            if t == 1 { return 1 }
            return t < 0.5 ? pow(2, 20 * t - 10) / 2 : (2 - pow(2, -20 * t + 10)) / 2
        case "bounce":
            let n1 = 7.5625, d1 = 2.75
            var x = t
            if x < 1 / d1 { return n1 * x * x }
            if x < 2 / d1 { x -= 1.5 / d1; return n1 * x * x + 0.75 }
            if x < 2.5 / d1 { x -= 2.25 / d1; return n1 * x * x + 0.9375 }
            x -= 2.625 / d1
            return n1 * x * x + 0.984375
        default: return (1 - cos(Double.pi * t)) / 2
        }
    }

    // MARK: Tree edits

    private static func write(_ node: inout SceneNode, nodeID: String, path: [String], value: Double) -> Bool {
        if node.id == nodeID {
            var props = node.props ?? [:]
            props[path[0]] = set(props[path[0]], path: Array(path.dropFirst()), value: value)
            node.props = props
            return true
        }
        if var filters = node.filters {
            for index in filters.indices where write(&filters[index], nodeID: nodeID, path: path, value: value) {
                node.filters = filters
                return true
            }
        }
        guard var children = node.children else { return false }
        for index in children.indices where write(&children[index], nodeID: nodeID, path: path, value: value) {
            node.children = children
            return true
        }
        return false
    }

    private static func set(_ current: JSONValue?, path: [String], value: Double) -> JSONValue {
        guard let key = path.first else { return .number(value) }
        var fields: [String: JSONValue] = [:]
        if case .object(let existing) = current { fields = existing }
        fields[key] = set(fields[key], path: Array(path.dropFirst()), value: value)
        return .object(fields)
    }

    private static func resolveAutoAnimate(_ node: SceneNode, time: Double) -> SceneNode {
        var copy = node
        if let props = node.props {
            copy.props = props.mapValues { resolve($0, time: time) }
        }
        copy.children = node.children?.map { resolveAutoAnimate($0, time: time) }
        copy.filters = node.filters?.map { resolveAutoAnimate($0, time: time) }
        // A Text layer with `clock: {"seconds": N, "lead": L}` shows the time left on a countdown: it
        // holds N for the first L seconds, then counts down to 00:00 and stays there (mm:ss).
        if node.type == "Text", case .object(let clock)? = node.props?["clock"] {
            var seconds = 0.0, lead = 0.0
            if case .number(let value)? = clock["seconds"] { seconds = value }
            if case .number(let value)? = clock["lead"] { lead = value }
            let left = Int(max(seconds - max(0, time - lead), 0).rounded(.down))
            copy.props?["text"] = .string(String(format: "%02d:%02d", left / 60, left % 60))
        }
        return copy
    }

    private static func resolve(_ value: JSONValue, time: Double) -> JSONValue {
        switch value {
        case .object(let fields):
            if let number = autoAnimate(fields, time: time) { return .number(number) }
            return .object(fields.mapValues { resolve($0, time: time) })
        case .array(let items):
            return .array(items.map { resolve($0, time: time) })
        default:
            return value
        }
    }

    private static func containsAutoAnimate(_ node: SceneNode) -> Bool {
        func scan(_ value: JSONValue) -> Bool {
            switch value {
            case .object(let fields):
                if case .string("auto-animate") = fields["type"] { return true }
                return fields.values.contains(where: scan)
            case .array(let items):
                return items.contains(where: scan)
            default:
                return false
            }
        }
        if node.type == "Text", node.props?["clock"] != nil { return true }
        if node.props?.values.contains(where: scan) == true { return true }
        return (node.children?.contains(where: containsAutoAnimate) ?? false)
            || (node.filters?.contains(where: containsAutoAnimate) ?? false)
    }
}
