import Foundation
import Metal

/// The GPU buffers of the `.svg` Glass shapes (I-VEC-LIVE), shared by every renderer on one device
/// (`MetalContext.vectorShapes`). A `VectorShapeBuffers` is never written after it is made, so two renderers read it at once.
/// Keyed by SVG content hash, so copies of one shape in several scene folders share one set of buffers. In memory only.
final class VectorBufferCache: @unchecked Sendable { // I-VEC-LIVE: MTLBuffer is not Sendable; every field is behind `lock`, the buffers never change after init.
    private let lock = NSLock()
    private var shapes: [String: VectorShapeBuffers] = [:]
    private var order: [String] = []
    private var placeholderShape: VectorShapeBuffers?
    private let limit = 64

    /// - Ensures: the buffers of `geometry`, made once per content hash and device.
    /// - Throws: `VectorError.gpu` if a buffer cannot be made.
    func buffers(for geometry: MediaByteCache.VectorGeometry, device: MTLDevice) throws -> VectorShapeBuffers {
        lock.lock()
        if let hit = shapes[geometry.contentHash] {
            order.removeAll { $0 == geometry.contentHash }
            order.append(geometry.contentHash)
            lock.unlock()
            return hit
        }
        lock.unlock()
        let made = try VectorShapeBuffers(outline: geometry.outline, grid: geometry.grid, device: device)
        lock.lock()
        defer { lock.unlock() }
        if let first = shapes[geometry.contentHash] { return first }
        shapes[geometry.contentHash] = made
        order.append(geometry.contentHash)
        while order.count > limit, let oldest = order.first, oldest != geometry.contentHash {
            order.removeFirst()
            shapes.removeValue(forKey: oldest)
        }
        return made
    }

    /// The shape that draws no glass (`VectorShapeBuffers.placeholder`): bound while a shape loads or when it did not load.
    func placeholder(device: MTLDevice) throws -> VectorShapeBuffers {
        lock.lock()
        if let placeholderShape { lock.unlock(); return placeholderShape }
        lock.unlock()
        let made = try VectorShapeBuffers.placeholder(device: device)
        lock.lock()
        defer { lock.unlock() }
        if let first = placeholderShape { return first }
        placeholderShape = made
        return made
    }
}
