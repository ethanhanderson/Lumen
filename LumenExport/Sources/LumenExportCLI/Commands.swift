import Foundation
import LumenEngine
import LumenExport

/// Runs an export and maps its error to the exit code.
func exporting(_ work: () async throws -> Void) async {
    do {
        try await work()
    } catch let error as ExportError {
        fail(error.description, code: error.exitCode)
    } catch {
        fail(String(describing: error), code: 2)
    }
}

func still(_ args: Arguments) async {
    guard let out = args.url("out") else { fail("still needs --scene and --out", code: 1) }
    let scene = sceneSource(args, command: "still")
    let job = StillJob(
        scene: scene.source, output: out,
        width: args.int("width") ?? scene.defaults.width, height: args.int("height") ?? scene.defaults.height,
        scale: args.int("scale") ?? 1, time: args.double("time") ?? scene.defaults.defaultTime,
        format: args.choice("format", StillFormat.self) ?? .png16, color: args.choice("color", StillColor.self) ?? .displayP3,
        alpha: args.flags.contains("alpha"), supersample: args.int("supersample") ?? 1,
        toneMap: args.choice("tone", OutputEncoding.ToneMap.self) ?? .clamp, edits: SceneEdit.hide(args.hidden))
    await exporting {
        let report = try await StillExporter.export(job)
        emit(["event": "success", "kind": "still", "output": report.output.path, "width": report.width, "height": report.height,
              "format": report.format.rawValue, "color": report.color.rawValue, "ms": Int(report.seconds * 1000)])
    }
}

/// The sound of the video: `--audio <file>` (else the scene's `audio` block), trimmed by `--audio-in` and `--audio-out`.
func audioSpec(_ args: Arguments, scene: SceneSource) -> AudioTrackSpec? {
    var spec: AudioTrackSpec
    if let file = args.url("audio") {
        spec = AudioTrackSpec(url: file)
    } else {
        do { guard let fromScene = try AudioTrackSpec.from(scene: scene) else { return nil }; spec = fromScene }
        catch { fail("cannot read the scene audio: \(error)", code: 1) }
    }
    if let start = args.seconds("audio-in") { spec.start = start }
    if let end = args.seconds("audio-out") { spec.end = end }
    return spec
}

/// The time range: `--range loop|audio`, `--loop`, `--start/--end`, else audio for a `video` scene, else the length of a timed scene.
func videoRange(_ args: Arguments, defaults: SceneDefaults, hasAudio: Bool) -> VideoJob.Range {
    switch args.values["range"] {
    case "audio": return .audio
    case "loop": return .loop
    case let other?: fail("--range accepts loop or audio, got \(other)", code: 1)
    case nil: break
    }
    if args.flags.contains("loop") { return .loop }
    if defaults.kind == .video, hasAudio, args.values["end"] == nil { return .audio }
    let timed = defaults.kind == .timed && defaults.duration > 0 ? defaults.duration : nil
    guard let end = args.double("end") ?? timed else {
        fail("the scene is \(defaults.kind.rawValue) and has no duration: pass --end S or --loop", code: 1)
    }
    return .seconds(start: args.double("start") ?? 0, end: end)
}

func videoJob(_ args: Arguments, out: URL) -> VideoJob {
    let scene = sceneSource(args, command: "video")
    let audio = audioSpec(args, scene: scene.source)
    let range = videoRange(args, defaults: scene.defaults, hasAudio: audio != nil)
    let width = args.int("width") ?? scene.defaults.width, height = args.int("height") ?? scene.defaults.height
    let fps = args.double("fps") ?? scene.defaults.fps, supersample = args.int("supersample") ?? 1
    let edits = SceneEdit.hide(sceneVideoHides(scene.url) + args.hidden) + args.sceneEdits
    switch args.values["preset"] {
    case nil:
        return VideoJob(
            scene: scene.source, output: out, width: width, height: height, fps: fps, range: range,
            codec: args.choice("codec", VideoJob.Codec.self) ?? .prores422HQ,
            container: out.pathExtension.lowercased() == "mp4" ? .mp4 : .mov,
            color: args.choice("color", VideoJob.ColorMode.self) ?? .sdrP3, alpha: args.flags.contains("alpha"),
            supersample: supersample, toneMap: args.choice("tone", OutputEncoding.ToneMap.self) ?? .clamp,
            bitrate: args.int("bitrate"), framesInFlight: args.int("in-flight") ?? 3, edits: edits, audio: audio)
    case "youtube-live":
        // The preset fixes the codec, rate, color and audio. Size, frame rate, range and supersample stay open.
        for fixed in ["codec", "color", "bitrate", "alpha"] where args.values[fixed] != nil || args.flags.contains(fixed) {
            fail("--preset youtube-live sets --\(fixed); leave it out", code: 1)
        }
        if audio != nil { fail("--preset youtube-live carries silent audio; leave --audio out", code: 1) }
        guard out.pathExtension.lowercased() == "mp4" else { fail("--preset youtube-live writes .mp4", code: 1) }
        return .youtubeLive(scene: scene.source, output: out, width: width, height: height, fps: fps, range: range,
                            supersample: supersample, edits: edits)
    case let other?:
        fail("unknown --preset \(other); use youtube-live", code: 1)
    }
}

