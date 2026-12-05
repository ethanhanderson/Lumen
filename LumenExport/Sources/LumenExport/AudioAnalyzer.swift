import AVFoundation
import Accelerate
import CryptoKit
import Foundation
import LumenEngine

/// Turns an audio file into an `AudioAnalysis` (FFT spectrum bands and a level) for `AudioSpectrum` scenes.
/// The engine does not decode audio; this is the one analyzer. The app (preview) and the exporter both call it, so a
/// preview frame and an exported frame come from the same numbers (I12).
///
/// Method: a Hann window of 2048 samples centered on each analysis frame, a real FFT, power per bin normalised so a
/// full-scale sine is 0 dB, the mean power of the bins in each of 48 log-spaced bands (60 Hz to 8 kHz, the range of
/// speech), dB, a linear map of `bandFloor...bandCeiling` to 0...1, and a one-pole attack and release per band.
public enum AudioAnalyzer {
    /// Analysis frames per second.
    public static let frameRate: Double = 60
    /// Bands per frame.
    public static let bandCount = 48
    /// Changes when the algorithm or a constant changes; part of the cache key.
    static let algorithmVersion = 1

    /// Band power in dB (full-scale sine = 0 dB) that maps to 0 and to 1. Speech in the strong bands sits near -45 to -35 dB, measured on a sermon MP3.
    static let bandFloor: Float = -80
    static let bandCeiling: Float = -30
    /// Window RMS in dB that maps to 0 and to 1. Normal speech is near -25 dBFS.
    static let levelFloor: Float = -60
    static let levelCeiling: Float = -12
    /// Smoothing per analysis frame: how far a value moves toward a higher (attack) or lower (release) target.
    static let attack: Float = 0.5
    static let release: Float = 0.12
    static let lowestHz = 60.0
    static let highestHz = 8000.0
    static let fftSize = 2048

