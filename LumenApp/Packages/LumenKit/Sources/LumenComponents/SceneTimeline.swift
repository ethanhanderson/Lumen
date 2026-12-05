import Foundation

/// The `timeline` block of a scene file: animated props and named markers.
///
/// The engine decodes the same block (`LumenEngine.SceneTimeline`) with the same keys. Optional fields
/// are written only when present, so a load then save keeps the file's data (I-APP-SCN-3).
public struct SceneTimeline: Codable, Equatable, Sendable {
    public var tracks: [TimelineTrack]
    public var markers: [TimelineMarker]?

    public init(tracks: [TimelineTrack] = [], markers: [TimelineMarker]? = nil) {
        self.tracks = tracks
        self.markers = markers
    }

    private enum CodingKeys: String, CodingKey { case tracks, markers }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try container.decode([TimelineTrack].self, forKey: .tracks)
        markers = try container.decodeIfPresent([TimelineMarker].self, forKey: .markers)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tracks, forKey: .tracks)
        try container.encodeIfPresent(markers, forKey: .markers)
    }
}

/// A named time on the timeline.
public struct TimelineMarker: Codable, Equatable, Sendable {
    public var name: String
    public var t: Double

    public init(name: String, t: Double) {
        self.name = name
        self.t = t
    }
}

/// One animated value. `target` is `nodeID.prop` or `nodeID.prop.field`.
/// A track has keys, a wave, or an audio drive.
public struct TimelineTrack: Codable, Equatable, Sendable {
    public var target: String
    public var keys: [TimelineKey]?
    public var wave: TimelineWave?
    /// Keyframe tracks repeat with this period in seconds. nil means no repeat.
    public var loop: Double?
    public var audio: TimelineAudioDrive?

    public init(
        target: String,
        keys: [TimelineKey]? = nil,
        wave: TimelineWave? = nil,
        loop: Double? = nil,
        audio: TimelineAudioDrive? = nil
    ) {
        self.target = target
        self.keys = keys
        self.wave = wave
        self.loop = loop
        self.audio = audio
    }

    private enum CodingKeys: String, CodingKey { case target, keys, wave, loop, audio }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        target = try container.decode(String.self, forKey: .target)
        keys = try container.decodeIfPresent([TimelineKey].self, forKey: .keys)
        wave = try container.decodeIfPresent(TimelineWave.self, forKey: .wave)
        loop = try container.decodeIfPresent(Double.self, forKey: .loop)
        audio = try container.decodeIfPresent(TimelineAudioDrive.self, forKey: .audio)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(target, forKey: .target)
        try container.encodeIfPresent(keys, forKey: .keys)
        try container.encodeIfPresent(wave, forKey: .wave)
        try container.encodeIfPresent(loop, forKey: .loop)
        try container.encodeIfPresent(audio, forKey: .audio)
    }
}

/// A keyframe. `ease` shapes the segment from this key to the next one.
public struct TimelineKey: Codable, Equatable, Sendable {
    public enum Ease: String, Codable, CaseIterable, Sendable {
        case linear, hold, smooth, sine, quad, expo, bezier, back, spring
    }

    public var t: Double
    public var v: Double
    public var ease: Ease?
    /// CSS cubic-bezier control points `[x1, y1, x2, y2]`, used when `ease` is `.bezier`.
    public var bezier: [Double]?

    public init(t: Double, v: Double, ease: Ease? = nil, bezier: [Double]? = nil) {
        self.t = t
        self.v = v
        self.ease = ease
        self.bezier = bezier
    }

    private enum CodingKeys: String, CodingKey { case t, v, ease, bezier }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        t = try container.decode(Double.self, forKey: .t)
        v = try container.decode(Double.self, forKey: .v)
        ease = try container.decodeIfPresent(Ease.self, forKey: .ease)
        bezier = try container.decodeIfPresent([Double].self, forKey: .bezier)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(t, forKey: .t)
        try container.encode(v, forKey: .v)
        try container.encodeIfPresent(ease, forKey: .ease)
        try container.encodeIfPresent(bezier, forKey: .bezier)
    }
}

/// `base + amplitude x f(rate x t + phase)`, clamped to `min...max`. `rate` is in radians per second.
public struct TimelineWave: Codable, Equatable, Sendable {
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

    private enum CodingKeys: String, CodingKey { case shape, base, amplitude, rate, phase, min, max }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shape = try container.decode(Shape.self, forKey: .shape)
        base = try container.decode(Double.self, forKey: .base)
        amplitude = try container.decode(Double.self, forKey: .amplitude)
        rate = try container.decode(Double.self, forKey: .rate)
        phase = try container.decodeIfPresent(Double.self, forKey: .phase)
        min = try container.decodeIfPresent(Double.self, forKey: .min)
        max = try container.decodeIfPresent(Double.self, forKey: .max)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(shape, forKey: .shape)
        try container.encode(base, forKey: .base)
        try container.encode(amplitude, forKey: .amplitude)
        try container.encode(rate, forKey: .rate)
        try container.encodeIfPresent(phase, forKey: .phase)
        try container.encodeIfPresent(min, forKey: .min)
        try container.encodeIfPresent(max, forKey: .max)
    }
}

