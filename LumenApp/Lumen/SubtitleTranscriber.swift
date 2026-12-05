import AVFoundation
import CoreMedia
import Foundation
import LumenComponents
import Speech

/// On-device speech to text for subtitles, through the Speech framework (`SpeechAnalyzer` with a
/// `SpeechTranscriber` that reports audio time ranges).
enum SubtitleTranscriber {
    enum Failure: Error, LocalizedError {
        /// No transcriber model for the current locale on this Mac.
        case unsupportedLocale(String)
        /// The audio file cannot be read.
        case unreadableAudio(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedLocale(let id): "Speech transcription does not support the language \(id) on this Mac."
            case .unreadableAudio(let message): "The audio cannot be read: \(message)"
            }
        }
    }

    /// The words of `url` from `start` to `end` (nil: the end of the file), with times in video
    /// seconds (audio time − `start`). Downloads the speech model for `locale` when it is missing.
    /// - Requires: `start >= 0`; `end == nil || end > start`.
    /// - Ensures: words sorted by `start`; `progress` gets values in 0...1 that do not go down.
    /// - Throws: `Failure`, `CancellationError` when the task is cancelled, or a Speech framework error.
    static func words(
        in url: URL,
        start: Double,
        end: Double?,
        locale: Locale,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TimedWord] {
        let resolved = try await resolveLocale(locale)
        let words = try await run(url: url, start: start, end: end, locale: resolved, progress: progress)
        return words.sorted { $0.start < $1.start }
    }

    /// The current locale when the transcriber supports it, else `en-US`.
    private static func resolveLocale(_ locale: Locale) async throws -> Locale {
        if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) { return supported }
        if let fallback = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) { return fallback }
        throw Failure.unsupportedLocale(locale.identifier)
    }

    /// `@concurrent`: file reading and Speech work must stay off the main actor.
    @concurrent
    private static func run(url: URL, start: Double, end: Double?, locale: Locale,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> [TimedWord] {
        // No reporting options: the transcriber then delivers final results only.
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw Failure.unsupportedLocale(locale.identifier)
        }
        let reader = try AudioReader(url: url, start: start, end: end)
        let (inputs, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let feeder = Task {
            defer { continuation.finish() }
            try reader.feed(into: continuation, format: format, progress: progress)
        }
        let collector = Task { try await collect(transcriber) }
        return try await withTaskCancellationHandler {
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            do {
                let last = try await analyzer.analyzeSequence(inputs)
                try await feeder.value
                if let last { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
                return try await collector.value
            } catch {
                feeder.cancel()
                collector.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            feeder.cancel()
            collector.cancel()
        }
    }

    private static func collect(_ transcriber: SpeechTranscriber) async throws -> [TimedWord] {
        var builder = WordBuilder()
        for try await result in transcriber.results {
            builder.startResult()
            for run in result.text.runs {
                guard let range = run.audioTimeRange else { continue }
                builder.add(String(result.text[run.range].characters), start: range.start.seconds, end: range.end.seconds)
            }
        }
        return builder.words
    }
}

/// Reads a span of an audio file in one-second chunks and feeds them to the analyzer.
///
/// Time base: `AnalyzerInputConverter.convert(_:at: nil)` puts the first buffer at stream time 0, and the
/// stream begins at `start`. The audio time ranges in the results are therefore already video seconds.
private struct AudioReader {
    let url: URL
    let startFrame: AVAudioFramePosition
    let endFrame: AVAudioFramePosition

    init(url: URL, start: Double, end: Double?) throws {
        do {
            let file = try AVAudioFile(forReading: url)
            let rate = file.processingFormat.sampleRate
            startFrame = AVAudioFramePosition(start * rate)
            endFrame = min(file.length, end.map { AVAudioFramePosition($0 * rate) } ?? file.length)
        } catch {
            throw SubtitleTranscriber.Failure.unreadableAudio(error.localizedDescription)
        }
        self.url = url
        guard startFrame < endFrame else {
            throw SubtitleTranscriber.Failure.unreadableAudio("The start is after the end of the audio.")
        }
    }

    /// Checks for cancellation between chunks. `progress` rises with the frame position.
    func feed(into continuation: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat,
              progress: @Sendable (Double) -> Void) throws {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch {
            throw SubtitleTranscriber.Failure.unreadableAudio(error.localizedDescription)
        }
        file.framePosition = startFrame
        let converter = AnalyzerInputConverter(analyzerFormat: format)
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate)
        while file.framePosition < endFrame {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(AVAudioFramePosition(chunk), endFrame - file.framePosition))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                throw SubtitleTranscriber.Failure.unreadableAudio("No audio buffer.")
            }
            try file.read(into: buffer, frameCount: count)
            if buffer.frameLength == 0 { break }
            for input in try converter.convert(buffer, at: nil) { continuation.yield(input) }
            progress(Double(file.framePosition - startFrame) / Double(endFrame - startFrame))
        }
        for input in try converter.flush() { continuation.yield(input) }
        progress(1)
    }
}

/// Merges the runs of final results into words. A run can hold several words, so its time is spread by
/// character count. A run that continues the word before it (no space between them) extends that word.
private struct WordBuilder {
    private(set) var words: [TimedWord] = []
    private var lastEndsWithSpace = true

    mutating func startResult() {
        lastEndsWithSpace = true
    }

    mutating func add(_ text: String, start: Double, end: Double) {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            lastEndsWithSpace = true
            return
        }
        let total = Double(tokens.reduce(0) { $0 + $1.count })
        var cursor = start
        for (index, token) in tokens.enumerated() {
            let share = (end - start) * Double(token.count) / total
            let word = TimedWord(text: token, start: cursor, end: cursor + share)
            cursor += share
            let joins = index == 0 && !lastEndsWithSpace && !(text.first?.isWhitespace ?? false) && !words.isEmpty
            if joins {
                words[words.count - 1].text += token
                words[words.count - 1].end = word.end
            } else {
                words.append(word)
            }
        }
        lastEndsWithSpace = text.last?.isWhitespace ?? false
    }
}
