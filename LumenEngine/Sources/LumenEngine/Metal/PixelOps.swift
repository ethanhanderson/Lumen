import Accelerate
import Foundation

/// Per-pixel passes over RGBA8 buffers (photos, text rasters, masks), done by vImage.
///
/// These run on canvas-size buffers (about 4.6 million pixels at 2862x1610). A Swift loop over that
/// many pixels is fast when optimized, but in a Debug build (the app run from Xcode) every step pays
/// for generic range and subscript calls, and one text raster took seconds. vImage is compiled and
/// vectorized, so it is fast in every build.
enum PixelOps {
    /// Set every alpha byte to 255, in place (an opaque image drawn with `noneSkipLast` leaves it undefined).
    static func fillAlpha(_ bytes: inout [UInt8]) {
        withWholeBuffer(&bytes) { buffer in
            // In RGBA memory order alpha is channel 3, mask 0x1.
            _ = vImageOverwriteChannelsWithScalar_ARGB8888(255, buffer, buffer, 0x1, vImage_Flags(kvImageNoFlags))
        }
    }

    /// The bytes as one row of RGBA8 pixels.
    private static func withWholeBuffer(_ bytes: inout [UInt8], _ body: (UnsafePointer<vImage_Buffer>) -> Void) {
        let pixels = bytes.count / 4
        guard pixels > 0 else { return }
        bytes.withUnsafeMutableBytes { raw in
            var buffer = vImage_Buffer(
                data: raw.baseAddress,
                height: 1,
                width: vImagePixelCount(pixels),
                rowBytes: pixels * 4
            )
            withUnsafePointer(to: &buffer) { body($0) }
        }
    }
}