/// A value that follows the scene audio: `base + gain x level(band)`, clamped to `min...max`.
public struct TimelineAudioDrive: Codable, Equatable, Sendable {
    public enum Band: String, Codable, CaseIterable, Sendable { case level, low, mid, high }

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

    private enum CodingKeys: String, CodingKey { case band, base, gain, min, max }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        band = try container.decode(Band.self, forKey: .band)
        base = try container.decode(Double.self, forKey: .base)
        gain = try container.decode(Double.self, forKey: .gain)
        min = try container.decodeIfPresent(Double.self, forKey: .min)
        max = try container.decodeIfPresent(Double.self, forKey: .max)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(band, forKey: .band)
        try container.encode(base, forKey: .base)
        try container.encode(gain, forKey: .gain)
        try container.encodeIfPresent(min, forKey: .min)
        try container.encodeIfPresent(max, forKey: .max)
    }
}

// MARK: Editing

extension SceneTimeline {
    /// Two key times closer than this (seconds) are the same time.
    private static let keyEpsilon = 1e-6

    /// The track whose `target` equals `target`, or nil.
    public func track(for target: String) -> TimelineTrack? {
        tracks.first { $0.target == target }
    }

    /// Sets a key on a track.
    /// - Ensures: The track exists (created if missing). Keys stay sorted by `t` (I-APP-SCN-4).
    ///   A key within 1e-6 s of `t` is replaced, not duplicated.
    public mutating func setKey(target: String, t: Double, v: Double, ease: TimelineKey.Ease?) {
        var index = tracks.firstIndex { $0.target == target }
        if index == nil {
            tracks.append(TimelineTrack(target: target, keys: []))
            index = tracks.count - 1
        }
        var keys = tracks[index!].keys ?? []
        keys.removeAll { abs($0.t - t) <= Self.keyEpsilon }
        keys.append(TimelineKey(t: t, v: v, ease: ease))
        keys.sort { $0.t < $1.t }
        tracks[index!].keys = keys
    }

    /// Moves a key in time.
    /// - Requires: `newT >= 0`.
    /// - Ensures: Keys stay sorted. A key already at `newT` is replaced. No-op if no key sits at `oldT`.
    public mutating func moveKey(target: String, from oldT: Double, to newT: Double) {
        guard newT >= 0,
              let index = tracks.firstIndex(where: { $0.target == target }),
              var keys = tracks[index].keys,
              let at = keys.firstIndex(where: { abs($0.t - oldT) <= Self.keyEpsilon })
        else { return }
        var moved = keys.remove(at: at)
        moved.t = newT
        keys.removeAll { abs($0.t - newT) <= Self.keyEpsilon }
        keys.append(moved)
        keys.sort { $0.t < $1.t }
        tracks[index].keys = keys
    }

    /// Removes the key at `t`.
    /// - Ensures: A track left with no keys, no wave and no audio drive is removed.
    public mutating func removeKey(target: String, at t: Double) {
        guard let index = tracks.firstIndex(where: { $0.target == target }),
              var keys = tracks[index].keys else { return }
        keys.removeAll { abs($0.t - t) <= Self.keyEpsilon }
        tracks[index].keys = keys.isEmpty ? nil : keys
        if tracks[index].keys == nil, tracks[index].wave == nil, tracks[index].audio == nil {
            tracks.remove(at: index)
        }
    }

    /// Sets the ease of the key at `t`. `bezier` holds the control points for `.bezier`.
    public mutating func setEase(target: String, at t: Double, ease: TimelineKey.Ease?, bezier: [Double]?) {
        guard let index = tracks.firstIndex(where: { $0.target == target }),
              var keys = tracks[index].keys,
              let at = keys.firstIndex(where: { abs($0.t - t) <= Self.keyEpsilon })
        else { return }
        keys[at].ease = ease
        keys[at].bezier = bezier
        tracks[index].keys = keys
    }

