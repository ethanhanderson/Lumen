import Foundation
import LumenComponents
import Observation

/// Caption text size in the canvas, chosen in the subtitles menu. Kept in user defaults.
enum SubtitleTextSize: String, CaseIterable, Sendable {
    case small, medium, large

    var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        }
    }

    /// Font size as a fraction of the video frame height, so captions scale with the canvas.
    var heightFraction: Double {
        switch self {
        case .small: 0.035
        case .medium: 0.045
        case .large: 0.06
        }
    }
}

/// The subtitles of the open video scene: the loaded track, on or off, the text size, and transcription.
/// Owned by `AppModel.subtitles`, beside `AppModel.playback`.
@MainActor @Observable
final class SubtitleModel {
    /// The loaded cues. nil: the scene has no subtitles.
    private(set) var track: SubtitleTrack?
    /// The file the track came from or was written to.
    private(set) var fileURL: URL?
    /// Off hides the captions in the canvas. The track stays loaded. Kept in user defaults.
    var isOn: Bool {
        didSet { defaults.set(isOn, forKey: Self.isOnKey) }
    }
    var textSize: SubtitleTextSize {
        didSet { defaults.set(textSize.rawValue, forKey: Self.textSizeKey) }
    }
    private(set) var isTranscribing = false
    /// 0...1 while transcribing, from the audio time reached.
    private(set) var progress = 0.0
    private(set) var errorMessage: String?

    private static let isOnKey = "subtitles.isOn"
    private static let textSizeKey = "subtitles.textSize"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var transcriptionTask: Task<[TimedWord], Error>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isOn = defaults.object(forKey: Self.isOnKey) as? Bool ?? true
        textSize = defaults.string(forKey: Self.textSizeKey).flatMap(SubtitleTextSize.init(rawValue:)) ?? .medium
    }

    /// Loads `document.subtitles` (path rules as `SceneAudio.file`). With no `subtitles` block, loads the
    /// transcript `AppPaths.subtitlesDirectory/<document.id>.srt` when that file exists, so a transcript
    /// of a library scene comes back after a scene switch or relaunch. A missing or unreadable file named
    /// by the block sets `errorMessage` and leaves `track` nil; a missing transcript is not an error.
    /// Cancels a running transcription.
    func load(document: LumenComponents.SceneDocument, assetDirectory: URL?) {
        cancelTranscription()
        track = nil
        fileURL = nil
        errorMessage = nil
        guard let file = document.subtitles?.file, !file.isEmpty else {
            loadTranscript(sceneID: document.id)
            return
        }
        let url = AppExport.audioURL(file: file, assetDirectory: assetDirectory)
        do {
            track = try Self.read(url)
            fileURL = url
        } catch {
            errorMessage = "The subtitle file \(url.lastPathComponent) cannot be read: \(error.localizedDescription)"
        }
    }

    /// Reads an `.srt` or `.vtt` file and makes it the track. Turns captions on.
    /// - Ensures: on a parse error, `errorMessage` is set and the old track stays.
    func importFile(_ url: URL) {
        do {
            track = try Self.read(url)
            fileURL = url
            errorMessage = nil
            isOn = true
        } catch {
            errorMessage = "The subtitle file \(url.lastPathComponent) cannot be read: \(error.localizedDescription)"
        }
    }

    /// Transcribes `audioURL` from `start` to `end` (nil: the end of the file) on the device, segments the
    /// words into cues in video time (audio time − `start`), writes them as SRT to
    /// `AppPaths.subtitlesDirectory/<sceneID>.srt`, and makes that the track. Turns captions on.
    /// - Ensures: never writes into `Libraries/` (I-APP-SCN-3). A cancel or error keeps the old track.
    func transcribe(audioURL: URL, start: Double, end: Double?, sceneID: String) async {
        guard !isTranscribing else { return }
        isTranscribing = true
        progress = 0
        errorMessage = nil
        defer {
            isTranscribing = false
            transcriptionTask = nil
        }
        // The task is stored so that `cancelTranscription` can stop the Speech work.
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor [weak self] in
                guard let model = self else { return }
                model.progress = max(model.progress, fraction)
            }
        }
        let task = Task {
            try await SubtitleTranscriber.words(in: audioURL, start: start, end: end, locale: .current, progress: report)
        }
        transcriptionTask = task
        do {
            let words = try await task.value
            if task.isCancelled { return }
            let found = SubtitleTrack(cues: SubtitleSegmenter.cues(from: words))
            guard !found.cues.isEmpty else {
                errorMessage = "No speech was found in the audio."
                return
            }
            fileURL = try Self.write(found, sceneID: sceneID)
            track = found
            progress = 1
            isOn = true
        } catch is CancellationError {
            return
        } catch {
            if !task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    func cancelTranscription() {
        transcriptionTask?.cancel()
    }

    /// The `subtitles` block that Save writes: the file path, absolute, as for audio (CAVEATS C19).
    var sceneBlock: SceneSubtitles? {
        fileURL.map { SceneSubtitles(file: $0.path) }
    }

    private static func read(_ url: URL) throws -> SubtitleTrack {
        try SubtitleTrack.parse(String(contentsOf: url, encoding: .utf8))
    }

    /// A library scene is never saved, so its transcript has no `subtitles` block to point at it.
    private func loadTranscript(sceneID: String) {
        let url = Self.transcriptURL(sceneID: sceneID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            track = try Self.read(url)
            fileURL = url
        } catch {
            errorMessage = "The transcript \(url.lastPathComponent) cannot be read: \(error.localizedDescription)"
        }
    }

    /// One file per scene id, in the app's own folder, so a transcription never touches `Libraries/`.
    private static func transcriptURL(sceneID: String) -> URL {
        let safeID = sceneID.map { "/:\\".contains($0) ? "-" : String($0) }.joined()
        return AppPaths.subtitlesDirectory.appendingPathComponent(safeID).appendingPathExtension("srt")
    }

    private static func write(_ track: SubtitleTrack, sceneID: String) throws -> URL {
        try FileManager.default.createDirectory(at: AppPaths.subtitlesDirectory, withIntermediateDirectories: true)
        let url = transcriptURL(sceneID: sceneID)
        try Data(track.srt().utf8).write(to: url, options: .atomic)
        return url
    }
}
