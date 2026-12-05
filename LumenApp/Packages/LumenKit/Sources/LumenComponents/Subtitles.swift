import Foundation

/// One subtitle: text shown from `start` to `end`, in video seconds (0 is the first video frame).
public struct SubtitleCue: Equatable, Sendable {
    public var start: Double
    public var end: Double
    /// One or two lines, joined by "\n".
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public enum SubtitleFormatError: Error, Equatable {
    /// The file has no cue.
    case empty
    /// A timing line that is not `hh:mm:ss,mmm --> hh:mm:ss,mmm` (SRT) or `[hh:]mm:ss.mmm --> ...` (WebVTT).
    case badTiming(line: Int)
}

/// The subtitles of one video: the cues of an SRT or WebVTT file, sorted by start.
public struct SubtitleTrack: Equatable, Sendable {
    public var cues: [SubtitleCue]

    /// How many earlier cues `cue(at:)` checks for an overlapping cue that still covers the time.
    private static let overlapWindow = 32

    /// - Ensures: `cues` sorted by `start`; cues with `end <= start` or empty text removed.
    public init(cues: [SubtitleCue]) {
        self.cues = cues
            .filter { $0.end > $0.start && !$0.text.isEmpty }
            .enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }

    /// Reads SRT or WebVTT (detected by a first line `WEBVTT`). Accepts CRLF, a BOM, cue settings after
    /// the WebVTT end time, WebVTT `NOTE`/`STYLE` blocks, and simple tags (`<i>`, `<b>`, `<c.x>`), which
    /// are removed.
    /// - Throws: `SubtitleFormatError.empty` when no cue is found; `.badTiming(line:)` (1-based) for a
    ///   malformed timing line.
    public static func parse(_ text: String) throws -> SubtitleTrack {
        let lines = SubtitleParsing.lines(of: text)
        let isVTT = lines.first?.hasPrefix("WEBVTT") ?? false
        var cues: [SubtitleCue] = []
        for block in SubtitleParsing.blocks(of: lines) {
            if let cue = try SubtitleParsing.cue(in: block, isVTT: isVTT) { cues.append(cue) }
        }
        let track = SubtitleTrack(cues: cues)
        if track.cues.isEmpty { throw SubtitleFormatError.empty }
        return track
    }

    /// The cue shown at `time`: the last cue with `start <= time < end`, or nil.
    /// - Ensures: O(log n) in the cue count.
    public func cue(at time: Double) -> SubtitleCue? {
        // Binary search for the last cue that starts at or before `time`.
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        // An earlier long cue can still cover `time`; look back over a bounded window.
        var index = low - 1
        let floor = max(0, low - Self.overlapWindow)
        while index >= floor {
            if time < cues[index].end { return cues[index] }
            index -= 1
        }
        return nil
    }

    /// SubRip text as YouTube reads it: numbered from 1, `hh:mm:ss,mmm --> hh:mm:ss,mmm`, a blank line
    /// after each cue, "\n" line ends. `parse(srt())` gives the same cues (times to the millisecond).
    public func srt() -> String {
        var out = ""
        for (offset, cue) in cues.enumerated() {
            let start = SubtitleParsing.srtTime(cue.start)
            let end = SubtitleParsing.srtTime(cue.end)
            out += "\(offset + 1)\n\(start) --> \(end)\n\(cue.text)\n\n"
        }
        return out
    }

    /// The cues inside `range`: cues outside are removed, cues that cross an edge are cut to it.
    /// Used for the sidecar of an export, so no cue runs past the video.
    public func clipped(to range: ClosedRange<Double>) -> SubtitleTrack {
        let kept = cues.filter { $0.end > range.lowerBound && $0.start < range.upperBound }
        return SubtitleTrack(cues: kept.map {
            SubtitleCue(start: max($0.start, range.lowerBound), end: min($0.end, range.upperBound), text: $0.text)
        })
    }
}

/// A transcribed word with its audio time, in video seconds.
public struct TimedWord: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// Groups transcribed words into readable cues, by common caption rules.
public enum SubtitleSegmenter {
    /// - Requires: `words` sorted by `start`.
    /// - Ensures: each cue has at most `maxLines` lines of at most `maxLineLength` characters (a single
    ///   longer word stays whole on its own line), lasts at most `maxDuration` seconds, and starts a new
    ///   cue after a pause longer than `pauseGap` or after a word that ends a sentence (`.`, `?`, `!`) once
    ///   the cue has at least 3 words. Words keep their order and none is lost. A cue runs from its first
    ///   word's start to its last word's end.
    public static func cues(
        from words: [TimedWord],
        maxLineLength: Int = 42,
        maxLines: Int = 2,
        maxDuration: Double = 6,
        pauseGap: Double = 0.8
    ) -> [SubtitleCue] {
        let rules = SegmentRules(maxLineLength: maxLineLength, maxLines: maxLines, maxDuration: maxDuration, pauseGap: pauseGap)
        var cues: [SubtitleCue] = []
        var current: [TimedWord] = []
        for word in words where !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !current.isEmpty, rules.breaks(before: word, after: current) {
                cues.append(rules.cue(from: current))
                current = []
            }
            current.append(word)
        }
        if !current.isEmpty { cues.append(rules.cue(from: current)) }
        return cues
    }
}

/// The playback speeds the playback bar offers, and the media time at a speed.
public enum PlaybackRate {
    /// The speeds of the menu, slowest first. 1 is normal speed. `AVAudioPlayer.rate` allows 0.5...2.
    public static let choices: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    /// "0.5×", "1×", "1.25×".
    public static func label(_ rate: Double) -> String {
        String(format: "%g\u{00D7}", rate)
    }

