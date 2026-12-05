import Foundation

/// The one rule for the decode size of a photo (I-REN-8). `PassExecutor` and every preload use it, so a
/// preload fills the cache entry that the render reads. Before this rule a host preload used edge 0 and
/// the render used the canvas edge: the photo was decoded twice, under two keys.
enum MediaDecodeSize {
    /// Longest edge, in pixels, to decode a photo at.
    /// - Requires: `requested >= 0 && canvasLongEdge >= 0`.
    /// - Ensures: `requested` when it is above 0; else 1.1 × `canvasLongEdge`, rounded up to a
    ///   multiple of 256; 0 (the file's own size) when both are 0.
    static func maxEdge(requested: Int, canvasLongEdge: Int) -> Int {
        precondition(requested >= 0 && canvasLongEdge >= 0, "a decode size is not negative")
        if requested > 0 { return requested }
        return ((canvasLongEdge * 11 / 10 + 255) / 256) * 256
    }
}
