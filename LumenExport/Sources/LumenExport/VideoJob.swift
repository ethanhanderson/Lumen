import AVFoundation
import LumenEngine
import Foundation

/// One video export.
public struct VideoJob: Sendable {
    public enum Range: Sendable, Equatable {
        /// One full seamless repeat of the scene: its loop duration, checked before any frame is rendered.
        case loop
        /// An explicit stretch of scene time, in seconds.
        case seconds(start: Double, end: Double)
        /// From 0 to the trimmed length of `audio` (frames = ceil(duration × fps)). Needs `audio`.
        case audio
    }

    /// Raw values match the app's saved settings and the CLI flags.
    public enum Codec: String, Codable, Sendable, CaseIterable {
        case prores422Proxy, prores422LT, prores422
        /// 10-bit 4:2:2, the highest-quality ProRes without alpha. The default.
        case prores422HQ
        case prores4444, prores4444XQ
        case hevc10, hevcAlpha, h264

        var avCodec: AVVideoCodecType {
            switch self {
            case .prores422Proxy: .proRes422Proxy
            case .prores422LT: .proRes422LT
            case .prores422: .proRes422
            case .prores422HQ: .proRes422HQ
            case .prores4444: .proRes4444
            case .prores4444XQ: .appleProRes4444XQ
            case .hevc10: .hevc
            case .hevcAlpha: .hevcWithAlpha
            case .h264: .h264
            }
        }
    }

    public enum Container: String, Codable, Sendable, CaseIterable { case mov, mp4 }

    /// The output transfer and gamut. SDR modes use the BT.709 curve; `hlg` and `pq` are BT.2100 with BT.2020 primaries.
    public enum ColorMode: String, Codable, Sendable, CaseIterable { case sdrP3, sdrRec709, hlg, pq }

    public var scene: SceneSource
    public var output: URL
    public var width: Int
    public var height: Int
    public var fps: Double
    public var range: Range
    public var codec: Codec
    public var container: Container
    public var color: ColorMode
    /// Keep alpha. Only `prores4444`, `prores4444XQ`, and `hevcAlpha` carry it.
    public var alpha: Bool
    /// Render at `supersample ×` the size and average down: 1, 2, or 4.
    public var supersample: Int
    /// `.clamp` follows the scene (ACES when `canvas.toneMapping` asks for it); another value overrides it.
    public var toneMap: OutputEncoding.ToneMap
    /// Bits per second for `h264` and `hevc10`; nil uses the codec default.
    public var bitrate: Int?
    /// Frames between keyframes; nil uses the codec default.
    public var keyframeInterval: Int?
    /// Hold `bitrate` constant (live ingest). Only `h264` and `hevc10`.
    public var constantBitRate: Bool
    /// Add a silent AAC stereo track (44.1 kHz, 128 kb/s). See I10.
    public var silentAudio: Bool
    /// A track of sound from a file, trimmed. Mutually exclusive with `silentAudio`. See I12.
    public var audio: AudioTrackSpec?
    /// Where the audio analysis cache lives; nil uses `LumenAudioCache` in the temporary directory.
    public var audioCacheDirectory: URL?
    /// How many frames may be between "render started" and "appended to the file".
    public var framesInFlight: Int
    public var edits: [SceneEdit]

    public init(scene: SceneSource, output: URL, width: Int = 1920, height: Int = 1080, fps: Double = 30,
                range: Range = .loop, codec: Codec = .prores422HQ, container: Container = .mov,
                color: ColorMode = .sdrP3, alpha: Bool = false, supersample: Int = 1,
                toneMap: OutputEncoding.ToneMap = .clamp, bitrate: Int? = nil, keyframeInterval: Int? = nil,
                constantBitRate: Bool = false, silentAudio: Bool = false, framesInFlight: Int = 3,
                edits: [SceneEdit] = [], audio: AudioTrackSpec? = nil, audioCacheDirectory: URL? = nil) {
        self.audio = audio
        self.audioCacheDirectory = audioCacheDirectory
        self.scene = scene
        self.output = output
        self.width = width
        self.height = height
        self.fps = fps
        self.range = range
        self.codec = codec
        self.container = container
        self.color = color
        self.alpha = alpha
        self.supersample = supersample
        self.toneMap = toneMap
        self.bitrate = bitrate
        self.keyframeInterval = keyframeInterval
        self.constantBitRate = constantBitRate
        self.silentAudio = silentAudio
        self.framesInFlight = framesInFlight
        self.edits = edits
    }

    /// YouTube Live ingest (support.google.com/youtube/answer/2853702): H.264 High, `.mp4`, CBR at
    /// `youtubeLiveBitrate`, a 2 s keyframe interval, Rec. 709 SDR, and a silent AAC stereo track.
    /// - Ensures: `keyframeInterval == round(2 × fps)`; `silentAudio`; `constantBitRate`. See I11.
    public static func youtubeLive(scene: SceneSource, output: URL, width: Int, height: Int, fps: Double = 30,
                                   range: Range, supersample: Int = 1, edits: [SceneEdit] = []) -> VideoJob {
        VideoJob(scene: scene, output: output, width: width, height: height, fps: fps, range: range,
                 codec: .h264, container: .mp4, color: .sdrRec709, supersample: supersample,
                 bitrate: youtubeLiveBitrate(height: min(width, height), fps: fps),
                 keyframeInterval: Int((fps * 2).rounded()), constantBitRate: true, silentAudio: true, edits: edits)
    }

