import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import LumenEngine
import VideoToolbox

public enum VideoExporter {
    private typealias InFlight = (frame: Int, buffer: CVReadOnlyPixelBuffer, submitted: FrameRenderer.Submitted)

    /// The scene time of frame 0, the frame count, and the loop that was checked.
    private struct Plan {
        var start: Double
        var frames: Int
        var loop: LoopSpec?
    }

    /// Wait for every frame still on the GPU before the buffers it writes into are released.
    private static func settle(_ pending: [InFlight]) async {
        for frame in pending { try? await frame.submitted.wait() }
    }

    /// Render a scene to a video file at its exact size and frame rate.
    ///
    /// For `.loop`, the scene's loop is analysed first (see `LoopAnalyzer`): a scene that cannot repeat, or whose
    /// loop is not a whole number of frames, is refused before any frame is rendered. The file holds exactly
    /// `loop × fps` frames, so playing it again starts on the frame that would have followed the last one.
    ///
    /// Frames render in order on the GPU, up to `framesInFlight` ahead of the encoder, and are appended in order.
    /// Cancel by cancelling the calling task: the partial file is removed.
    /// - Requires: `job.width` and `job.height` even and in `16...16384`; `job.framesInFlight` in `1...8`; a valid range.
    /// - Ensures: frame `i` is scene time `start + i / fps` (I1); a `.loop` file holds one repeat (I2); the destination
    ///   holds a complete file or is unchanged (I3); track and buffer color tags match the encoding (I4).
    /// - Throws: `ExportError` (`options` and `notALoop` before any frame; `cancelled` on task cancel).
    public static func export(_ job: VideoJob,
                              progress: (@Sendable (ExportProgress) -> Void)? = nil) async throws -> VideoReport {
        try job.validate()
        let started = Date()
        let scene = try job.scene.load()
        let clock = try FrameClock(fps: job.fps)
        let analysis = try await analysis(for: job)
        let plan = try plan(job, scene: scene, clock: clock, audioSeconds: analysis?.duration)

        let settings = VideoSettings(job: job)
        let sceneACES = settings.sceneACES(scene)
        let renderer = try await FrameRenderer(scene: scene, width: job.width, height: job.height, supersample: job.supersample,
                                               ringSize: job.framesInFlight, edits: job.edits, appliesSceneToneMap: !sceneACES, audio: analysis)
        let encoding = settings.encoding(background: renderer.background, sceneACES: sceneACES)
        let file = try VideoFile.open(settings: settings, clock: clock, frames: plan.frames, audioSeconds: analysis?.duration)
        do {
            let frames = FrameWriter(settings: settings, clock: clock, plan: plan, encoding: encoding, started: started, progress: progress)
            try await frames.write(renderer: renderer, into: file)
            try await file.finish(end: clock.time(of: plan.frames), at: job.output)
        } catch is CancellationError {
            file.discard()
            throw ExportError.cancelled
        } catch {
            file.discard()
            throw error
        }

        return VideoReport(output: job.output, width: job.width, height: job.height, frames: plan.frames, fps: clock.fps,
                           duration: Double(plan.frames) / clock.fps, codec: job.codec, loop: plan.loop,
                           seconds: Date().timeIntervalSince(started))
    }

    /// The audio analysis of `job.audio` (cached), or nil without audio. It drives the frames and sets the video length.
    private static func analysis(for job: VideoJob) async throws -> AudioAnalysis? {
        guard let audio = job.audio else { return nil }
        let cache = job.audioCacheDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("LumenAudioCache")
        return try await AudioAnalyzer.cachedAnalysis(url: audio.url, start: audio.start, end: audio.end, cacheDirectory: cache)
    }

    /// The range as frames. A `.loop` that does not close or is not whole frames throws before any render (I2).
    private static func plan(_ job: VideoJob, scene: LoadedScene, clock: FrameClock, audioSeconds: Double?) throws -> Plan {
        switch job.range {
        case .loop:
            let spec = try LoopAnalyzer.analyze(scene.document)
            guard spec.isSeamless else {
                throw ExportError.notALoop("the loop does not close: " + spec.issues.map(\.description).joined(separator: "; "))
            }
            guard let count = spec.frameCount(fps: clock.fps) else {
                throw ExportError.notALoop("a loop of \(spec.duration) s is not a whole number of frames at \(job.fps) fps")
            }
            return Plan(start: 0, frames: count, loop: spec)
        case .audio:
            // A tolerance of 1e-9 frames keeps an exact multiple (2.0 s × 30) from rounding up one frame.
            let frames = Int((((audioSeconds ?? 0) * clock.fps) - 1e-9).rounded(.up))
            guard frames > 0 else { throw ExportError.options("the audio has no length inside the trim") }
            return Plan(start: 0, frames: frames, loop: nil)
        case .seconds(let from, let to):
            let frames = Int(((to - from) * clock.fps).rounded())
            guard frames > 0 else { throw ExportError.options("the range has no frames") }
            return Plan(start: from, frames: frames, loop: nil)
        }
    }