    /// Analyse `url` from `start` to `end`.
    /// - Requires: `start >= 0`; `end == nil` or `end > start`.
    /// - Ensures: `duration` is the trimmed length clamped to the file; `frameCount == ceil(duration × frameRate)`;
    ///   every value is in `0...1`; a silent file gives all values near 0; a pure tone peaks in the band that holds its
    ///   frequency; the result depends only on the file bytes and the arguments.
    /// - Throws: `ExportError.options` for a missing or unreadable file or a bad range; `cancelled` on task cancel.
    @concurrent
    public static func analyze(url: URL, start: Double = 0, end: Double? = nil) async throws -> AudioAnalysis {
        guard start >= 0, start.isFinite, end.map({ $0 > start && $0.isFinite }) ?? true else {
            throw ExportError.options("the audio trim must satisfy 0 <= start < end")
        }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw ExportError.options("cannot read the audio file \(url.path): \(error.localizedDescription)") }
        return try Analysis(file: file, start: start, end: end).run()
    }

    /// Same value as `analyze(url:start:end:)`, with a cache file in `cacheDirectory`.
    /// - Ensures: the key is (absolute path, file size, modification date, start, end, frameRate, bandCount,
    ///   `algorithmVersion`); a valid cache file is read; otherwise the analysis runs and the file is written atomically.
    ///   A cache file that cannot be read or decoded is ignored.
    /// - Throws: as `analyze(url:start:end:)`.
    public static func cachedAnalysis(url: URL, start: Double = 0, end: Double? = nil,
                                      cacheDirectory: URL) async throws -> AudioAnalysis {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch { throw ExportError.options("cannot read the audio file \(url.path): \(error.localizedDescription)") }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = [url.standardizedFileURL.path, "\(size)", "\(modified)", "\(start)", end.map { "\($0)" } ?? "end",
                   "\(frameRate)", "\(bandCount)", "v\(algorithmVersion)"].joined(separator: "|")
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
        let cacheFile = cacheDirectory.appendingPathComponent("\(name).lumenaudio")
        if let data = try? Data(contentsOf: cacheFile), let cached = try? AudioAnalysis(data: data) { return cached }
        let analysis = try await analyze(url: url, start: start, end: end)
        // The cache is an optimisation: a failed write must not fail the export.
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? analysis.encoded().write(to: cacheFile, options: .atomic)
        return analysis
    }

    /// One analysis run: streams the file in chunks and keeps only the samples of the next FFT windows.
    private struct Analysis {
        let file: AVAudioFile
        let sampleRate: Double
        let first: Int
        let total: Int
        let frames: Int
        let plan: Plan

        init(file: AVAudioFile, start: Double, end: Double?) throws {
            self.file = file
            let rate = file.processingFormat.sampleRate
            sampleRate = rate
            let length = Int(file.length)
            first = min(Int((start * rate).rounded()), length)
            let last = min(end.map { Int(($0 * rate).rounded()) } ?? length, length)
            let trimmed = max(0, last - first)
            total = trimmed
            frames = Int((Double(trimmed) / rate * AudioAnalyzer.frameRate - 1e-9).rounded(.up))
            plan = try Plan(sampleRate: rate)
        }

        func run() throws -> AudioAnalysis {
            let size = AudioAnalyzer.fftSize, half = size / 2
            var bands = [Float](repeating: 0, count: frames * AudioAnalyzer.bandCount)
            var levels = [Float](repeating: 0, count: frames)
            var state = Smoother(bandCount: AudioAnalyzer.bandCount)
            var window = [Float](repeating: 0, count: size)
            var window2 = [Float](repeating: 0, count: size)
            var buffer: [Float] = []
            var bufferStart = 0 // trimmed-sample index of buffer[0]
            var next = 0 // next analysis frame
            var read = 0
            let chunk = 1 << 16
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
            file.framePosition = AVAudioFramePosition(first)
            while next < frames {
                if Task.isCancelled { throw ExportError.cancelled }
                read += try Self.readChunk(file, into: pcm, wanted: min(chunk, total - read), appendingTo: &buffer)
                if pcm.frameLength == 0 { read = total }
                let available = read >= total ? Int.max : bufferStart + buffer.count
                while next < frames {
                    let center = Int((Double(next) / AudioAnalyzer.frameRate * sampleRate).rounded())
                    guard center + half <= available else { break }
                    let begin = center - half - bufferStart
                    for index in 0..<size {
                        let at = begin + index
                        window[index] = at >= 0 && at < buffer.count && bufferStart + at < total ? buffer[at] : 0
                    }
                    let level = plan.analyse(window: &window, scratch: &window2, into: &state)
                    let row = next * AudioAnalyzer.bandCount
                    for band in 0..<AudioAnalyzer.bandCount { bands[row + band] = state.bands[band] }
                    levels[next] = state.smoothLevel(level)
                    next += 1
                }
                let keepFrom = max(0, Int((Double(next) / AudioAnalyzer.frameRate * sampleRate).rounded()) - half - bufferStart)
                let drop = min(keepFrom, buffer.count)
                if drop > 0 { buffer.removeFirst(drop); bufferStart += drop }
            }
            return AudioAnalysis(frameRate: AudioAnalyzer.frameRate, bandCount: AudioAnalyzer.bandCount,
                                 duration: Double(total) / sampleRate, levels: levels, bands: bands)
        }

        /// Reads up to `wanted` frames, appends them as mono to `buffer`, and returns how many were read.
        private static func readChunk(_ file: AVAudioFile, into pcm: AVAudioPCMBuffer, wanted: Int,
                                      appendingTo buffer: inout [Float]) throws -> Int {
            pcm.frameLength = 0
            guard wanted > 0 else { return 0 }
            do { try file.read(into: pcm, frameCount: AVAudioFrameCount(wanted)) }
            catch { throw ExportError.options("cannot decode the audio file: \(error.localizedDescription)") }
            buffer.append(contentsOf: mono(pcm))
            return Int(pcm.frameLength)
        }

        /// The channels averaged to one.
        private static func mono(_ pcm: AVAudioPCMBuffer) -> [Float] {
            let count = Int(pcm.frameLength), channels = Int(pcm.format.channelCount)
            guard let data = pcm.floatChannelData else { return [] }
            var sum = [Float](repeating: 0, count: count)
            for channel in 0..<channels { vDSP.add(sum, UnsafeBufferPointer(start: data[channel], count: count), result: &sum) }
            return channels == 1 ? sum : vDSP.multiply(1 / Float(channels), sum)
        }
    }

    /// The smoothed band values and level of the previous frame.
    private struct Smoother {
        var bands: [Float]
        var level: Float = 0

        init(bandCount: Int) { bands = [Float](repeating: 0, count: bandCount) }

        mutating func smooth(_ index: Int, _ target: Float) {
            let old = bands[index]
            bands[index] = old + (target > old ? AudioAnalyzer.attack : AudioAnalyzer.release) * (target - old)
        }

        mutating func smoothLevel(_ target: Float) -> Float {
            level += (target > level ? AudioAnalyzer.attack : AudioAnalyzer.release) * (target - level)
            return level
        }
    }

    /// The FFT setup, the Hann window, and the bin weights of each band, for one sample rate.
    private struct Plan {
        let log2n: vDSP_Length
        let setup: FFTSetup
        let hann: [Float]
        /// For each band: the FFT bins and their weights (weights sum to 1); empty for a band above the Nyquist frequency.
        let weights: [[(bin: Int, weight: Float)]]
        /// 1 / (sum of the window)², so a full-scale sine has power 1.
        let powerScale: Float

        init(sampleRate: Double) throws {
            let size = AudioAnalyzer.fftSize
            log2n = vDSP_Length(log2(Double(size)))
            guard let made = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { throw ExportError.encode("cannot create the FFT") }
            setup = made
            hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
            let sum = hann.reduce(0, +)
            powerScale = 1 / (sum * sum)
            let binHz = sampleRate / Double(size)
            let ratio = pow(AudioAnalyzer.highestHz / AudioAnalyzer.lowestHz, 1 / Double(AudioAnalyzer.bandCount))
            let top = Double(size / 2 - 1)
            weights = (0..<AudioAnalyzer.bandCount).map { band in
                let low = AudioAnalyzer.lowestHz * pow(ratio, Double(band)), high = low * ratio
                let firstBin = Int((low / binHz).rounded(.up)), lastBin = Int((high / binHz).rounded(.down))
                // A band above the Nyquist frequency (a low-rate file, such as 11 025 Hz) has no bins: it stays at 0.
                if low / binHz >= top { return [] }
                if firstBin <= lastBin {
                    let bins = (max(firstBin, 1)...min(lastBin, Int(top)))
                    return bins.map { (bin: $0, weight: 1 / Float(bins.count)) }
                }
                // A band narrower than a bin: interpolate the two bins around its center.
                let position = min(max(sqrt(low * high) / binHz, 1), top - 1)
                let lower = Int(position), fraction = Float(position - Double(lower))
                return [(bin: lower, weight: 1 - fraction), (bin: lower + 1, weight: fraction)]
            }
        }

        /// Window RMS (as 0...1 level target) of the samples; band targets are smoothed into `state`.
        func analyse(window: inout [Float], scratch: inout [Float], into state: inout Smoother) -> Float {
            let size = AudioAnalyzer.fftSize, half = size / 2
            let rms = vDSP.rootMeanSquare(window)
            vDSP.multiply(window, hann, result: &scratch)
            var real = [Float](repeating: 0, count: half), imaginary = [Float](repeating: 0, count: half)
            var power = [Float](repeating: 0, count: half)
            real.withUnsafeMutableBufferPointer { re in
                imaginary.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    scratch.withUnsafeBufferPointer { input in
                        input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(half))
                }
            }
            // vDSP_fft_zrip scales a forward real transform by 2, so the squared magnitudes are 4× too large.
            let scale = powerScale / 4
            for band in 0..<AudioAnalyzer.bandCount {
                var mean: Float = 0
                for entry in weights[band] { mean += power[entry.bin] * entry.weight }
                state.smooth(band, Self.unit(10 * log10(max(mean * scale, 1e-12)), AudioAnalyzer.bandFloor, AudioAnalyzer.bandCeiling))
            }
            return Self.unit(20 * log10(max(rms, 1e-6)), AudioAnalyzer.levelFloor, AudioAnalyzer.levelCeiling)
        }

        private static func unit(_ value: Float, _ floor: Float, _ ceiling: Float) -> Float {
            min(max((value - floor) / (ceiling - floor), 0), 1)
        }
    }
}
