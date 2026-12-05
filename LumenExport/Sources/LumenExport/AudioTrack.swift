import AVFoundation
import CoreMedia
import Foundation

/// The audio track of an audio video: the source file, trimmed, re-encoded as AAC stereo 48 kHz at 192 kb/s,
/// starting at time 0. See I12.
enum AudioTrack {
    static let sampleRate = 48_000
    static let bitRate = 192_000

    static var outputSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Double(sampleRate), AVNumberOfChannelsKey: 2,
         AVEncoderBitRateKey: bitRate]
    }

    /// Adds the audio input. Call before the writer starts.
    /// - Throws: `ExportError.encode` if the writer cannot encode this track.
    static func receiver(writer: AVAssetWriter) throws -> sending AVAssetWriterInput.SampleBufferReceiver {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        guard writer.canApply(outputSettings: outputSettings, forMediaType: .audio), writer.canAdd(input) else {
            throw ExportError.encode("this Mac cannot encode AAC stereo at \(bitRate / 1000) kb/s")
        }
        return writer.inputReceiver(for: input)
    }

    /// What the reader hands over: 16-bit interleaved stereo PCM at 48 kHz (the reader converts rate and channels).
    private static var readerSettings: [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        return [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(sampleRate), AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false]
    }

    /// Reads `seconds` of `spec` (from `spec.start`), converts it to 48 kHz stereo PCM, stamps the samples from time 0
    /// by a running sample count, appends them, then finishes the input.
    /// - Ensures: the appended samples are consecutive from 0 and last at most `seconds`.
    /// - Throws: `ExportError.encode` if the file cannot be read; `CancellationError` when the task is cancelled.
    static func feed(_ receiver: AVAssetWriterInput.SampleBufferReceiver, spec: AudioTrackSpec, seconds: Double) async throws {
        let asset = AVURLAsset(url: spec.url)
        guard let track = try await asEncodeError({ try await asset.loadTracks(withMediaType: .audio).first }) else {
            throw ExportError.encode("the audio file \(spec.url.lastPathComponent) has no audio track")
        }
        let reader = try asEncodeError { try AVAssetReader(asset: asset) }
        let scale = CMTimeScale(sampleRate)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: spec.start, preferredTimescale: scale),
                                       duration: CMTime(seconds: seconds, preferredTimescale: scale))
        let provider = reader.outputProvider(for: AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings))
        try asEncodeError { try reader.start() }
        let format = try pcmFormat()
        let limit = Int((seconds * Double(sampleRate)).rounded())
        var written = 0
        do {
            while written < limit, let ready = try await asEncodeError({ try await provider.next() }) {
                try Task.checkCancellation()
                let (bytes, count) = ready.withUnsafeSampleBuffer { buffer -> (Data, Int) in
                    (blockData(buffer), CMSampleBufferGetNumSamples(buffer))
                }
                let take = min(count, limit - written)
                guard take > 0 else { continue }
                let data = CMReadOnlyDataBlockBuffer(bytes.prefix(take * 4))
                let copy = CMReadySampleBuffer(audioDataBuffer: data, formatDescription: format, sampleCount: take,
                                               presentationTimeStamp: CMTime(value: CMTimeValue(written), timescale: scale))
                try await asEncodeError { try await receiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(copy)) }
                written += take
            }
        } catch {
            reader.cancelReading()
            throw error
        }
        receiver.finish()
    }

    private static func blockData(_ buffer: CMSampleBuffer) -> Data {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return Data() }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        return status == kCMBlockBufferNoErr ? data : Data()
    }

    private static func pcmFormat() throws -> CMAudioFormatDescription {
        let description = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        do { return try CMAudioFormatDescription(audioStreamBasicDescription: description) }
        catch { throw ExportError.encode("cannot describe the audio: \(error)") }
    }
}