    /// Renders every frame of the plan, up to `framesInFlight` ahead of the encoder, and appends them in order.
    private struct FrameWriter {
        let settings: VideoSettings
        let clock: FrameClock
        let plan: Plan
        let encoding: OutputEncoding
        let started: Date
        let progress: (@Sendable (ExportProgress) -> Void)?

        /// - Ensures: on return every frame is appended; on throw every frame on the GPU has finished (I6).
        func write(renderer: FrameRenderer, into file: VideoFile) async throws {
            guard let pool = file.video.pixelBufferPool else { throw ExportError.encode("the writer has no pixel buffer pool") }
            var pending: [InFlight] = []
            do {
                for frame in 0..<plan.frames {
                    try Task.checkCancellation()
                    if pending.count >= settings.job.framesInFlight { try await append(pending.removeFirst(), to: file) }
                    let buffer = try asEncodeError { CVReadOnlyPixelBuffer(try pool.makeMutablePixelBuffer()) }
                    settings.tag(buffer)
                    let submitted = try await renderer.submit(time: clock.seconds(of: frame, start: plan.start), frameIndex: frame,
                                                              into: buffer, format: settings.metalFormat, encoding: encoding)
                    pending.append((frame, buffer, submitted))
                }
                while !pending.isEmpty { try await append(pending.removeFirst(), to: file) }
            } catch {
                await settle(pending)
                throw error
            }
        }

        private func append(_ oldest: InFlight, to file: VideoFile) async throws {
            try await oldest.submitted.wait()
            try await asEncodeError { try await file.video.append(oldest.buffer, with: clock.time(of: oldest.frame)) }
            guard let progress else { return }
            let elapsed = max(Date().timeIntervalSince(started), 1e-6)
            progress(ExportProgress(frame: oldest.frame + 1, total: plan.frames, framesPerSecond: Double(oldest.frame + 1) / elapsed))
        }
    }
}

/// The writer of one export: a hidden temporary file beside the destination, its video input, and the optional silent
/// audio track, which feeds on its own task so the writer can interleave the two tracks.
private final class VideoFile {
    let writer: AVAssetWriter
    let temporary: URL
    let video: AVAssetWriterInput.PixelBufferReceiver
    let audio: Task<Void, any Error>?

    private init(writer: AVAssetWriter, temporary: URL, video: AVAssetWriterInput.PixelBufferReceiver, audio: Task<Void, any Error>?) {
        self.writer = writer
        self.temporary = temporary
        self.video = video
        self.audio = audio
    }

    /// - Ensures: the writer has started; the audio track exists if and only if `silentAudio` or `audio` is set (I10, I12).
    static func open(settings: VideoSettings, clock: FrameClock, frames: Int, audioSeconds: Double?) throws -> VideoFile {
        let job = settings.job
        try asEncodeError { try FileManager.default.createDirectory(at: job.output.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let temporary = job.output.deletingLastPathComponent()
            .appendingPathComponent(".\(job.output.lastPathComponent).\(UUID().uuidString).tmp")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: temporary, fileType: settings.fileType) }
        catch { throw ExportError.encode(error.localizedDescription) }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings.outputSettings)
        input.mediaTimeScale = clock.timescale
        guard writer.canApply(outputSettings: settings.outputSettings, forMediaType: .video), writer.canAdd(input) else {
            throw ExportError.encode("this Mac cannot encode \(job.codec.rawValue) at \(job.width)×\(job.height) with these settings")
        }
        let video = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: settings.pixelBufferAttributes)
        let audio = job.silentAudio || job.audio != nil
            ? try (job.audio == nil ? SilentAudio.receiver(writer: writer) : AudioTrack.receiver(writer: writer)) : nil
        do { try writer.start() } catch { throw ExportError.encode(error.localizedDescription) }
        writer.startSession(atSourceTime: .zero)
        var task: Task<Void, any Error>?
        let videoSeconds = clock.time(of: frames).seconds
        if let audio, let spec = job.audio {
            let seconds = min(audioSeconds ?? videoSeconds, videoSeconds)
            task = Task { try await AudioTrack.feed(audio, spec: spec, seconds: seconds) }
        } else if let audio {
            let samples = SilentAudio.sampleCount(seconds: videoSeconds)
            task = Task { try await SilentAudio.feed(audio, samples: samples) }
        }
        return VideoFile(writer: writer, temporary: temporary, video: video, audio: task)
    }

    /// Ends both tracks, closes the file, and moves it to `destination` (I3).
    func finish(end: CMTime, at destination: URL) async throws {
        video.finish()
        if let audio {
            do { try await audio.value } catch { throw ExportError.encode("the audio track failed: \(error)") }
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.encode(writer.error?.localizedDescription ?? "the writer did not complete")
        }
        try AtomicOutput.place(temporary, at: destination)
    }

    /// Stops the writer and removes the temporary file. The audio task stops when its next append fails.
    func discard() {
        audio?.cancel()
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: temporary)
    }
}