func video(_ args: Arguments) async {
    guard let out = args.url("out") else { fail("video needs --scene and --out", code: 1) }
    let job = videoJob(args, out: out)
    // Ctrl-C cancels the task; the exporter removes the partial file (I3).
    let task = Task {
        try await VideoExporter.export(job) { step in
            emit(["event": "frame", "index": step.frame, "count": step.total, "fps": (step.framesPerSecond * 10).rounded() / 10])
        }
    }
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler { task.cancel() }
    interrupt.resume()
    await exporting {
        let report = try await task.value
        var event: [String: Any] = ["event": "success", "kind": "video", "output": report.output.path, "width": report.width,
                                    "height": report.height, "codec": report.codec.rawValue, "color": job.color.rawValue,
                                    "frames": report.frames, "ms": Int(report.seconds * 1000), "bitrate": job.bitrate ?? 0,
                                    "cbr": job.constantBitRate, "audio": job.silentAudio || job.audio != nil]
        if let loop = report.loop { event["loop"] = loop.duration }
        emit(event)
    }
}

func verify(_ args: Arguments) async {
    guard let file = args.url("file"), let frames = args.int("frames") else { fail("verify needs --file and --frames", code: 1) }
    await exporting {
        let report = try await SeamVerifier.verify(file, expectedFrames: frames, fps: args.double("fps") ?? 30,
                                                   width: args.int("width") ?? 1920, height: args.int("height") ?? 1080)
        let c = report.container
        emit(["event": report.passed ? "pass" : "fail", "frames": c.frames, "duration": c.duration, "codec": c.codec,
              "width": c.width, "height": c.height, "exactTimes": c.presentationTimesExact,
              "primaries": c.colorPrimaries ?? "", "transfer": c.transferFunction ?? "", "matrix": c.yCbCrMatrix ?? "",
              "seam": report.seam, "medianStep": report.medianStep, "p95Step": report.p95Step, "problems": report.problems])
        if !report.passed { exit(2) }
    }
}

func plan(_ args: Arguments) async {
    let scene = sceneSource(args, command: "plan")
    let fps = args.double("fps") ?? scene.defaults.fps
    await exporting {
        let loop = try LoopAnalyzer.analyze(try scene.source.document())
        emit(["event": "plan", "duration": loop.duration, "frames": loop.frameCount(fps: fps) ?? -1, "fps": fps,
              "seamless": loop.isSeamless, "issues": loop.issues.map(\.description)])
    }
}

/// `lumenexport analyze --audio <file>`: runs the audio analysis and prints one JSON line.
func analyze(_ args: Arguments) async {
    guard let file = args.url("audio") else { fail("analyze needs --audio <file>", code: 1) }
    await exporting {
        let started = Date()
        let analysis = try await AudioAnalyzer.analyze(url: file, start: args.seconds("audio-in") ?? 0, end: args.seconds("audio-out"))
        let mean = analysis.levels.isEmpty ? 0 : analysis.levels.reduce(0, +) / Float(analysis.levels.count)
        emit(["event": "analysis", "duration": analysis.duration, "frameCount": analysis.frameCount, "meanLevel": Double(mean),
              "seconds": Date().timeIntervalSince(started)])
    }
}
