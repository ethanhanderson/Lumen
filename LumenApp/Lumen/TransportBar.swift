import Foundation

/// Time text for the playback bar, the ruler and the audio trim fields.
enum Timecode {
    /// `mm:ss.ff`, or `h:mm:ss.ff` from one hour on. `ff` is the frame inside the second.
    static func clock(_ time: Double, fps: Double) -> String {
        let t = max(0, time)
        let whole = Int(t)
        let rate = max(1, Int(fps.rounded()))
        let frame = min(rate - 1, Int((t - Double(whole)) * fps))
        let hours = whole / 3600, minutes = (whole % 3600) / 60, seconds = whole % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%02d", hours, minutes, seconds, frame)
        }
        return String(format: "%02d:%02d.%02d", minutes, seconds, frame)
    }

    /// A ruler label. Below one second per tick it shows hundredths.
    static func ruler(_ time: Double, step: Double) -> String {
        let centis = Int((max(0, time) * 100).rounded())
        let hours = centis / 360_000, minutes = (centis / 6000) % 60, seconds = (centis / 100) % 60
        if step < 1 { return String(format: "%d:%02d.%02d", centis / 6000, seconds, centis % 100) }
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// The text of an audio in or out field: `h:mm:ss`, with milliseconds when the time has them.
    static func field(_ time: Double) -> String {
        let t = max(0, time)
        let hours = Int(t) / 3600, minutes = (Int(t) % 3600) / 60
        if abs(t - t.rounded()) < 0.0005 {
            return String(format: "%d:%02d:%02d", hours, minutes, Int(t.rounded()) % 60)
        }
        return String(format: "%d:%02d:%06.3f", hours, minutes, t.truncatingRemainder(dividingBy: 60))
    }

    /// Seconds (`90`, `90.5`) or `m:ss` or `h:mm:ss`. nil when the text is not a time.
    static func parse(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value >= 0, value.isFinite else { return nil }
            total = total * 60 + value
        }
        return total
    }
}