    /// The value of a track at `time`, from keys and waves only (no audio).
    /// Same math as the engine `TimelineEvaluator.value(of:at:)`, including `loop` and the nine eases.
    ///
    /// Ease curves f(u), u in 0...1, f(0) = 0 and f(1) = 1 exactly:
    /// - linear, hold (always 0 inside the segment), smooth, sine, quad, expo: as the engine.
    /// - bezier: CSS cubic-bezier (x1, y1, x2, y2) with P0 = (0,0), P3 = (1,1).
    ///   Default (0.25, 0.1, 0.25, 1) when `bezier` is nil, not 4 values, or x1 or x2 is outside 0...1.
    ///   x(s) = 3(1-s)^2 s x1 + 3(1-s) s^2 x2 + s^3, y(s) likewise with y1, y2.
    ///   Solve x(s) = u: Newton, 8 steps from s = u (stop when |x-u| < 1e-7, skip when |dx| < 1e-6),
    ///   then bisection on 0...1 to 1e-7 if needed. f(u) = y(s).
    /// - back: easeInOutBack with c1 = 1.70158, c2 = c1 * 1.525.
    ///   u < 0.5: f = ((2u)^2 ((c2+1) 2u - c2)) / 2.
    ///   u >= 0.5: f = ((2u-2)^2 ((c2+1)(2u-2) + c2) + 2) / 2.
    /// - spring: f(u) = (1 - e^(-6u) cos(3 pi u)) / (1 + e^(-6)). f(0) = 0; returns 1 at u == 1.
    public func value(of target: String, at time: Double) -> Double? {
        guard let track = track(for: target) else { return nil }
        if let wave = track.wave { return Self.waveValue(wave, at: time) }
        guard let keys = track.keys else { return nil }
        return Self.keyValue(keys, at: Self.loopedTime(time, period: track.loop))
    }

    private static func waveValue(_ wave: TimelineWave, at time: Double) -> Double {
        let x = wave.rate * time + (wave.phase ?? 0)
        var v = wave.base + wave.amplitude * (wave.shape == .sin ? sin(x) : cos(x))
        if let low = wave.min { v = Swift.max(v, low) }
        if let high = wave.max { v = Swift.min(v, high) }
        return v
    }

    private static func loopedTime(_ time: Double, period: Double?) -> Double {
        guard let period, period > 0 else { return time }
        let t = time.truncatingRemainder(dividingBy: period)
        return t < 0 ? t + period : t
    }

    /// Keys sorted by `t` (I-APP-SCN-4); nil for no keys.
    private static func keyValue(_ keys: [TimelineKey], at t: Double) -> Double? {
        guard let first = keys.first, let last = keys.last else { return nil }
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

    static func ease(_ ease: TimelineKey.Ease, _ u: Double, bezier: [Double]?) -> Double {
        let t = Swift.min(1, Swift.max(0, u))
        switch ease {
        case .linear: return t
        case .hold: return 0
        case .smooth: return t * t * (3 - 2 * t)
        case .sine: return (1 - cos(Double.pi * t)) / 2
        case .quad: return t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
        case .expo: return expoInOut(t)
        case .bezier: return bezierEase(t, handles: bezier)
        case .back: return backInOut(t)
        case .spring: return spring(t)
        }
    }

    private static func expoInOut(_ t: Double) -> Double {
        if t == 0 { return 0 }
        if t == 1 { return 1 }
        return t < 0.5 ? pow(2, 20 * t - 10) / 2 : (2 - pow(2, -20 * t + 10)) / 2
    }

    private static func bezierEase(_ t: Double, handles: [Double]?) -> Double {
        var p = [0.25, 0.1, 0.25, 1.0]
        if let b = handles, b.count == 4, (0...1).contains(b[0]), (0...1).contains(b[2]) { p = b }
        return cubicBezier(t, p[0], p[1], p[2], p[3])
    }

    private static func backInOut(_ t: Double) -> Double {
        let c1 = 1.70158, c2 = c1 * 1.525
        if t < 0.5 { return (pow(2 * t, 2) * ((c2 + 1) * 2 * t - c2)) / 2 }
        return (pow(2 * t - 2, 2) * ((c2 + 1) * (2 * t - 2) + c2) + 2) / 2
    }

    private static func spring(_ t: Double) -> Double {
        if t >= 1 { return 1 }
        return (1 - exp(-6 * t) * cos(3 * Double.pi * t)) / (1 + exp(-6.0))
    }

    private static func cubicBezier(_ u: Double, _ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Double {
        if u <= 0 { return 0 }
        if u >= 1 { return 1 }
        func point(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let m = 1 - s
            return 3 * m * m * s * a + 3 * m * s * s * b + s * s * s
        }
        func slope(_ s: Double) -> Double {
            let m = 1 - s
            return 3 * m * m * x1 + 6 * m * s * (x2 - x1) + 3 * s * s * (1 - x2)
        }
        var s = u
        for _ in 0..<8 {
            let err = point(s, x1, x2) - u
            if abs(err) < 1e-7 { return point(s, y1, y2) }
            let d = slope(s)
            if abs(d) < 1e-6 { break }
            s -= err / d
        }
        var lo = 0.0, hi = 1.0
        s = u
        for _ in 0..<60 {
            let x = point(s, x1, x2)
            if abs(x - u) < 1e-7 { break }
            if x < u { lo = s } else { hi = s }
            s = (lo + hi) / 2
        }
        return point(s, y1, y2)
    }

    /// The time of the last key over all tracks. 0 if there is none.
    public var duration: Double {
        tracks.compactMap { $0.keys?.last?.t }.max() ?? 0
    }
}
