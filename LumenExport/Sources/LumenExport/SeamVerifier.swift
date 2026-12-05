import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// What a finished loop file looks like when it is decoded again.
public struct SeamReport: Sendable {
    public struct Container: Sendable {
        public var videoTracks: Int
        public var frames: Int
        public var duration: Double
        public var presentationTimesExact: Bool
        public var codec: String
        public var width: Int
        public var height: Int
        public var colorPrimaries: String?
        public var transferFunction: String?
        public var yCbCrMatrix: String?
    }

    public var container: Container
    /// Mean absolute difference between the last frame and the first, on a 0…1 scale of the 8× downsampled picture.
    public var seam: Double
    /// Median and 95th percentile of the same measure between neighbouring frames away from the seam.
    public var medianStep: Double
    public var p95Step: Double
    /// Frame N-2 to frame 0 and frame N-1 to frame 1, against the typical step over two frames: catches a speed jump.
    public var seamTwoFrame: Double
    public var medianTwoFrame: Double
    public var p95TwoFrame: Double
    public var problems: [String]
    public var passed: Bool { problems.isEmpty }
}

public enum SeamVerifier {
    /// Check a loop export: the container (frame count, exact times, tags) and the seam between the last frame and
    /// the first. Decodes `window` frames at each end of the file, so it stays fast on long loops.
    /// - Requires: `expectedFrames >= 8`; `fps` valid for `FrameClock`.
    /// - Ensures: `problems` is empty only if there is one video track, `expectedFrames` frames with exact times (I1),
    ///   the expected size, and a seam step within the normal range of steps. Does not change the file.
    /// - Throws: `ExportError.encode` if the file has no video track or too few frames.
    public static func verify(_ url: URL, expectedFrames: Int, fps: Double, width: Int, height: Int,
                              window: Int = 45) async throws -> SeamReport {
        let clock = try FrameClock(fps: fps)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw ExportError.encode("the file has no video track") }
        let descriptions = try await track.load(.formatDescriptions)
        let duration = try await asset.load(.duration)

        // Container: every sample's presentation time, straight from the sample table (no decoding).
        var count = 0
        var exact = true
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else {
            throw ExportError.encode("the video track has no samples")
        }
        repeat {
            if cursor.presentationTimeStamp != clock.time(of: count) { exact = false }
            count += 1
        } while cursor.stepInDecodeOrder(byCount: 1) == 1

