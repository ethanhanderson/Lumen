import AVFoundation
import CoreMedia
import Foundation

/// A silent AAC stereo track, 44.1 kHz and 128 kb/s, as YouTube Live asks. See I10.
enum SilentAudio {
    static let sampleRate = 44_100
    /// PCM frames per appended buffer.
    static let chunk = 1024

    static var outputSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Double(sampleRate), AVNumberOfChannelsKey: 2,
         AVEncoderBitRateKey: 128_000]
    }

    /// The PCM frames of a track `seconds` long.
    static func sampleCount(seconds: Double) -> Int { Int((seconds * Double(sampleRate)).rounded()) }

    /// Adds the audio input. Call before the writer starts.
    static func receiver(writer: AVAssetWriter) throws -> sending AVAssetWriterInput.SampleBufferReceiver {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
        guard writer.canApply(outputSettings: outputSettings, forMediaType: .audio), writer.canAdd(input) else {
            throw ExportError.encode("this Mac cannot encode AAC stereo at 128 kb/s")
        }
        return writer.inputReceiver(for: input)
    }

    /// Appends `samples` frames of 16-bit stereo silence, then finishes the input.
    static func feed(_ receiver: AVAssetWriterInput.SampleBufferReceiver, samples total: Int) async throws {
        let format = try pcmFormat()
        var written = 0
        while written < total {
            try Task.checkCancellation()
            let count = min(chunk, total - written)
            let silence = CMReadOnlyDataBlockBuffer(Data(count: count * 4))
            let buffer = CMReadySampleBuffer(audioDataBuffer: silence, formatDescription: format, sampleCount: count,
                                             presentationTimeStamp: CMTime(value: CMTimeValue(written), timescale: CMTimeScale(sampleRate)))
            try await receiver.append(CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(buffer))
            written += count
        }
        receiver.finish()
    }

    private static func pcmFormat() throws -> CMAudioFormatDescription {
        let description = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        do { return try CMAudioFormatDescription(audioStreamBasicDescription: description) }
        catch { throw ExportError.encode("cannot describe the silent audio: \(error)") }
    }
}
