import CoreMedia
import Foundation

/// Exact frame times. Integer math only: frame `n` is `n × value / timescale` seconds, so a 42 s loop at 30 fps
/// ends on frame 1260 with no drift. NTSC rates use a 1001 denominator (29.97 is 30000/1001).
public struct FrameClock: Sendable, Equatable {
    public let frameValue: Int64
    public let timescale: Int32

    /// - Requires: `fps` in `(0, 240]`, and a whole number or an NTSC rate (23.976, 29.97, 47.952, 59.94, 119.88).
    /// - Ensures: `time(of: n)` is `n × frameValue / timescale` with no rounding. See I1.
    /// - Throws: `ExportError.options` for any other rate.
    public init(fps: Double) throws {
        guard fps.isFinite, fps > 0, fps <= 240 else { throw ExportError.options("fps must be above 0 and at most 240") }
        let ntsc: [(fps: Double, timescale: Int32)] = [(23.976, 24000), (29.97, 30000), (47.952, 48000), (59.94, 60000), (119.88, 120000)]
        if let match = ntsc.first(where: { abs($0.fps - fps) < 0.001 }) {
            frameValue = 1001
            timescale = match.timescale
        } else if fps.rounded() == fps {
            // Whole fps: timescale fps × 1000 and 1000 per frame, so presentation times are exact integers in the same
            // style as the NTSC rates.
            frameValue = 1000
            timescale = Int32(fps) * 1000
        } else {
            throw ExportError.options("fps \(fps) is not a whole number or an NTSC rate")
        }
    }

    /// Presentation time of a frame.
    public func time(of frame: Int) -> CMTime { CMTime(value: Int64(frame) * frameValue, timescale: timescale) }

    /// Scene time in seconds for a frame, offset by `start`.
    public func seconds(of frame: Int, start: Double = 0) -> Double {
        start + Double(Int64(frame) * frameValue) / Double(timescale)
    }

    public var fps: Double { Double(timescale) / Double(frameValue) }
}