    /// YouTube's recommended H.264 rate (bits/s): the smallest row at or above the short side; above 30 fps the 60 fps row.
    public static func youtubeLiveBitrate(height: Int, fps: Double) -> Int {
        let high = fps > 30.5
        let mbps: Int
        switch height {
        case ...480: mbps = 4
        case ...720: mbps = 8
        case ...1080: mbps = high ? 17 : 14
        case ...1440: mbps = high ? 34 : 21
        default: mbps = high ? 50 : 42
        }
        return mbps * 1_000_000
    }

    public var carriesAlpha: Bool { codec == .prores4444 || codec == .prores4444XQ || codec == .hevcAlpha }

    /// - Ensures: returns only if the size is even and in 16...16384, `framesInFlight` is in 1...8, the range is
    ///   valid, `supersample` is 1, 2, or 4, `alpha` goes with a codec that carries it, `.mp4` holds `hevc10`,
    ///   `hevcAlpha`, or `h264`, `constantBitRate` goes with `h264` or `hevc10`, and `hlg`/`pq` go with `hevc10`,
    ///   `prores422HQ`, `prores4444`, or `prores4444XQ`.
    /// - Throws: `ExportError.options` naming the first broken rule.
    func validate() throws {
        guard (16...16384).contains(width), (16...16384).contains(height) else {
            throw ExportError.options("size \(width)×\(height) must be 16…16384 per side")
        }
        guard width % 2 == 0, height % 2 == 0 else { throw ExportError.options("video width and height must be even") }
        guard (1...8).contains(framesInFlight) else { throw ExportError.options("framesInFlight must be 1…8") }
        if case .seconds(let start, let end) = range, !(start >= 0 && end > start && end.isFinite) {
            throw ExportError.options("the time range must satisfy 0 <= start < end")
        }
        try validateAudio()
        try validateCodec()
    }

    /// The audio rules of `validate()`: `.audio` needs a track, a track and `silentAudio` exclude each other, and the trim is valid.
    private func validateAudio() throws {
        if range == .audio, audio == nil { throw ExportError.options("the audio range needs an audio file") }
        guard let audio else { return }
        if silentAudio { throw ExportError.options("audio and silentAudio cannot both be set") }
        guard audio.start >= 0, audio.start.isFinite, audio.end.map({ $0 > audio.start && $0.isFinite }) ?? true else {
            throw ExportError.options("the audio trim must satisfy 0 <= start < end")
        }
    }

    var isHDR: Bool { color == .hlg || color == .pq }

    /// The codec rules of `validate()`: supersample, alpha, container, constant bit rate, and HDR.
    private func validateCodec() throws {
        guard [1, 2, 4].contains(supersample) else { throw ExportError.options("supersample must be 1, 2, or 4") }
        if alpha, !carriesAlpha {
            throw ExportError.options("\(codec.rawValue) has no alpha; use prores4444, prores4444XQ, or hevcAlpha")
        }
        if container == .mp4, ![.hevc10, .hevcAlpha, .h264].contains(codec) {
            throw ExportError.options(".mp4 holds hevc10, hevcAlpha, or h264 only")
        }
        if constantBitRate, ![.hevc10, .h264].contains(codec) {
            throw ExportError.options("constant bit rate needs h264 or hevc10")
        }
        if isHDR, ![.hevc10, .prores422HQ, .prores4444, .prores4444XQ].contains(codec) {
            throw ExportError.options("\(color.rawValue) needs hevc10, prores422HQ, prores4444, or prores4444XQ")
        }
    }
}

public struct ExportProgress: Sendable {
    public var frame: Int
    public var total: Int
    /// Frames written per second of wall time so far.
    public var framesPerSecond: Double
    public var fraction: Double { total == 0 ? 0 : Double(frame) / Double(total) }
}

public struct VideoReport: Sendable {
    public var output: URL
    public var width: Int
    public var height: Int
    public var frames: Int
    public var fps: Double
    /// Duration of the file in seconds: frames ÷ fps.
    public var duration: Double
    public var codec: VideoJob.Codec
    /// For `.loop` exports: the loop that was checked.
    public var loop: LoopSpec?
    /// Wall time of the export.
    public var seconds: Double
}

/// The sound of an audio video: a file and the stretch of it to use.
public struct AudioTrackSpec: Sendable, Equatable {
    public var url: URL
    /// Seconds into the file where the track starts.
    public var start: Double
    /// Seconds into the file where the track ends; nil runs to the end of the file.
    public var end: Double?

    public init(url: URL, start: Double = 0, end: Double? = nil) {
        self.url = url
        self.start = start
        self.end = end
    }

    /// The scene's `audio` block, resolved. A relative `file` resolves against the scene's asset folder (else the
    /// scene file's folder); `~` expands; an absolute path stays.
    /// - Ensures: nil when the scene has no `audio.file`.
    /// - Throws: `ExportError.scene` if the scene does not decode.
    public static func from(scene: SceneSource) throws -> AudioTrackSpec? {
        let loaded = try scene.load()
        guard let audio = loaded.document.audio, let file = audio.file, !file.isEmpty else { return nil }
        let url: URL
        if file.hasPrefix("/") || file.hasPrefix("~") {
            url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
        } else if let folder = loaded.assetDirectory {
            url = folder.appendingPathComponent(file)
        } else if case .file(let sceneFile, _) = scene {
            url = sceneFile.deletingLastPathComponent().appendingPathComponent(file)
        } else {
            url = URL(fileURLWithPath: file)
        }
        return AudioTrackSpec(url: url, start: audio.start ?? 0, end: audio.end)
    }
}