        let description = descriptions.first
        let codec = description.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
        let dimensions = description.map { CMVideoFormatDescriptionGetDimensions($0) } ?? CMVideoDimensions(width: 0, height: 0)
        func tag(_ key: CFString) -> String? { description.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String } }
        let container = SeamReport.Container(
            videoTracks: tracks.count, frames: count, duration: duration.seconds, presentationTimesExact: exact, codec: codec,
            width: Int(dimensions.width), height: Int(dimensions.height),
            colorPrimaries: tag(kCMFormatDescriptionExtension_ColorPrimaries), transferFunction: tag(kCMFormatDescriptionExtension_TransferFunction),
            yCbCrMatrix: tag(kCMFormatDescriptionExtension_YCbCrMatrix))

        var problems: [String] = []
        if tracks.count != 1 { problems.append("\(tracks.count) video tracks, expected 1") }
        if count != expectedFrames { problems.append("\(count) frames, expected \(expectedFrames)") }
        if !exact { problems.append("presentation times are not exact multiples of the frame duration") }
        if duration != clock.time(of: expectedFrames) {
            problems.append("duration \(duration.seconds) s, expected \(clock.time(of: expectedFrames).seconds) s")
        }
        if Int(dimensions.width) != width || Int(dimensions.height) != height {
            problems.append("size \(dimensions.width)×\(dimensions.height), expected \(width)×\(height)")
        }

        // Seam: decode the first and the last `window` frames as small luma pictures.
        guard count >= 8 else { throw ExportError.encode("a loop of \(count) frames is too short to check the seam") }
        let span = min(window, count / 2)
        let head = try await thumbnails(asset: asset, track: track, clock: clock, frames: 0..<span)
        let tail = try await thumbnails(asset: asset, track: track, clock: clock, frames: (count - span)..<count)
        guard head.count == span, tail.count == span else { throw ExportError.encode("could not decode the frames at the ends of the file") }

        func difference(_ a: [Float], _ b: [Float]) -> Double {
            var total: Float = 0
            for index in a.indices { total += abs(a[index] - b[index]) }
            return Double(total / Float(a.count))
        }
        var steps: [Double] = []
        var twoFrame: [Double] = []
        for pictures in [head, tail] {
            for index in 1..<pictures.count { steps.append(difference(pictures[index - 1], pictures[index])) }
            for index in 2..<pictures.count { twoFrame.append(difference(pictures[index - 2], pictures[index])) }
        }
        let seam = difference(tail[span - 1], head[0])
        let seamTwo = (difference(tail[span - 2], head[0]) + difference(tail[span - 1], head[1])) / 2
        let medianStep = percentile(steps, 0.5), p95Step = percentile(steps, 0.95), medianTwo = percentile(twoFrame, 0.5), p95Two = percentile(twoFrame, 0.95)

        if seam > max(1.5 * medianStep, p95Step) + 1e-4 {
            problems.append(String(format: "the seam (%.5f) is larger than a normal step (median %.5f, p95 %.5f): a jump at the loop point", seam, medianStep, p95Step))
        }
        if medianStep > 5e-4, seam < 0.4 * medianStep {
            problems.append(String(format: "the seam (%.5f) is far smaller than a normal step (%.5f): a repeated frame at the loop point", seam, medianStep))
        }
        // Against the 95th percentile, like the one-frame step: the ends of a loop can sit inside a crossfade.
        if seamTwo > max(1.5 * medianTwo, p95Two) + 1e-4 {
            problems.append(String(format: "the two-frame step over the seam (%.5f) is larger than normal (median %.5f, p95 %.5f): a speed jump", seamTwo, medianTwo, p95Two))
        }
        return SeamReport(container: container, seam: seam, medianStep: medianStep, p95Step: p95Step, seamTwoFrame: seamTwo,
                          medianTwoFrame: medianTwo, p95TwoFrame: p95Two, problems: problems)
    }

    /// Decode a range of frames to 8× downsampled luma (0…1).
    private static func thumbnails(asset: AVAsset, track: AVAssetTrack, clock: FrameClock, frames: Range<Int>) async throws -> [[Float]] {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: clock.time(of: frames.lowerBound), duration: clock.time(of: frames.count))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        let provider = reader.outputProvider(for: output)
        do { try reader.start() } catch { throw ExportError.encode(error.localizedDescription) }
        let first = clock.time(of: frames.lowerBound)
        var pictures: [[Float]] = []
        while let ready = try await provider.next() {
            let picture: [Float]? = ready.withUnsafeSampleBuffer { sample in
                guard let buffer = CMSampleBufferGetImageBuffer(sample),
                      CMSampleBufferGetPresentationTimeStamp(sample) >= first else { return nil }
                return luma(buffer)
            }
            if let picture { pictures.append(picture) }
            if pictures.count == frames.count { break }
        }
        reader.cancelReading()
        return pictures
    }

    private static func luma(_ buffer: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let block = 8
        let columns = width / block, rows = height / block
        var picture = [Float](repeating: 0, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                var sum = 0
                for y in 0..<block {
                    let line = base + (row * block + y) * rowBytes + column * block * 4
                    for x in 0..<block { sum += Int(line[x * 4 + 1]) } // green: close enough to luma for a difference measure
                }
                picture[row * columns + column] = Float(sum) / Float(block * block * 255)
            }
        }
        return picture
    }

    private static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction))]
    }

    private static func fourCC(_ value: FourCharCode) -> String {
        String(bytes: [UInt8((value >> 24) & 255), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)], encoding: .ascii) ?? "?"
    }
}
