import simd

/// Linear pixels from an `rgba16Float` target. Row 0 is the top of the image.
public struct FrameReadback: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [SIMD4<Float>]

    public init(width: Int, height: Int, pixels: [SIMD4<Float>]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}
