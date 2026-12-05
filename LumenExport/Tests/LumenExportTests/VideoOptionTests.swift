import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import LumenEngine
import Testing
@testable import LumenExport

/// One sample of a decoded or compressed track.
private struct Sample {
    var time: CMTime
    var decodeTime: CMTime
    var isSync: Bool
    var alpha: [UInt8]
}

/// Every sample of the first video track. With `decode`, the frames are decoded to BGRA and the alpha bytes kept.
private func readVideo(_ url: URL, decode: Bool = false) async throws -> [Sample] {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let settings: [String: Any]? = decode ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA] : nil
    let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: settings))
    try reader.start()
    var samples: [Sample] = []
    while let ready = try await provider.next() {
        let sample: Sample? = ready.withUnsafeSampleBuffer { buffer in
            guard CMSampleBufferGetNumSamples(buffer) > 0 else { return nil }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            return Sample(time: CMSampleBufferGetPresentationTimeStamp(buffer), decodeTime: CMSampleBufferGetDecodeTimeStamp(buffer),
                          isSync: attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true,
                          alpha: CMSampleBufferGetImageBuffer(buffer).map(alphaBytes) ?? [])
        }
        if let sample { samples.append(sample) }
    }
    return samples
}

private func alphaBytes(_ buffer: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    return (0..<CVPixelBufferGetHeight(buffer)).flatMap { row in
        (0..<CVPixelBufferGetWidth(buffer)).map { base[row * rowBytes + $0 * 4 + 3] }
    }
}

private func trackTags(_ url: URL) async throws -> (primaries: String?, transfer: String?, matrix: String?) {
    let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
    let description = try #require(try await track.load(.formatDescriptions).first)
    func tag(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(description, extensionKey: key) as? String }
    return (tag(kCMFormatDescriptionExtension_ColorPrimaries), tag(kCMFormatDescriptionExtension_TransferFunction),
            tag(kCMFormatDescriptionExtension_YCbCrMatrix))
}

