#include "VectorOutline.h"

/// Test probe: the GPU distance and normal at each point (VectorOutlineTests compares them with the CPU reference).
/// out[i] = (distance, normal.x, normal.y, 0) for points[i], measured with `exactBand`.
kernel void kernelOutlineProbe(device const float2* points [[buffer(0)]],
                               device float4* out [[buffer(1)]],
                               constant OutlineInfo& info [[buffer(2)]],
                               device const GridCell* cells [[buffer(3)]],
                               device const float4* cellSegments [[buffer(4)]],
                               constant uint& count [[buffer(5)]],
                               constant float2& exactBand [[buffer(6)]],
                               uint id [[thread_position_in_grid]]) {
    if (id >= count) { return; }
    OutlineHit hit = outlineDistance(points[id], info, cells, cellSegments, exactBand);
    out[id] = float4(hit.distance, hit.normal, 0.0);
}
