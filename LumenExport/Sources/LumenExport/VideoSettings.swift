import AVFoundation
import CoreVideo
import Foundation
import Metal
import LumenEngine
import VideoToolbox

/// Codec, pixel format and color tags for one video export. The tags always name the transfer curve and the gamut
/// the output transform applied (I4).
struct VideoSettings: Sendable {
    let job: VideoJob

    /// H.264 and HEVC with alpha read 8-bit BGRA; ProRes and HEVC 10-bit read 16-bit RGBA and quantise it themselves.
    var usesEightBit: Bool { job.codec == .h264 || job.codec == .hevcAlpha }
    var pixelFormat: OSType { usesEightBit ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_64RGBALE }
    var metalFormat: MTLPixelFormat { usesEightBit ? .bgra8Unorm : .rgba16Unorm }
    var fileType: AVFileType { job.container == .mp4 ? .mp4 : .mov }

    var pixelBufferAttributes: CVPixelBufferCreationAttributes {
        CVPixelBufferCreationAttributes(pixelFormatType: CVPixelFormatType(rawValue: pixelFormat),
                                        size: CVImageSize(width: job.width, height: job.height),
                                        compatibility: [.metalTexture])
    }

    /// The track tags (AVFoundation names) and the pixel-buffer tags (Core Video names) of one color mode.
    struct Tags {
        var primaries: String
        var transfer: String
        var matrix: String
        var bufferPrimaries: CFString
        var bufferTransfer: CFString
        var bufferMatrix: CFString
    }

    var tags: Tags {
        switch job.color {
        case .sdrP3:
            Tags(primaries: AVVideoColorPrimaries_P3_D65, transfer: AVVideoTransferFunction_ITU_R_709_2,
                 matrix: AVVideoYCbCrMatrix_ITU_R_709_2, bufferPrimaries: kCVImageBufferColorPrimaries_P3_D65,
                 bufferTransfer: kCVImageBufferTransferFunction_ITU_R_709_2, bufferMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        case .sdrRec709:
            Tags(primaries: AVVideoColorPrimaries_ITU_R_709_2, transfer: AVVideoTransferFunction_ITU_R_709_2,
                 matrix: AVVideoYCbCrMatrix_ITU_R_709_2, bufferPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
                 bufferTransfer: kCVImageBufferTransferFunction_ITU_R_709_2, bufferMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        case .hlg:
            Tags(primaries: AVVideoColorPrimaries_ITU_R_2020, transfer: AVVideoTransferFunction_ITU_R_2100_HLG,
                 matrix: AVVideoYCbCrMatrix_ITU_R_2020, bufferPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                 bufferTransfer: kCVImageBufferTransferFunction_ITU_R_2100_HLG, bufferMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020)
        case .pq:
            Tags(primaries: AVVideoColorPrimaries_ITU_R_2020, transfer: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                 matrix: AVVideoYCbCrMatrix_ITU_R_2020, bufferPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                 bufferTransfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, bufferMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020)
        }
    }

    var outputSettings: [String: Any] {
        let tags = tags
        var settings: [String: Any] = [
            AVVideoCodecKey: job.codec.avCodec,
            AVVideoWidthKey: job.width,
            AVVideoHeightKey: job.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: tags.primaries,
                AVVideoTransferFunctionKey: tags.transfer,
                AVVideoYCbCrMatrixKey: tags.matrix,
            ],
            AVVideoPixelAspectRatioKey: [
                AVVideoPixelAspectRatioHorizontalSpacingKey: 1,
                AVVideoPixelAspectRatioVerticalSpacingKey: 1,
            ],
        ]
        let compression = profileProperties.merging(rateProperties) { _, rate in rate }
        if !compression.isEmpty { settings[AVVideoCompressionPropertiesKey] = compression }
        return settings
    }

    /// Profile and entropy settings of the codec. ProRes takes none.
    private var profileProperties: [String: Any] {
        switch job.codec {
        case .hevc10:
            [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String]
        case .h264:
            [AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC]
        case .hevcAlpha:
            [kVTCompressionPropertyKey_TargetQualityForAlpha as String: 0.9]
        default:
            [:]
        }
    }

    /// Bit rate and keyframe interval of H.264 and HEVC. ProRes takes none.
    private var rateProperties: [String: Any] {
        guard [.hevc10, .hevcAlpha, .h264].contains(job.codec) else { return [:] }
        // Default: 12 Mb/s (HEVC) or 20 Mb/s (H.264) at 1080p30, scaled by pixel rate.
        let pixelRate = Double(job.width * job.height) * job.fps / (1920.0 * 1080.0 * 30.0)
        let base = job.codec == .h264 ? 20_000_000.0 : 12_000_000.0
        let bitrate = job.bitrate ?? Int(base * pixelRate)
        var properties: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: job.fps,
            AVVideoMaxKeyFrameIntervalKey: job.keyframeInterval ?? Int((job.fps * 2).rounded()),
        ]
        if job.constantBitRate {
            // CBR replaces the average rate and the peak limit. With B-frames the CBR encoder puts keyframes only on
            // group starts (57, not 60, at 30 fps), so reordering is off to keep the keyframe interval exact.
            properties[kVTCompressionPropertyKey_ConstantBitRate as String] = bitrate
            properties[AVVideoAllowFrameReorderingKey] = false
        } else {
            properties[AVVideoAverageBitRateKey] = bitrate
            if job.codec == .h264 {
                // Cap peaks at the average over 1 s.
                properties[kVTCompressionPropertyKey_DataRateLimits as String] = [bitrate / 8, 1]
            }
        }
        return properties
    }

    /// The scene asks for ACES and the job follows the scene. SDR only: HDR keeps the curve baked into the frame.
    func sceneACES(_ scene: LoadedScene) -> Bool {
        scene.acesToneMap && job.toneMap == .clamp && !job.isHDR
    }

    /// - Ensures: the transfer and gamut match `tags` (I4); with `sceneACES` the transform applies ACES after the
    ///   supersample resolve; HDR keeps scene values (`.none`).
    func encoding(background: SIMD4<Float>, sceneACES: Bool) -> OutputEncoding {
        let transfer: OutputEncoding.Transfer
        let gamut: OutputEncoding.Gamut
        switch job.color {
        case .sdrP3: (transfer, gamut) = (.bt709, .displayP3)
        case .sdrRec709: (transfer, gamut) = (.bt709, .rec709)
        case .hlg: (transfer, gamut) = (.hlg, .rec2020)
        case .pq: (transfer, gamut) = (.pq, .rec2020)
        }
        let toneMap: OutputEncoding.ToneMap = job.isHDR ? .none : (sceneACES ? .aces : job.toneMap)
        return OutputEncoding(transfer: transfer, gamut: gamut, toneMap: toneMap,
                              alpha: job.alpha ? .straight : .opaque(red: background.x, green: background.y, blue: background.z),
                              ditherBits: usesEightBit ? 8 : 10)
    }

    /// The same tags on every pixel buffer, so a player that reads the buffer's attachments agrees with the track.
    func tag(_ buffer: CVReadOnlyPixelBuffer) {
        let tags = tags
        buffer.withUnsafeBuffer { pixelBuffer in
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, tags.bufferPrimaries, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, tags.bufferTransfer, .shouldPropagate)
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, tags.bufferMatrix, .shouldPropagate)
        }
    }
}
