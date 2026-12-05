import Foundation
import LumenComponents
import LumenEngine
import LumenExport
import Synchronization

enum ExportCommand {
    static var isInvocation: Bool {
        let arguments = CommandLine.arguments
        return arguments.contains("--export-still") || arguments.contains("--export-video")
    }

    /// Same flags as before. Frames go through `LumenExport` (GPU output transform, matching color tags).
    /// For more options, use the `lumenexport` tool. The process waits here for the async export.
    static func run() -> Int32 {
        let done = DispatchSemaphore(value: 0)
        let code = Mutex<Int32>(1)
        Task.detached {
            let result = await runAsync()
            code.withLock { $0 = result }
            done.signal()
        }
        done.wait()
        return code.withLock { $0 }
    }

    private static func runAsync() async -> Int32 {
        do {
            let invocation = try Invocation.parse(CommandLine.arguments)
            let source = SceneSource.file(invocation.sceneURL, assetDirectory: invocation.assetDirectory)
            switch invocation.mode {
            case .still:
                let report = try await StillExporter.export(StillJob(
                    scene: source, output: invocation.output, width: invocation.width, height: invocation.height,
                    time: invocation.time, format: invocation.format, alpha: invocation.alpha,
                    supersample: invocation.supersample, edits: invocation.edits))
                emit([
                    "event": "success",
                    "kind": "still",
                    "supersample": invocation.supersample,
                    "time": invocation.time,
                    "alpha": invocation.alpha,
                    "hidden": invocation.hidden,
                    "output": report.output.path,
                    "width": report.width,
                    "height": report.height,
                    "colorProfile": report.color.rawValue,
                    "codec": report.format.rawValue,
                    "renderer": "ShaderRenderer",
                ])
            case .video:
                guard let options = invocation.videoJob else { return 1 }
                let report = try await VideoExporter.export(options, progress: { step in
                    emit([
                        "event": "frame",
                        "index": step.frame,
                        "count": step.total,
                    ])
                })
                emit([
                    "event": "success",
                    "kind": "video",
                    "supersample": options.supersample,
                    "alpha": options.alpha,
                    "hidden": invocation.hidden,
                    "output": report.output.path,
                    "width": report.width,
                    "height": report.height,
                    "fps": invocation.fps,
                    "frames": report.frames,
                    "bitrate": options.bitrate ?? 0,
                    "constantBitRate": options.constantBitRate,
                    "audio": options.silentAudio || options.audio != nil,
                    "colorProfile": options.color.rawValue,
                    "codec": report.codec.rawValue,
                    "renderer": "ShaderRenderer",
                    "subtitles": sidecar(invocation, report: report) ?? NSNull(),
                ])
            }
            return 0
        } catch let error as SceneStoreError {
            emit(["event": "error", "message": error.description])
            return 1
        } catch let error as ExportError {
            emit(["event": "error", "message": error.description])
            return error.exitCode
        } catch {
            emit(["event": "error", "message": String(describing: error)])
            return 1
        }
    }

    /// The `.srt` next to a video export of a scene with a `subtitles` block. A missing or bad file is a
    /// warning on stderr: it never fails the export.
    private static func sidecar(_ invocation: Invocation, report: VideoReport) -> String? {
        guard invocation.document.renderKind == .video, let file = invocation.document.subtitles?.file, !file.isEmpty else { return nil }
        let url = AppExport.audioURL(file: file, assetDirectory: invocation.assetDirectory)
        do {
            let track = try SubtitleTrack.parse(String(contentsOf: url, encoding: .utf8))
            let seconds = Double(report.frames) / max(invocation.fps, 1)
            return try AppExport.writeSubtitleSidecar(track, videoURL: report.output, duration: seconds).path
        } catch {
            FileHandle.standardError.write(Data("warning: subtitles \(url.path) skipped: \(error.localizedDescription)\n".utf8))
            return nil
        }
    }

    private static func emit(_ payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload) else {
            return
        }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

private struct Invocation {
    var edits: [SceneEdit] {
        SceneEdit.hide(hidden)
    }

    enum Mode {
        case still
        case video
    }

    var mode: Mode
    var document: LumenComponents.SceneDocument
    var output: URL
    var width: Int
    var height: Int
    var fps: Double
    var frames: Int
    var format: StillFormat
    var videoJob: VideoJob?
    var time: Double
    var alpha: Bool
    /// `--supersample 1|2|4`: render at N times the size and average down (default 1).
    var supersample: Int
    /// Node ids from `--hide` and, for a video, the scene's `export.video.hide`. Each gets `opacity` 0 for this export; the scene file does not change.
    var hidden: [String]
    var sceneURL: URL
    var assetDirectory: URL?