    /// The nearest value of `choices`.
    public static func clamped(_ rate: Double) -> Double {
        guard rate.isFinite else { return 1 }
        return choices.min { abs($0 - rate) < abs($1 - rate) } ?? 1
    }

    /// The media time shown at `host` while playing: `anchorMedia + (host - anchorHost) × rate`.
    public static func mediaTime(anchorMedia: Double, anchorHost: Double, host: Double, rate: Double) -> Double {
        anchorMedia + (host - anchorHost) * rate
    }
}

/// Parsing and formatting helpers of `SubtitleTrack`.
private enum SubtitleParsing {
    /// Lines of the file without BOM and without line ends (CRLF, CR, LF).
    static func lines(of text: String) -> [String] {
        var body = Substring(text)
        if body.hasPrefix("\u{FEFF}") { body = body.dropFirst() }
        let unified = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return unified.components(separatedBy: "\n")
    }

    struct Block {
        /// 1-based line number of the first line.
        var firstLine: Int
        var lines: [String]
    }

    /// Runs of non-blank lines.
    static func blocks(of lines: [String]) -> [Block] {
        var blocks: [Block] = []
        var current: Block?
        for (offset, line) in lines.enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if let done = current { blocks.append(done) }
                current = nil
            } else if current == nil {
                current = Block(firstLine: offset + 1, lines: [line])
            } else {
                current?.lines.append(line)
            }
        }
        if let done = current { blocks.append(done) }
        return blocks
    }

    /// The cue of a block, or nil when the block is a header, a NOTE/STYLE block, or has no timing line.
    static func cue(in block: Block, isVTT: Bool) throws -> SubtitleCue? {
        if isVTT, isSkippedVTTBlock(block) { return nil }
        let arrowIndex = block.lines.prefix(2).firstIndex { $0.contains("-->") }
        guard let index = arrowIndex else {
            // SRT: an index line followed by something that is not a timing line.
            if !isVTT, block.lines.count >= 2, Int(block.lines[0].trimmingCharacters(in: .whitespaces)) != nil {
                throw SubtitleFormatError.badTiming(line: block.firstLine + 1)
            }
            return nil
        }
        let line = block.firstLine + index
        guard let (start, end) = timing(block.lines[index]) else { throw SubtitleFormatError.badTiming(line: line) }
        let text = block.lines[(index + 1)...].map { stripTags($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        return SubtitleCue(start: start, end: end, text: text)
    }

    private static func isSkippedVTTBlock(_ block: Block) -> Bool {
        guard let first = block.lines.first else { return true }
        if block.firstLine == 1, first.hasPrefix("WEBVTT") { return true }
        return ["NOTE", "STYLE", "REGION"].contains { first == $0 || first.hasPrefix($0 + " ") || first.hasPrefix($0 + "\t") }
    }

    /// `start --> end [settings]`, or nil.
    static func timing(_ line: String) -> (Double, Double)? {
        let sides = line.components(separatedBy: "-->")
        guard sides.count == 2 else { return nil }
        let endToken = sides[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        guard let start = seconds(sides[0].trimmingCharacters(in: .whitespaces)),
              let end = seconds(endToken) else { return nil }
        return (start, end)
    }

    /// `[hh:]mm:ss,mmm` or `[hh:]mm:ss.mmm` in seconds, or nil.
    static func seconds(_ token: String) -> Double? {
        let parts = token.components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let secondParts = parts[parts.count - 1].split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == "." })
        guard secondParts.count <= 2, let whole = digits(String(secondParts[0])) else { return nil }
        var millis = 0
        if secondParts.count == 2 {
            let fraction = String(secondParts[1])
            guard let value = digits(String((fraction + "00").prefix(3))), !fraction.isEmpty,
                  digits(fraction) != nil else { return nil }
            millis = value
        }
        guard let minutes = digits(parts[parts.count - 2]) else { return nil }
        let hours = parts.count == 3 ? digits(parts[0]) : 0
        guard let hours else { return nil }
        return Double(hours * 3600 + minutes * 60 + whole) + Double(millis) / 1000
    }

    private static func digits(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    /// Removes `<...>` tags.
    static func stripTags(_ text: String) -> String {
        var out = ""
        var inTag = false
        for character in text {
            if character == "<" { inTag = true } else if character == ">" && inTag { inTag = false } else if !inTag { out.append(character) }
        }
        return out
    }

    /// `hh:mm:ss,mmm`.
    static func srtTime(_ seconds: Double) -> String {
        let total = Int((max(seconds, 0) * 1000).rounded())
        let (hours, minutes, secs, millis) = (total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, total % 1000)
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, secs, millis)
    }
}

/// The break rules of `SubtitleSegmenter`.
private struct SegmentRules {
    var maxLineLength: Int
    var maxLines: Int
    var maxDuration: Double
    var pauseGap: Double

    /// True when `word` must start a new cue.
    func breaks(before word: TimedWord, after current: [TimedWord]) -> Bool {
        guard let first = current.first, let last = current.last else { return false }
        if word.start - last.end > pauseGap { return true }
        if word.end - first.start > maxDuration { return true }
        if current.count >= 3, endsSentence(last.text) { return true }
        return wrap(current.map(\.text) + [word.text]).count > maxLines
    }

    func cue(from words: [TimedWord]) -> SubtitleCue {
        SubtitleCue(start: words[0].start, end: words[words.count - 1].end, text: wrap(words.map(\.text)).joined(separator: "\n"))
    }

    private func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return ".?!".contains(last)
    }

    /// Greedy line fill. A word longer than the limit gets its own line.
    private func wrap(_ words: [String]) -> [String] {
        var lines: [String] = []
        for word in words {
            if let line = lines.last, line.count + 1 + word.count <= maxLineLength {
                lines[lines.count - 1] = line + " " + word
            } else {
                lines.append(word)
            }
        }
        return lines
    }
}
