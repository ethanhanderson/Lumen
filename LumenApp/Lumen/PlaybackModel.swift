import AVFoundation
import Foundation
import LumenComponents
import LumenEngine
import LumenExport
import Observation
import QuartzCore
import Synchronization

/// The media clock of a video scene, shared by the main thread and the canvas render thread.
///
/// Time is a function of host time (`CACurrentMediaTime()` seconds), so the render thread asks for the
/// time of the frame it is about to present (`targetPresentationTimestamp`), and the picture and the
/// sound line up. State is in a `Mutex`; the type is `Sendable` without an escape hatch.
final class PlaybackClock: Sendable {
    /// Frame pacing counted on the render thread.
    struct FrameStats: Sendable, Equatable {
        /// Frames presented since the last reset.
        var frames = 0
        /// Frames whose presentation gap was more than 1.5 × the expected frame interval.
        var dropped = 0
        /// The longest gap between two presentations, in milliseconds.
        var worstGapMilliseconds = 0.0
        /// The longest CPU time of one render call, in milliseconds.
        var worstRenderMilliseconds = 0.0
    }

    private struct State {
        var duration: Double
        var playing = false
        /// Media time shown at `anchorHost` while playing.
        var anchorMedia = 0.0
        var anchorHost = 0.0
        /// The time shown while paused.
        var pausedTime = 0.0
        /// The previous presentation time. nil: the next frame is not judged.
        var lastPresentation: Double?
        var stats = FrameStats()
        /// Media seconds per host second.
        var rate = 1.0
    }

    private let state: Mutex<State>

    /// - Requires: `duration >= 0`.
    init(duration: Double) {
        state = Mutex(State(duration: max(duration, 0)))
    }

    /// The time at `hostTime`, and stops the clock when it reaches the end. Call with the lock held.
    private static func resolve(_ state: inout State, atHost hostTime: Double) -> Double {
        guard state.playing else { return min(max(state.pausedTime, 0), state.duration) }
        let time = PlaybackRate.mediaTime(
            anchorMedia: state.anchorMedia, anchorHost: state.anchorHost, host: hostTime, rate: state.rate)
        if time >= state.duration {
            state.playing = false
            state.pausedTime = state.duration
            state.lastPresentation = nil
            return state.duration
        }
        return max(time, 0)
    }

    /// The media time to show at `hostTime`.
    /// - Ensures: in `0...duration`; while playing, `anchorMedia + (hostTime - anchorHost)` clamped;
    ///   while paused, the paused time. Reaching `duration` while playing stops playback there.
    func time(atHost hostTime: Double) -> Double {
        state.withLock { Self.resolve(&$0, atHost: hostTime) }
    }

    /// True while the clock runs.
    var isPlaying: Bool {
        state.withLock { $0.playing }
    }

    var duration: Double {
        state.withLock { $0.duration }
    }

    /// - Requires: `duration >= 0`.
    /// - Ensures: the current time is clamped into the new length.
    func setDuration(_ duration: Double) {
        state.withLock {
            $0.duration = max(duration, 0)
            $0.pausedTime = min($0.pausedTime, $0.duration)
            $0.anchorMedia = min($0.anchorMedia, $0.duration)
        }
    }

    /// Starts the clock so that media time `media` is shown at host time `hostTime`.
    /// - Ensures: `time(atHost: hostTime) == clamp(media)`, `isPlaying`.
    func play(fromMedia media: Double, atHost hostTime: Double) {
        state.withLock {
            $0.anchorMedia = min(max(media, 0), $0.duration)
            $0.anchorHost = hostTime
            $0.playing = true
            $0.lastPresentation = nil
        }
    }

    /// Stops the clock at the time it shows at `hostTime`.
    /// - Ensures: `!isPlaying`; later calls of `time(atHost:)` return that time.
    func pause(atHost hostTime: Double) {
        state.withLock {
            let time = Self.resolve(&$0, atHost: hostTime)
            $0.playing = false
            $0.pausedTime = time
            $0.lastPresentation = nil
        }
    }