    static func parse(_ arguments: [String]) throws -> Invocation {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let token = arguments[index]
            if token.hasPrefix("--"), index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") {
                values[token] = arguments[index + 1]
                index += 2
            } else {
                values[token] = ""
                index += 1
            }
        }
        let still = arguments.contains("--export-still")
        let video = arguments.contains("--export-video")
        if still == video {
            throw SceneStoreError.invalid("Pass one of --export-still or --export-video.")
        }
        guard let scene = values["--scene"], !scene.isEmpty else {
            throw SceneStoreError.invalid("Pass --scene with a .lumen.json path.")
        }
        if scene.hasPrefix("library:") {
            throw SceneStoreError.invalid("library: ids were removed. Pass the scene file path, for example Libraries/ncbf/categories/social/scenes/youtube.lumen.json.")
        }
        guard let output = values["--output"], !output.isEmpty else {
            throw SceneStoreError.invalid("Pass --output with a file path.")
        }
        let outputURL = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
        let sceneURL = URL(fileURLWithPath: (scene as NSString).expandingTildeInPath)
        let document = try SceneStore.load(from: sceneURL)
        // `--assets <folder>` wins. Else a scene file inside a library uses its library's asset folder.
        let assetDirectory = values["--assets"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? LibraryLoader.assetDirectory(forSceneFile: sceneURL, sceneID: document.id)
        let width = try integer(values["--width"]) ?? document.canvas.width
        let height = try integer(values["--height"]) ?? document.canvas.height
        let fps = try double(values["--fps"]) ?? document.canvas.fps
        let audio = video ? try audioTrack(values, document: document, assetDirectory: assetDirectory) : nil
        let frames = try frameCount(values, document: document, fps: fps, video: video, hasAudio: audio != nil)
        let format = try stillFormat(values["--format"], output: outputURL, still: still)
        let alpha = values["--alpha"] != nil
        let supersample = try integer(values["--supersample"]) ?? 1
        let time = try double(values["--time"]) ?? document.defaultTime
        var hidden = (values["--hide"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // The scene's own `export.video.hide` list applies to a video export.
        if video { hidden += (document.export.video?.hide ?? []).filter { !hidden.contains($0) } }
        // Only a video has a video job; a still output is not a .mov or .mp4 file.
        let source = SceneSource.file(sceneURL, assetDirectory: assetDirectory)
        let videoJob = video
            ? try videoJob(values, source: source, output: outputURL, width: width, height: height, fps: fps, frames: frames,
                           alpha: alpha, supersample: supersample, edits: SceneEdit.hide(hidden), audio: audio)
            : nil
        return Invocation(
            mode: still ? .still : .video,
            document: document,
            output: outputURL,
            width: width,
            height: height,
            fps: fps,
            frames: frames,
            format: format,
            videoJob: videoJob,
            time: time,
            alpha: alpha,
            supersample: supersample,
            hidden: hidden,
            sceneURL: sceneURL,
            assetDirectory: assetDirectory
        )
    }

    /// `--frames`, else the length the scene implies. A video with audio takes its length from the audio.
    private static func frameCount(_ values: [String: String], document: LumenComponents.SceneDocument, fps: Double,
                                   video: Bool, hasAudio: Bool) throws -> Int {
        if let explicit = try integer(values["--frames"]) { return explicit }
        let seconds = document.canvas.durationSeconds
        if [.timed, .video].contains(document.renderKind), seconds > 0 {
            return max(1, Int((seconds * fps).rounded()))
        }
        if video, hasAudio { return 1 }
        if video { throw SceneStoreError.invalid("Pass --frames for a video export.") }
        return 1
    }

    /// `--format` wins. Else the output extension picks the format, so a `.jpg` file holds JPEG data.
    private static func stillFormat(_ text: String?, output: URL, still: Bool) throws -> StillFormat {
        if let text, !text.isEmpty {
            guard let format = StillFormat(rawValue: text) else {
                let names = StillFormat.allCases.map(\.rawValue).joined(separator: ", ")
                throw SceneStoreError.invalid("Unknown --format \(text). Use one of: \(names).")
            }
            return format
        }
        guard still else { return .png16 }
        switch output.pathExtension.lowercased() {
        case "png": return .png16
        case "jpg", "jpeg": return .jpeg
        case "heic", "heif": return .heif10
        case "tif", "tiff": return .tiff16
        case "exr": return .exrHalf
        default:
            throw SceneStoreError.invalid("Cannot pick a format for .\(output.pathExtension). Use .png, .jpg, .heic, .tiff or .exr, or pass --format.")
        }
    }

    /// `--preset youtube-live` fixes the codec, rate, color and audio (`VideoJob.youtubeLive`).
    /// Without a preset, `--codec`, `--color` and `--bitrate` apply, and the extension picks the container.
    private static func videoJob(_ values: [String: String], source: SceneSource, output: URL, width: Int, height: Int,
                                 fps: Double, frames: Int, alpha: Bool, supersample: Int, edits: [SceneEdit], audio: AudioTrackSpec?) throws -> VideoJob {
        let range: VideoJob.Range = audio != nil ? .audio : .seconds(start: 0, end: Double(frames) / max(fps, 1))
        let container: VideoJob.Container
        switch output.pathExtension.lowercased() {
        case "mp4", "m4v": container = .mp4
        case "mov": container = .mov
        default: throw SceneStoreError.invalid("A video needs a .mov or .mp4 output.")
        }
        var job = try baseJob(values, source: source, output: output, width: width, height: height, fps: fps,
                              range: range, container: container, alpha: alpha, supersample: supersample, edits: edits)
        if let audio {
            // The sound is the scene's audio, not the silent track of the live preset.
            job.silentAudio = false
            job.audio = audio
            job.audioCacheDirectory = try? AppPaths.audioCacheDirectory()
        }
        return job
    }

    /// `--audio <file> [--audio-in s] [--audio-out s]`, else the scene's own `audio` block (video scenes).
    private static func audioTrack(_ values: [String: String], document: LumenComponents.SceneDocument,
                                   assetDirectory: URL?) throws -> AudioTrackSpec? {
        let start = try double(values["--audio-in"])
        let end = try double(values["--audio-out"])
        if let file = values["--audio"], !file.isEmpty {
            return AudioTrackSpec(url: AppExport.audioURL(file: file, assetDirectory: nil), start: start ?? 0, end: end)
        }
        if start != nil || end != nil {
            throw SceneStoreError.invalid("--audio-in and --audio-out need --audio.")
        }
        guard document.renderKind == .video, let block = document.audio, let file = block.file, !file.isEmpty else { return nil }
        return AudioTrackSpec(url: AppExport.audioURL(file: file, assetDirectory: assetDirectory), start: block.start ?? 0, end: block.end)
    }

    private static func baseJob(_ values: [String: String], source: SceneSource, output: URL, width: Int, height: Int,
                                fps: Double, range: VideoJob.Range, container: VideoJob.Container, alpha: Bool,
                                supersample: Int, edits: [SceneEdit]) throws -> VideoJob {
        switch values["--preset"] {
        case nil:
            let codec = try choice(values["--codec"], flag: "--codec", default: VideoJob.Codec.prores422HQ)
            return VideoJob(
                scene: source, output: output, width: width, height: height, fps: fps, range: range, codec: codec,
                container: container, color: try choice(values["--color"], flag: "--color", default: VideoJob.ColorMode.sdrP3),
                alpha: alpha, supersample: supersample, bitrate: try integer(values["--bitrate"]), edits: edits)
        case "youtube-live":
            for fixed in ["--codec", "--color", "--bitrate", "--alpha"] where values[fixed] != nil {
                throw SceneStoreError.invalid("--preset youtube-live sets \(fixed). Leave it out.")
            }
            guard container == .mp4 else {
                throw SceneStoreError.invalid("--preset youtube-live writes an .mp4 file.")
            }
            return .youtubeLive(scene: source, output: output, width: width, height: height, fps: fps, range: range,
                                supersample: supersample, edits: edits)
        case let other?:
            throw SceneStoreError.invalid("Unknown --preset \(other). Use youtube-live.")
        }
    }

    private static func choice<T: RawRepresentable & CaseIterable>(_ text: String?, flag: String, default value: T) throws -> T
    where T.RawValue == String {
        guard let text, !text.isEmpty else { return value }
        guard let match = T(rawValue: text) else {
            let names = T.allCases.map(\.rawValue).joined(separator: ", ")
            throw SceneStoreError.invalid("Unknown \(flag) \(text). Use one of: \(names).")
        }
        return match
    }

    private static func integer(_ text: String?) throws -> Int? {
        guard let text, !text.isEmpty else { return nil }
        guard let value = Int(text) else {
            throw SceneStoreError.invalid("Expected an integer, got \(text).")
        }
        return value
    }

    private static func double(_ text: String?) throws -> Double? {
        guard let text, !text.isEmpty else { return nil }
        guard let value = Double(text) else {
            throw SceneStoreError.invalid("Expected a number, got \(text).")
        }
        return value
    }
}
