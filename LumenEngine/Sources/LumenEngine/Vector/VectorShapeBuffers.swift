import CoreGraphics
import Foundation
import Metal

/// `OutlineInfo` in `Shaders/Core/VectorOutline.h` (32 bytes).
struct OutlineInfo: Equatable {
    var cellsPerSide: UInt32 = 0
    var segmentCount: UInt32 = 0
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    /// The outline's bounds in field space: min x, min y, max x, max y (`VectorOutline.bounds`).
    var bounds: SIMD4<Float> = .zero
}

/// A vector shape ready for the GPU: the outline and its grid in two shared buffers (the cells, and the segments of each
/// cell stored with it, so a lookup reads them without an index), bound to the Glass pass in the order `outlineDistance`
/// takes them. Built once per SVG content and kept in memory (no disk cache: building
/// is cheap and the source is the SVG itself, I-VEC-LIVE).
final class VectorShapeBuffers: @unchecked Sendable { // I-VEC-LIVE: MTLBuffer is not Sendable; the buffers never change after init.
    let info: OutlineInfo
    let cells: MTLBuffer
    /// For each cell in turn, its segments: `outline.segments[grid.indices[k]]` for k in `grid.indices`' order.
    let cellSegments: MTLBuffer
    /// Shape bounds in field space, for march boxes (as `SDFField.contentBounds`).
    let contentBounds: CGRect

    /// - Requires: `grid` was built from `outline`.
    /// - Ensures: the buffers hold `grid.cells` and `outline.segments[grid.indices[k]]` for each k byte for byte; `info` names the grid size, the segment count and `outline.bounds`.
    /// - Throws: `VectorError.gpu` if a buffer cannot be made.
    convenience init(outline: VectorOutline, grid: OutlineGrid, device: MTLDevice) throws {
        try self.init(segments: outline.segments, cells: grid.cells, indices: grid.indices,
                      cellsPerSide: grid.cellsPerSide, bounds: outline.bounds, device: device)
    }

    private init(segments segmentValues: [SIMD4<Float>], cells cellValues: [OutlineGrid.Cell], indices indexValues: [UInt32],
                 cellsPerSide: Int, bounds: SIMD4<Float>, device: MTLDevice) throws {
        func upload<T>(_ values: [T], _ label: String) throws -> MTLBuffer {
            let length = max(values.count * MemoryLayout<T>.stride, 16)
            guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
                throw VectorError.gpu("outline buffer \(label) (\(length) bytes)")
            }
            values.withUnsafeBytes { raw in
                if let base = raw.baseAddress { buffer.contents().copyMemory(from: base, byteCount: raw.count) }
            }
            buffer.label = "LumenEngine.Outline.\(label)"
            return buffer
        }
        info = OutlineInfo(cellsPerSide: UInt32(cellsPerSide), segmentCount: UInt32(segmentValues.count),
                           pad0: 0, pad1: 0, bounds: bounds)
        cells = try upload(cellValues, "cells")
        cellSegments = try upload(indexValues.map { segmentValues[Int($0)] }, "cellSegments")
        contentBounds = CGRect(x: CGFloat(bounds.x), y: CGFloat(bounds.y),
                               width: CGFloat(bounds.z - bounds.x), height: CGFloat(bounds.w - bounds.y))
    }

    /// A shape that is nowhere: one cell with one segment far outside the unit square, so every point of the unit
    /// square measures a large positive distance (no glass). Glass binds it while the real shape loads or when it
    /// did not load, so one pipeline variant serves every state.
    /// - Throws: `VectorError.gpu` if a buffer cannot be made.
    static func placeholder(device: MTLDevice) throws -> VectorShapeBuffers {
        let far = SIMD4<Float>(8, 8, 8, 9)
        // The cell has a segment in its list and a lower bound of 0, so it is always measured exactly.
        return try VectorShapeBuffers(segments: [far], cells: [OutlineGrid.Cell(offset: 0, count: 1, lowerBound: 0, inside: 0)],
                                      indices: [0], cellsPerSide: 1, bounds: far, device: device)
    }

    /// Parses `svgData`, builds the outline and grid, and uploads them.
    /// - Throws: the parser's `VectorError`, `VectorOutlineError` (as `VectorError.empty`), or `VectorError.gpu`.
    static func make(svgData: Data, device: MTLDevice) throws -> VectorShapeBuffers {
        let shape = try SVGParser.parse(data: svgData)
        let outline: VectorOutline
        do { outline = try VectorOutline.make(shape) } catch { throw VectorError.empty(error.description) }
        return try VectorShapeBuffers(outline: outline, grid: OutlineGrid.build(outline), device: device)
    }
}