    /// The playback speed. 1 is normal speed.
    var rate: Double {
        state.withLock { $0.rate }
    }

    /// Changes the speed without a jump: the time shown at `hostTime` stays the same, and later times
    /// advance by `rate` media seconds per host second (`PlaybackRate.mediaTime`).
    /// - Requires: `rate` in `PlaybackRate.choices`.
    func setRate(_ rate: Double, atHost hostTime: Double) {
        state.withLock {
            // Before the anchor (the start lead) the anchor stays, so the start time does not move.
            if $0.playing, hostTime >= $0.anchorHost {
                let now = Self.resolve(&$0, atHost: hostTime)
                $0.anchorMedia = now
                $0.anchorHost = hostTime
            }
            $0.rate = rate
        }
    }

    /// Jumps to `media` (clamped). Keeps playing if it was playing, from `hostTime`.
    func seek(to media: Double, atHost hostTime: Double) {
        state.withLock {
            let time = min(max(media, 0), $0.duration)
            $0.pausedTime = time
            $0.anchorMedia = time
            $0.anchorHost = hostTime
            $0.lastPresentation = nil
        }
    }

    /// Moves the anchor so `time(atHost: hostTime) == media`, without a pause. The audio player calls it
    /// to correct drift between the audio device clock and the host clock.
    func resync(media: Double, atHost hostTime: Double) {
        state.withLock {
            $0.anchorMedia = min(max(media, 0), $0.duration)
            $0.anchorHost = hostTime
        }
    }

    /// Render thread: one presented frame.
    /// - Requires: `frameInterval > 0`.
    /// - Ensures: `frames` grows by 1; a gap from the previous presentation above `1.5 × frameInterval`
    ///   counts as dropped (only while playing; the first frame after play, seek or reset is not judged).
    func recordFrame(presentationTime: Double, frameInterval: Double, renderMilliseconds: Double) {
        state.withLock {
            $0.stats.frames += 1
            $0.stats.worstRenderMilliseconds = max($0.stats.worstRenderMilliseconds, renderMilliseconds)
            guard $0.playing else {
                $0.lastPresentation = nil
                return
            }
            if let last = $0.lastPresentation {
                let gap = presentationTime - last
                $0.stats.worstGapMilliseconds = max($0.stats.worstGapMilliseconds, gap * 1000)
                if gap > 1.5 * frameInterval { $0.stats.dropped += 1 }
            }
            $0.lastPresentation = presentationTime
        }
    }

    var stats: FrameStats {
        state.withLock { $0.stats }
    }

    func resetStats() {
        state.withLock {
            $0.stats = FrameStats()
            $0.lastPresentation = nil
        }
    }
}

/// Playback and audio of an open video scene (`SceneMeta.Kind.video`). Main actor.
///
/// The video plays once from 0 to `duration`: the trimmed audio length when audio is loaded, else
/// `canvas.durationSeconds`. The audio player and `clock` start together; a timer corrects drift.
@MainActor @Observable
final class PlaybackModel {
    /// Shared with the canvas render thread.
    let clock: PlaybackClock
    /// The time the UI shows, refreshed about 30 times a second while playing, and at once on seek.
    private(set) var currentTime = 0.0
    private(set) var duration = 0.0
    private(set) var isPlaying = false
    /// The audio file and trim. nil: no audio, the canvas length applies.
    private(set) var audioURL: URL?
    private(set) var audioStart = 0.0
    private(set) var audioEnd: Double?
    /// The spectrum analysis of the trimmed audio, for the canvas and the waveform lane. nil until done.
    private(set) var analysis: AudioAnalysis?
    /// True while the analysis runs.
    private(set) var isAnalyzing = false
    /// The last load or analysis error, for the transport bar.
    private(set) var audioError: String?
    /// Frame pacing of the canvas, refreshed with `currentTime`.
    private(set) var stats = PlaybackClock.FrameStats()

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    /// The canvas length of the open scene, used when no audio is loaded.
    @ObservationIgnored private var canvasDuration = 0.0
    /// Host time of the last drift check, and of the last play or seek start.
    @ObservationIgnored private var lastDriftCheck = 0.0
    @ObservationIgnored private var startedAtHost = 0.0

