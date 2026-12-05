import AVFoundation
import Foundation
import LumenEngine
import Testing
@testable import LumenExport

/// Writes a mono 16-bit WAV: `seconds` long, with a sine of `frequency` from `toneStart` on, or silence if `frequency` is nil.
private func writeWAV(_ name: String, seconds: Double, frequency: Double?, toneStart: Double = 0,
                      sampleRate: Double = 44_100) throws -> URL {
    let url = scratchURL(name)
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
                                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let count = AVAudioFrameCount(seconds * sampleRate)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count))
    buffer.frameLength = count
    let samples = try #require(buffer.floatChannelData)[0]
    for index in 0..<Int(count) {
        let time = Double(index) / sampleRate
        samples[index] = frequency.map { time >= toneStart ? Float(0.5 * sin(2 * Double.pi * $0 * time)) : 0 } ?? 0
    }
    try file.write(from: buffer)
    return url
}

private func band(of frequency: Double) -> Int {
    Int(log(frequency / 60) / log(8000.0 / 60) * Double(AudioAnalyzer.bandCount))
}

private func argmax(_ values: ArraySlice<Float>) -> Int {
    values.enumerated().max { $0.element < $1.element }?.offset ?? -1
}

@Suite("Audio analysis", .serialized)
struct AudioAnalysisTests {
    @Test func frameCountDurationAndRange() async throws {
        let url = try writeWAV("tone.wav", seconds: 3, frequency: 1000)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        #expect(analysis.frameRate == 60 && analysis.bandCount == 48)
        #expect(abs(analysis.duration - 3) < 1e-3)
        #expect(analysis.frameCount == 180)
        #expect(analysis.bands.count == 180 * 48 && analysis.levels.count == 180)
        #expect((analysis.bands + analysis.levels).allSatisfy { (0...1).contains($0) })
    }

    @Test func toneHasItsPeakInTheBandThatHoldsItsFrequency() async throws {
        let url = try writeWAV("tone.wav", seconds: 2, frequency: 1000)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        let row = analysis.bands[(60 * 48)..<(61 * 48)]
        #expect(argmax(row) == band(of: 1000))
        #expect(row.max() ?? 0 > 0.7, "a half-scale tone is strong")
        #expect(analysis.levels[60] > 0.5)
    }

    /// An 11 025 Hz file (two NCBF sermons) cannot hold the top bands (up to 8 kHz): they are 0, and the analysis does not trap.
    @Test func aLowSampleRateFileLeavesTheBandsAboveNyquistAtZero() async throws {
        let url = try writeWAV("low-rate.wav", seconds: 2, frequency: 1000, sampleRate: 11_025)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        let row = analysis.bands[(60 * 48)..<(61 * 48)]
        #expect(argmax(row) == band(of: 1000))
        #expect(Array(row)[band(of: 6000)...].allSatisfy { $0 == 0 })
    }

    @Test func silenceIsNearZero() async throws {
        let url = try writeWAV("silence.wav", seconds: 2, frequency: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        #expect(analysis.frameCount == 120)
        #expect((analysis.bands + analysis.levels).allSatisfy { $0 < 0.01 })
    }

    @Test func onsetIsWithinTwoAnalysisFrames() async throws {
        let url = try writeWAV("onset.wav", seconds: 2, frequency: 1000, toneStart: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        let first = try #require(analysis.levels.firstIndex { $0 > 0.2 })
        #expect(abs(first - 60) <= 2, "the tone starts at frame 60; the level first rose at \(first)")
        #expect(analysis.levels[..<55].allSatisfy { $0 < 0.01 })
    }

    @Test func trimDurationAndDeterminism() async throws {
        let url = try writeWAV("trim.wav", seconds: 3, frequency: 1000, toneStart: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        let trimmed = try await AudioAnalyzer.analyze(url: url, start: 0.5, end: 2.5)
        #expect(abs(trimmed.duration - 2) < 1e-3 && trimmed.frameCount == 120)
        let first = try #require(trimmed.levels.firstIndex { $0 > 0.2 })
        #expect(abs(first - 30) <= 2, "the tone starts 0.5 s into the trim")
        #expect(try await AudioAnalyzer.analyze(url: url, start: 0.5, end: 2.5) == trimmed)
        let clamped = try await AudioAnalyzer.analyze(url: url, start: 2, end: 10)
        #expect(abs(clamped.duration - 1) < 1e-3, "the end clamps to the file")
    }

    /// A long file crosses many read chunks; the sliding window must not lose samples between them.
    @Test func aLongToneKeepsItsLevelAcrossReadChunks() async throws {
        let url = try writeWAV("long.wav", seconds: 20, frequency: 1000)
        defer { try? FileManager.default.removeItem(at: url) }
        let analysis = try await AudioAnalyzer.analyze(url: url)
        #expect(analysis.frameCount == 1200)
        #expect(analysis.levels[60...].allSatisfy { $0 > 0.9 })
        #expect(analysis.bands[(1199 * 48)..<(1200 * 48)].max() ?? 0 > 0.7)
    }

    @Test func missingFileAndBadRangeThrowOptions() async throws {
        let missing = scratchURL("missing.wav")
        await #expect(throws: ExportError.self) { try await AudioAnalyzer.analyze(url: missing) }
        let url = try writeWAV("range.wav", seconds: 1, frequency: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: ExportError.self) { try await AudioAnalyzer.analyze(url: url, start: 2, end: 1) }
    }

    @Test func cacheRoundTrip() async throws {
        let url = try writeWAV("cache.wav", seconds: 2, frequency: 1000)
        let cache = scratchURL("cache-dir")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: cache) }
        let direct = try await AudioAnalyzer.analyze(url: url)
        let first = try await AudioAnalyzer.cachedAnalysis(url: url, cacheDirectory: cache)
        let files = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        #expect(first == direct && files.count == 1)
        #expect(try await AudioAnalyzer.cachedAnalysis(url: url, cacheDirectory: cache) == direct)
        // A different trim is a different key; a damaged cache file is ignored.
        _ = try await AudioAnalyzer.cachedAnalysis(url: url, start: 0.5, cacheDirectory: cache)
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).count == 2)
        for name in files { try Data("junk".utf8).write(to: cache.appendingPathComponent(name)) }
        #expect(try await AudioAnalyzer.cachedAnalysis(url: url, cacheDirectory: cache) == direct)
    }
}

