import Foundation

/// Precomputed audio features of one scene, supplied by the host. The engine does not decode audio (I-ENG-1);
/// the host analyses the file (for example with AVFoundation) and passes this value to
/// `ShaderRenderer.setAudioAnalysis(_:)`.
public struct AudioAnalysis: Sendable, Equatable {
    /// Analysis frames per second. Greater than 0.
    public let frameRate: Double
    /// Bands in each frame. Greater than 0.
    public let bandCount: Int
    /// Seconds analysed.
    public let duration: Double
    /// One smoothed RMS level in 0...1 for each frame.
    public let levels: [Float]
    /// `frameCount × bandCount` values, row-major, each in 0...1, log-spaced from low to high and already
    /// attack and release smoothed.
    public let bands: [Float]

    /// - Requires: `frameRate > 0`, `bandCount > 0`, `bands.count == levels.count * bandCount`.
    public init(frameRate: Double, bandCount: Int, duration: Double, levels: [Float], bands: [Float]) {
        precondition(frameRate > 0, "frameRate must be greater than 0")
        precondition(bandCount > 0, "bandCount must be greater than 0")
        precondition(bands.count == levels.count * bandCount, "bands must hold levels.count × bandCount values")
        self.frameRate = frameRate
        self.bandCount = bandCount
        self.duration = duration
        self.levels = levels
        self.bands = bands
    }

    /// The number of analysis frames (`levels.count`).
    public var frameCount: Int { levels.count }

    /// The audio features at `time` seconds.
    /// - Ensures: linear interpolation between the two nearest frames; `time < 0` or `time >= duration` gives
    ///   `AudioFrame.silent(bandCount:)`.
    public func frame(at time: Double) -> AudioFrame {
        guard time >= 0, time < duration, frameCount > 0 else { return .silent(bandCount: bandCount) }
        let position = time * frameRate
        let last = frameCount - 1
        let lower = min(Int(position.rounded(.down)), last)
        let upper = min(lower + 1, last)
        let mix = Float(min(max(position - Double(lower), 0), 1))
        let level = levels[lower] + (levels[upper] - levels[lower]) * mix
        var bandValues = [Float](repeating: 0, count: bandCount)
        for band in 0..<bandCount {
            let a = bands[lower * bandCount + band], b = bands[upper * bandCount + band]
            bandValues[band] = a + (b - a) * mix
        }
        return AudioFrame(level: level, bands: bandValues)
    }

    private static let magic: [UInt8] = Array("LAUD".utf8)
    private static let version: UInt32 = 1
    private static let headerSize = 32

    /// A small versioned little-endian binary form for the host's disk cache (magic "LAUD", version 1).
    /// - Ensures: `AudioAnalysis(data: a.encoded()) == a`.
    public func encoded() -> Data {
        var data = Data(Self.magic)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.reserveCapacity(Self.headerSize + 4 * (levels.count + bands.count))
        put(Self.version)
        put(frameRate.bitPattern)
        put(UInt32(bandCount))
        put(duration.bitPattern)
        put(UInt32(levels.count))
        for value in levels { put(value.bitPattern) }
        for value in bands { put(value.bitPattern) }
        return data
    }

    /// Reads the form that `encoded()` writes.
    /// - Throws: `LumenEngineError.scene` for a bad magic, an unknown version, or a size that does not match.
    public init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.headerSize, Array(bytes[0..<4]) == Self.magic else {
            throw LumenEngineError.scene("Audio analysis data has a bad magic or is too short.")
        }
        func read<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: bytes[offset..<offset + MemoryLayout<T>.size]) }
            return T(littleEndian: value)
        }
        guard read(UInt32.self, at: 4) == Self.version else {
            throw LumenEngineError.scene("Audio analysis data has an unsupported version.")
        }
        let rate = Double(bitPattern: read(UInt64.self, at: 8))
        let bandCount = Int(read(UInt32.self, at: 16))
        let duration = Double(bitPattern: read(UInt64.self, at: 20))
        let frames = Int(read(UInt32.self, at: 28))
        guard rate.isFinite, rate > 0, bandCount > 0, bandCount <= 4096, frames <= (bytes.count / 4) else {
            throw LumenEngineError.scene("Audio analysis data has an invalid header.")
        }
        guard bytes.count == Self.headerSize + 4 * (frames + frames * bandCount) else {
            throw LumenEngineError.scene("Audio analysis data has the wrong size.")
        }
        var offset = Self.headerSize
        var floats: [Float] = []
        floats.reserveCapacity(frames + frames * bandCount)
        for _ in 0..<(frames + frames * bandCount) {
            floats.append(Float(bitPattern: read(UInt32.self, at: offset)))
            offset += 4
        }
        self.init(frameRate: rate, bandCount: bandCount, duration: duration,
                  levels: Array(floats[0..<frames]), bands: Array(floats[frames...]))
    }
}

/// The audio features at one moment.
public struct AudioFrame: Sendable, Equatable {
    /// Smoothed RMS level in 0...1.
    public var level: Float
    /// Band values in 0...1, low to high.
    public var bands: [Float]

    public init(level: Float, bands: [Float]) {
        self.level = level
        self.bands = bands
    }

    /// All zero.
    /// - Ensures: `bands.count == bandCount`.
    public static func silent(bandCount: Int) -> AudioFrame {
        AudioFrame(level: 0, bands: [Float](repeating: 0, count: max(bandCount, 0)))
    }

    /// `level` gives the level; `low`, `mid` and `high` give the mean of the first, middle and last third of `bands`.
    public func value(_ band: TimelineAudioDrive.Band) -> Double {
        let count = bands.count
        func mean(_ range: Range<Int>) -> Double {
            guard !range.isEmpty else { return 0 }
            return range.reduce(0.0) { $0 + Double(bands[$1]) } / Double(range.count)
        }
        switch band {
        case .level: return Double(level)
        case .low: return mean(0..<min(max(count / 3, 1), count))
        case .mid:
            let start = count / 3
            return mean(start..<min(max(2 * count / 3, start + 1), count))
        case .high: return mean(min(2 * count / 3, max(count - 1, 0))..<count)
        }
    }
}