    /// The audio starts this long after the call, so the player and the clock can agree on the start.
    private static let startLead = 0.05
    /// Drift above this moves the clock anchor.
    private static let driftLimit = 0.020

    init() {
        clock = PlaybackClock(duration: 0)
    }

    /// Prepares playback for a newly opened scene. Stops and unloads any audio, then loads the scene's
    /// `audio` block if it names a readable file.
    /// - Ensures: `currentTime == 0`, `!isPlaying`, `duration` per the rule above.
    func load(document: LumenComponents.SceneDocument, assetDirectory: URL?) {
        stopPlayback()
        analysisTask?.cancel()
        analysisTask = nil
        player = nil
        audioURL = nil
        audioStart = 0
        audioEnd = nil
        analysis = nil
        isAnalyzing = false
        audioError = nil
        canvasDuration = max(document.canvas.durationSeconds, 0)
        currentTime = 0
        stats = PlaybackClock.FrameStats()
        setDurationValue(canvasDuration)
        clock.seek(to: 0, atHost: CACurrentMediaTime())
        clock.resetStats()
        guard document.renderKind == .video, let file = document.audio?.file, !file.isEmpty else { return }
        let url = AppExport.audioURL(file: file, assetDirectory: assetDirectory)
        do {
            try install(url: url, start: max(document.audio?.start ?? 0, 0), end: document.audio?.end)
            startAnalysis()
        } catch {
            audioError = error.localizedDescription
        }
    }