@Suite("Video options", .serialized)
struct VideoOptionTests {
    /// Ported from the engine's `testProResFrameCountAndColorTags` (I1, I4).
    @Test func proResFrameCountAndColorTagsI1I4() async throws {
        let url = scratchURL("clip.mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try await VideoExporter.export(VideoJob(scene: .json(layeredScene()), output: url, width: 320, height: 180,
                                                             fps: 30, range: .seconds(start: 0, end: 0.5), codec: .prores422HQ))
        #expect(report.frames == 15)
        let samples = try await readVideo(url)
        #expect(samples.count == 15)
        #expect(try await AVURLAsset(url: url).load(.duration) == CMTime(value: 1, timescale: 2))
        let tags = try await trackTags(url)
        #expect(tags.primaries == kCVImageBufferColorPrimaries_P3_D65 as String)
        #expect(tags.transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String)
    }

    /// Ported from the engine's `testNTSCRateHasNoDrift` (I1).
    @Test func ntscRateHasNoDriftI1() throws {
        let clock = try FrameClock(fps: 29.97)
        #expect(abs(clock.seconds(of: 18282) - Double(18282) * 1001 / 30000) < 1e-9)
        #expect(abs(clock.seconds(of: 18282) - CMTimeGetSeconds(clock.time(of: 18282))) < 1e-9)
        #expect(abs(Double(18282) / 29.97 - clock.seconds(of: 18282)) > 1e-4, "frame / 29.97 drifts")
        #expect(abs(clock.time(of: 30_000).seconds - 30_000.0 * 1001 / 30_000) < 1e-9)
    }

    /// Ported from the engine's `testYouTubeLivePresetRates` (I11).
    @Test func youTubeLivePresetRatesI11() throws {
        let url = scratchURL("never.mp4"), scene = SceneSource.json(layeredScene())
        let preset = VideoJob.youtubeLive(scene: scene, output: url, width: 1920, height: 1080, range: .seconds(start: 0, end: 42))
        #expect(throws: Never.self) { try preset.validate() }
        #expect(preset.codec == .h264 && preset.container == .mp4 && preset.color == .sdrRec709)
        #expect(preset.keyframeInterval == 60 && preset.constantBitRate && preset.silentAudio)
        #expect(preset.bitrate == 14_000_000)
        #expect(VideoJob.youtubeLiveBitrate(height: 1080, fps: 60) == 17_000_000)
        #expect(VideoJob.youtubeLiveBitrate(height: 720, fps: 30) == 8_000_000)
        #expect(VideoJob.youtubeLiveBitrate(height: 1440, fps: 30) == 21_000_000)
        #expect(VideoJob.youtubeLiveBitrate(height: 2160, fps: 60) == 50_000_000)
        // A portrait canvas takes the row of its short side.
        #expect(VideoJob.youtubeLive(scene: scene, output: url, width: 1080, height: 1920, range: .loop).bitrate == 14_000_000)
        #expect(VideoJob.youtubeLive(scene: scene, output: url, width: 1280, height: 720, fps: 60, range: .loop).keyframeInterval == 120)
        #expect(throws: ExportError.self) {
            try VideoJob(scene: scene, output: url, width: 320, height: 180, codec: .prores422HQ, constantBitRate: true).validate()
        }
    }

    /// Ported from the engine's `testYouTubeLiveFileHasExactGOPAndSilentAudio` (I10, I11).
    @Test func youTubeLiveFileHasExactGOPAndSilentAudioI10I11() async throws {
        let url = scratchURL("live.mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let job = VideoJob.youtubeLive(scene: .json(layeredScene()), output: url, width: 640, height: 360, range: .seconds(start: 0, end: 4.5))
        let report = try await VideoExporter.export(job)
        #expect(report.frames == 135)
        let asset = AVURLAsset(url: url)
        let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let audioFormat = try #require(try await audio.load(.formatDescriptions).first)
        let stream = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee)
        #expect(stream.mFormatID == kAudioFormatMPEG4AAC && stream.mSampleRate == 44_100 && stream.mChannelsPerFrame == 2)
        #expect(abs(try await audio.load(.timeRange).duration.seconds - 4.5) < 0.03)
        // Sync samples sit exactly every 60 frames, and no frame is reordered.
        let samples = try await readVideo(url)
        #expect(samples.count == 135)
        #expect(samples.indices.filter { samples[$0].isSync } == [0, 60, 120])
        #expect(samples.indices.allSatisfy { samples[$0].time == CMTime(value: CMTimeValue($0), timescale: 30) })
        let decodeTimes = samples.map(\.decodeTime).filter(\.isValid)
        #expect(zip(decodeTimes, decodeTimes.dropFirst()).allSatisfy { $0 < $1 })
    }

    /// I10: without `silentAudio` the file has no audio track.
    @Test func noSilentAudioMeansNoAudioTrackI10() async throws {
        let url = scratchURL("mute.mov")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await VideoExporter.export(VideoJob(scene: .json(layeredScene()), output: url, width: 64, height: 64,
                                                    range: .seconds(start: 0, end: 0.2), codec: .prores422Proxy))
        #expect(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty)
    }

    /// Ported from the engine's `testVideoOptionValidation`.
    @Test func videoOptionValidation() {
        let url = scratchURL("never.mov"), scene = SceneSource.json(layeredScene())
        let range = VideoJob.Range.seconds(start: 0, end: 1)
        #expect(throws: ExportError.self) { try VideoJob(scene: scene, output: url, width: 321, height: 180, range: range).validate() }
        #expect(throws: ExportError.self) { try VideoJob(scene: scene, output: url, width: 320, height: 180, range: range, codec: .prores422HQ, alpha: true).validate() }
        #expect(throws: ExportError.self) { try VideoJob(scene: scene, output: url, width: 320, height: 180, range: range, codec: .prores422, container: .mp4).validate() }
        #expect(throws: ExportError.self) { try VideoJob(scene: scene, output: url, width: 320, height: 180, range: range, codec: .h264, color: .pq).validate() }
        #expect(throws: ExportError.self) { try VideoJob(scene: scene, output: url, width: 320, height: 180, range: range, supersample: 3).validate() }
        #expect(throws: Never.self) { try VideoJob(scene: scene, output: url, width: 320, height: 180, range: range, codec: .hevc10, container: .mp4, color: .hlg).validate() }
    }

    /// I4: HLG and PQ files carry BT.2020 primaries and matrix with their own transfer on the track.
    @Test(arguments: [
        (VideoJob.ColorMode.hlg, kCVImageBufferTransferFunction_ITU_R_2100_HLG as String),
        (.pq, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String),
        (.sdrRec709, kCVImageBufferTransferFunction_ITU_R_709_2 as String),
    ])
    func colorModeTrackTagsI4(color: VideoJob.ColorMode, transfer: String) async throws {
        let url = scratchURL("\(color.rawValue).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await VideoExporter.export(VideoJob(scene: .json(layeredScene()), output: url, width: 64, height: 64,
                                                    range: .seconds(start: 0, end: 0.2), codec: .hevc10, color: color))
        let tags = try await trackTags(url)
        let hdr = color != .sdrRec709
        #expect(tags.primaries == (hdr ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2) as String)
        #expect(tags.matrix == (hdr ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2) as String)
        #expect(tags.transfer == transfer)
    }

    /// An alpha codec keeps the scene's partial coverage instead of compositing it over the background.
    @Test(arguments: [VideoJob.Codec.prores4444, .hevcAlpha])
    func alphaCodecKeepsAlpha(codec: VideoJob.Codec) async throws {
        let url = scratchURL("alpha.mov")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await VideoExporter.export(VideoJob(scene: .json(translucentScene()), output: url, width: 64, height: 64,
                                                    range: .seconds(start: 0, end: 0.1), codec: codec, alpha: true, supersample: 2))
        let frame = try #require(try await readVideo(url, decode: true).first)
        let center = frame.alpha[32 * 64 + 32]
        #expect((100...156).contains(center), "alpha \(center)")
    }
}
