// Live vector shapes (I-VEC-LIVE): exact signed distance to a VectorOutline through its OutlineGrid.
// Swift mirrors: OutlineInfo (VectorShapeBuffers.swift), OutlineGrid, VectorOutline. Included by Shaders.metal and
// VectorOutline.metal; every function is static inline so each compile unit has its own copy.
#pragma once
#include <metal_stdlib>
using namespace metal;

struct OutlineInfo {
    uint cellsPerSide;
    uint segmentCount;
    uint pad0;
    uint pad1;
    float4 bounds;   // min x, min y, max x, max y of the outline (field space)
};

/// One cell of the grid (16 bytes; `OutlineGrid.Cell` in Swift).
struct GridCell {
    uint offset;        // start of the cell's segments in `cellSegments`
    uint count;         // number of segments of the cell
    float lowerBound;   // a lower bound of the distance from any point of the cell to the outline; > 0: one sign in the cell
    uint inside;        // 1 if the cell centre is inside the outline
};

/// Signed distance in field units (outside > 0) and the unit outward normal of the closest segment (the gradient of
/// the distance; at a vertex, the direction from the closest point to `uv`).
struct OutlineHit {
    float distance;
    float2 normal;
};

/// `exactBand`: (outside, inside), both >= 0: how far from the outline, on each side, the caller needs the exact value.
/// Requires: `cells` and `cellSegments` come from one VectorShapeBuffers (the segments of a cell are stored with it, one
/// load per segment). Ensures, for any uv: let d be the signed distance to the outline. Inside the unit square, if d >= 0
/// and d <= exactBand.x, or d < 0 and -d <= exactBand.y, the result equals OutlineGrid.signedDistance(_:in:) on the CPU up
/// to float rounding, normal included. Otherwise it may be the lowerBound of the cell of uv with the sign of d: then
/// |distance| <= |d| (a safe step for sphere tracing) and `normal` is (0, 1), not the gradient. A caller that reads the
/// normal, or a distance beyond its band, passes a band that covers what it reads. Outside the unit square, the distance
/// to `info.bounds` (a positive lower bound of the true distance) with the normal pointing away from the box.
static inline OutlineHit outlineDistance(float2 uv, constant OutlineInfo& info, device const GridCell* cells,
                                         device const float4* cellSegments, float2 exactBand) {
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
        // Outside the unit square: the distance to the bounds box, pointing away from it.
        float2 r = uv - clamp(uv, info.bounds.xy, info.bounds.zw);
        float d = length(r);
        return OutlineHit{d, d > 0.0 ? r / d : float2(0.0, 1.0)};
    }
    float nf = float(info.cellsPerSide);
    int last = int(info.cellsPerSide) - 1;
    int cx = clamp(int(floor(uv.x * nf)), 0, last);
    int cy = clamp(int(floor(uv.y * nf)), 0, last);
    GridCell cell = cells[uint(cy) * info.cellsPerSide + uint(cx)];
    bool inside = cell.inside != 0;
    if (cell.lowerBound > (inside ? exactBand.y : exactBand.x)) {
        // No segment touches the cell, so every point of it has the sign of the centre.
        return OutlineHit{inside ? -cell.lowerBound : cell.lowerBound, float2(0.0, 1.0)};
    }
    float2 centre = float2((float(cx) + 0.5) / nf, (float(cy) + 0.5) / nf);
    // A cell with a lower bound above 0 has no segment in its box, so none crosses the line from its centre to uv:
    // only a touched cell needs the parity test.
    bool touched = cell.lowerBound <= 0.0;
    float2 cp = uv - centre;
    float best2 = 3.4e38;
    float2 bestClosest = uv;
    float4 bestSegment = float4(0.0);
    for (uint k = cell.offset; k < cell.offset + cell.count; k++) {
        float4 s = cellSegments[k];
        float2 a = s.xy, b = s.zw;
        float2 ba = b - a;
        float t = clamp(dot(uv - a, ba) / max(dot(ba, ba), 1.0e-30), 0.0, 1.0);
        float2 q = a + t * ba;
        float2 e = uv - q;
        float d2 = dot(e, e);
        if (d2 < best2) { best2 = d2; bestClosest = q; bestSegment = s; }
        if (touched) {
            // Parity of the segments that properly cross the line from the cell centre to uv (half-open, as the CPU).
            bool s1 = (cp.x * (a.y - centre.y) - cp.y * (a.x - centre.x)) > 0.0;
            bool s2 = (cp.x * (b.y - centre.y) - cp.y * (b.x - centre.x)) > 0.0;
            if (s1 != s2) {
                bool s3 = (ba.x * (centre.y - a.y) - ba.y * (centre.x - a.x)) > 0.0;
                bool s4 = (ba.x * (uv.y - a.y) - ba.y * (uv.x - a.x)) > 0.0;
                if (s3 != s4) { inside = !inside; }
            }
        }
    }
    float best = sqrt(best2);
    float2 r = uv - bestClosest;
    float2 n;
    if (best < 1.0e-7) {
        float2 ba = bestSegment.zw - bestSegment.xy;
        n = normalize(float2(-ba.y, ba.x));
    } else {
        n = (r / best) * (inside ? -1.0 : 1.0);
    }
    return OutlineHit{inside ? -best : best, n};
}
