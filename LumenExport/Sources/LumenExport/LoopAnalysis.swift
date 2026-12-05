import Foundation
import LumenEngine

/// What a scene needs to repeat without a visible jump, and whether it does.
///
/// A scene loops when every animated value at `duration` equals its value at 0 (and is moving the same way):
/// keyframe tracks repeat with a `loop` period, and wave tracks are periodic only when `rate × duration` is a whole
/// number of turns. The exporter writes exactly `duration × fps` frames, so frame `N` would be frame 0 again.
public struct LoopSpec: Sendable, Equatable {
    /// One full repeat, in seconds.
    public var duration: Double
    /// Tracks that do not close on themselves over `duration`. Empty when the loop is seamless.
    public var issues: [Issue]

    public struct Issue: Sendable, Equatable, CustomStringConvertible {
        public var target: String
        public var reason: String
        public var description: String { "\(target): \(reason)" }
    }

    public var isSeamless: Bool { issues.isEmpty }

    /// Frames for one repeat, or nil when `duration × fps` is not a whole number of frames.
    public func frameCount(fps: Double) -> Int? {
        let exact = duration * fps
        let rounded = exact.rounded()
        return abs(exact - rounded) < 1e-6 ? Int(rounded) : nil
    }
}

public enum LoopAnalyzer {
    /// The loop of a scene document. Throws for scenes that are not loops (a countdown clock, no timeline).
    /// - Ensures: `duration` is the least common multiple of the track `loop` periods; `issues` lists each track or
    ///   node that does not close over `duration` (wave turns not whole, last key not equal to first key). See I2.
    /// - Throws: `ExportError.notALoop` if the scene has a clock, no looping track, or no common period under a day.
    public static func analyze(_ document: SceneDocument) throws -> LoopSpec {
        if containsClock(document.root) {
            throw ExportError.notALoop("the scene has a countdown clock, which does not repeat")
        }
        let tracks = document.timeline?.tracks ?? []
        let periods = tracks.compactMap(\.loop).filter { $0 > 0 }
        guard !periods.isEmpty else { throw ExportError.notALoop("the scene has no looping timeline track") }
        guard let period = lcm(of: periods) else {
            throw ExportError.notALoop("the track periods \(periods) have no common repeat shorter than a day")
        }
        var issues: [LoopSpec.Issue] = []
        for track in tracks {
            if let wave = track.wave {
                let turns = wave.rate * period / (2 * .pi)
                if abs(turns - turns.rounded()) > 1e-6 {
                    issues.append(.init(target: track.target, reason: "a wave of \(format(turns)) turns per loop does not close"))
                }
            } else if let keys = track.keys, let first = keys.first, let last = keys.last {
                if track.loop == nil {
                    issues.append(.init(target: track.target, reason: "a keyframe track without a `loop` period holds after its last key"))
                } else if abs(first.v - last.v) > 1e-9 {
                    // The value at the end of the loop is the last key (held, or reached at the loop end); the wrap
                    // starts again at the first key.
                    issues.append(.init(target: track.target, reason: "the last key (\(last.v)) differs from the first (\(first.v))"))
                }
            }
        }
        issues.append(contentsOf: nonPeriodicNodes(document.root))
        return LoopSpec(duration: period, issues: issues)
    }

    /// Nodes whose output depends on time in a way that does not repeat on its own.
    private static func nonPeriodicNodes(_ node: SceneNode) -> [LoopSpec.Issue] {
        var found: [LoopSpec.Issue] = []
        let id = node.id ?? node.type
        if case .bool(true)? = node.props?["animated"] {
            found.append(.init(target: id, reason: "\(node.type) is animated by the frame clock, which never repeats"))
        }
        if node.type == "FilmStock", case .number(let weave)? = node.props?["weave"], weave != 0 {
            found.append(.init(target: id, reason: "FilmStock weave moves with the frame clock"))
        }
        for (key, value) in node.props ?? [:] {
            if case .object(let fields) = value, case .string("auto-animate")? = fields["type"] {
                found.append(.init(target: "\(id).\(key)", reason: "auto-animate is not checked for a period; use a timeline wave"))
            }
        }
        for child in node.children ?? [] { found.append(contentsOf: nonPeriodicNodes(child)) }
        return found
    }

    private static func containsClock(_ node: SceneNode) -> Bool {
        if node.type == "Text", node.props?["clock"] != nil { return true }
        return node.children?.contains(where: containsClock) ?? false
    }

    /// Least common multiple of periods that are exact multiples of a microsecond.
    static func lcm(of periods: [Double]) -> Double? {
        guard !periods.isEmpty else { return nil }
        let micro = periods.map { Int64(($0 * 1_000_000).rounded()) }
        func gcd(_ a: Int64, _ b: Int64) -> Int64 { b == 0 ? a : gcd(b, a % b) }
        var result: Int64 = 1
        for value in micro where value > 0 {
            result = result / gcd(result, value) * value
            if result > 86_400 * 1_000_000 { return nil }
        }
        return Double(result) / 1_000_000
    }

    private static func format(_ value: Double) -> String { String(format: "%.3f", value) }
}