private func audioScene(audioJSON: String = "") -> Data {
    Data("""
    {"schemaVersion":1,"id":"sermon","meta":{"name":"Sermon","kind":"video"},
     "canvas":{"width":64,"height":64,"fps":30,"background":"#000000"}\(audioJSON),
     "root":{"type":"SolidColor","id":"ground","props":{"color":"#223344"}}}
    """.utf8)
}

@Suite("Audio video", .serialized)
struct AudioVideoTests {
    @Test func audioVideoHasOneAudioTrackAsLongAsTheVideoI12() async throws {
        let source = try writeWAV("source.wav", seconds: 3.5, frequency: 440)
        let output = scratchURL("audio.mp4")
        let cache = scratchURL("cache")
        defer { for url in [source, output, cache] { try? FileManager.default.removeItem(at: url) } }
        let report = try await VideoExporter.export(VideoJob(
            scene: .json(audioScene()), output: output, width: 64, height: 64, fps: 30, range: .audio, codec: .h264,
            container: .mp4, audio: AudioTrackSpec(url: source, start: 0.5, end: 2.5), audioCacheDirectory: cache))
        #expect(report.frames == 60 && abs(report.duration - 2) < 1e-9)
        let asset = AVURLAsset(url: output)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let videoSeconds = try await video.load(.timeRange).duration.seconds
        let audioSeconds = try await audio.load(.timeRange).duration.seconds
        #expect(abs(videoSeconds - 2) < 1e-6)
        #expect(abs(audioSeconds - videoSeconds) <= 1.0 / 30, "audio \(audioSeconds) s, video \(videoSeconds) s")
        let format = try #require(try await audio.load(.formatDescriptions).first)
        let description = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        #expect(description.mSampleRate == 48_000 && description.mChannelsPerFrame == 2 && description.mFormatID == kAudioFormatMPEG4AAC)
    }

    @Test func audioRangeNeedsAudioAndExcludesSilentAudio() throws {
        let scene = SceneSource.json(audioScene())
        let noAudio = VideoJob(scene: scene, output: scratchURL("a.mp4"), width: 64, height: 64, range: .audio, codec: .h264, container: .mp4)
        #expect(throws: ExportError.self) { try noAudio.validate() }
        var both = VideoJob(scene: scene, output: scratchURL("b.mp4"), width: 64, height: 64, range: .audio, codec: .h264,
                            container: .mp4, silentAudio: true, audio: AudioTrackSpec(url: scratchURL("x.wav")))
        #expect(throws: ExportError.self) { try both.validate() }
        both.silentAudio = false
        #expect(throws: Never.self) { try both.validate() }
        both.audio?.end = 0
        #expect(throws: ExportError.self) { try both.validate() }
    }

    @Test func sceneAudioBlockResolvesAgainstTheAssetFolder() throws {
        let folder = URL(fileURLWithPath: "/tmp/assets")
        let json = audioScene(audioJSON: #","audio":{"file":"talk.mp3","start":5,"end":65}"#)
        #expect(try AudioTrackSpec.from(scene: .json(json, assetDirectory: folder))
                == AudioTrackSpec(url: folder.appendingPathComponent("talk.mp3"), start: 5, end: 65))
        let absolute = audioScene(audioJSON: #","audio":{"file":"/Volumes/x/talk.mp3"}"#)
        #expect(try AudioTrackSpec.from(scene: .json(absolute))?.url.path == "/Volumes/x/talk.mp3")
        let home = audioScene(audioJSON: #","audio":{"file":"~/talk.mp3"}"#)
        #expect(try AudioTrackSpec.from(scene: .json(home))?.url.path == NSHomeDirectory() + "/talk.mp3")
        #expect(try AudioTrackSpec.from(scene: .json(audioScene())) == nil)
    }
}