    /// Loads an audio file and trims it. Starts the analysis (cached in
    /// `~/Library/Application Support/Lumen/AudioCache`) in the background.
    /// - Requires: `start >= 0`; `end == nil || end > start`.
    /// - Ensures: on success `audioURL == url` and `duration` is the trimmed length; on failure
    ///   `audioError` is set and the previous audio stays.
    func setAudio(url: URL, start: Double, end: Double?) async {
        do {
            let wasPlaying = isPlaying
            if wasPlaying { pause() }
            try install(url: url, start: start, end: end)
            audioError = nil
            startAnalysis()
            await analysisTask?.value
        } catch {
            audioError = error.localizedDescription
        }
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func play() {
        guard !isPlaying else { return }
        if currentTime >= duration - 0.001 {
            currentTime = 0
        }
        let host = CACurrentMediaTime()
        let start = host + Self.startLead
        if let player {
            player.currentTime = audioStart + currentTime
            if !player.play(atTime: player.deviceCurrentTime + Self.startLead) {
                audioError = "The audio could not start."
            }
        }
        clock.play(fromMedia: currentTime, atHost: start)
        startedAtHost = start
        lastDriftCheck = start
        isPlaying = true
        startTimer()
    }

    func pause() {
        stopPlayback()
        currentTime = clock.time(atHost: CACurrentMediaTime())
        stats = clock.stats
    }

    /// - Ensures: `currentTime == clamp(time)`; the audio and the clock jump together.
    func seek(to time: Double) {
        let target = min(max(time, 0), duration)
        currentTime = target
        let host = CACurrentMediaTime()
        guard isPlaying else {
            clock.seek(to: target, atHost: host)
            player?.currentTime = audioStart + target
            return
        }
        let start = host + Self.startLead
        if let player {
            player.pause()
            player.currentTime = audioStart + target
            _ = player.play(atTime: player.deviceCurrentTime + Self.startLead)
        }
        clock.seek(to: target, atHost: start)
        startedAtHost = start
        lastDriftCheck = start
    }

    /// The playback speed of the clock and the audio. Not saved in the scene; export always runs at 1.
    private(set) var rate = 1.0

    /// Sets the speed of the clock and the audio player together (pitch kept, `AVAudioPlayer.enableRate`).
    /// - Requires: `rate` in `PlaybackRate.choices`.
    func setRate(_ rate: Double) {
        self.rate = rate
        clock.setRate(rate, atHost: CACurrentMediaTime())
        player?.rate = Float(rate)
    }

    func resetStats() {
        clock.resetStats()
        stats = clock.stats
    }

    // MARK: Private

    /// Stops the audio, the clock, and the timer.
    private func stopPlayback() {
        timer?.invalidate()
        timer = nil
        player?.pause()
        clock.pause(atHost: CACurrentMediaTime())
        isPlaying = false
    }

    private func setDurationValue(_ value: Double) {
        duration = value
        clock.setDuration(value)
        currentTime = min(currentTime, value)
    }

    /// Opens the file and applies the trim. Keeps the previous audio when it throws.
    private func install(url: URL, start: Double, end: Double?) throws {
        let next = try AVAudioPlayer(contentsOf: url)
        let fileLength = next.duration
        let stop = min(end ?? fileLength, fileLength)
        guard start >= 0, start < stop else {
            throw PlaybackError.badTrim(start: start, end: end, fileLength: fileLength)
        }
        // `enableRate` must be set before `prepareToPlay`, or `rate` has no effect.
        next.enableRate = true
        next.rate = Float(rate)
        next.prepareToPlay()
        stopPlayback()
        player = next
        audioURL = url
        audioStart = start
        audioEnd = end
        analysis = nil
        currentTime = 0
        setDurationValue(stop - start)
        clock.seek(to: 0, atHost: CACurrentMediaTime())
        next.currentTime = start
    }

    /// Runs the analysis off the main actor. A result for audio that was replaced meanwhile is dropped.
    private func startAnalysis() {
        guard let url = audioURL else { return }
        let start = audioStart
        let end = audioEnd
        analysisTask?.cancel()
        isAnalyzing = true
        analysisTask = Task { [weak self] in
            let result: Result<AudioAnalysis, Error> = await Task.detached(priority: .userInitiated) {
                do {
                    let directory = try AppPaths.audioCacheDirectory()
                    return .success(try await AudioAnalyzer.cachedAnalysis(
                        url: url, start: start, end: end, cacheDirectory: directory))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, !Task.isCancelled,
                  self.audioURL == url, self.audioStart == start, self.audioEnd == end else { return }
            self.isAnalyzing = false
            switch result {
            case .success(let value): self.analysis = value
            case .failure(let error): self.audioError = "Audio analysis failed: \(error.localizedDescription)"
            }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// 30 Hz: refresh the UI values, stop at the end, and once a second correct drift.
    private func tick() {
        let host = CACurrentMediaTime()
        let time = clock.time(atHost: host)
        currentTime = time
        stats = clock.stats
        guard clock.isPlaying else {
            // The clock reached the end.
            stopPlayback()
            currentTime = duration
            return
        }
        guard let player, host - lastDriftCheck >= 1, host - startedAtHost > 0.5 else { return }
        lastDriftCheck = host
        let audioTime = player.currentTime - audioStart
        if abs(audioTime - time) > Self.driftLimit {
            // Move the clock to the audio. The audio never jumps.
            clock.resync(media: audioTime, atHost: host)
        }
    }
}

private enum PlaybackError: LocalizedError {
    case badTrim(start: Double, end: Double?, fileLength: Double)

    var errorDescription: String? {
        switch self {
        case .badTrim(let start, let end, let length):
            return "The audio trim \(start)...\(end.map { "\($0)" } ?? "end") does not fit a file of \(length) seconds."
        }
    }
}

/// The keyframe the timeline panel and the inspector work on. Main actor.
@MainActor @Observable
final class TimelineSelection {
    /// The selected track target (`nodeID.prop[.field]`), or nil.
    var target: String?
    /// The time of the selected key on `target`, or nil for a track with no key selected.
    var keyTime: Double?
    /// Visible seconds per point in the timeline panel (zoom).
    var secondsPerPoint = 0.05

    init() {}
}
