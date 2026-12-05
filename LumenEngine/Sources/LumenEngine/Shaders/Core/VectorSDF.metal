#include <metal_stdlib>
using namespace metal;

// Vector → signed distance field. See I-SCN-3.
// Segments are in field UV (0…1, y down). Distance is in field widths, negative inside.
// Output: .r distance, .g/.b unit gradient (points away from the shape), .a = 1.

struct VectorSDFParams {
    uint segmentCount;
    uint width;
    uint height;
    float maxDistance;
};

kernel void vectorsdf_distance(device const float4* segments [[buffer(0)]],
                               constant VectorSDFParams& p   [[buffer(1)]],
                               texture2d<float, access::write> out [[texture(0)]],
                               uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) {
        return;
    }
    // Texel centers, as in the shaders.com .bin fields.
    const float2 q = (float2(gid) + 0.5) / float2(p.width, p.height);
    float best = INFINITY;
    float2 closest = q;
    int winding = 0;
    for (uint i = 0; i < p.segmentCount; ++i) {
        const float4 s = segments[i];
        const float2 a = s.xy;
        const float2 b = s.zw;
        const float2 ab = b - a;
        const float len2 = dot(ab, ab);
        const float t = len2 > 0.0 ? clamp(dot(q - a, ab) / len2, 0.0, 1.0) : 0.0;
        const float2 c = a + t * ab;
        const float2 dq = q - c;
        const float d2 = dot(dq, dq);
        if (d2 < best) {
            best = d2;
            closest = c;
        }
        // Nonzero winding (Sunday's crossing test). The sign of the cross product tells the side.
        const float side = ab.x * (q.y - a.y) - ab.y * (q.x - a.x);
        if (a.y <= q.y) {
            if (b.y > q.y && side > 0.0) { winding += 1; }
        } else {
            if (b.y <= q.y && side < 0.0) { winding -= 1; }
        }
    }
    const float distance = sqrt(best);
    const bool inside = winding != 0;
    const float sgn = inside ? -1.0 : 1.0;
    float2 gradient = distance > 1e-7 ? (q - closest) / distance * sgn : float2(0.0);
    const float clamped = clamp(distance * sgn, -p.maxDistance, p.maxDistance);
    out.write(float4(clamped, gradient.x, gradient.y, 1.0), gid);
}

// Copy channel 0 of any float texture into an r32Float texture (readback for tests and .bin export).
kernel void vectorsdf_channel0(texture2d<float, access::read> source [[texture(0)]],
                               texture2d<float, access::write> destination [[texture(1)]],
                               uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= source.get_width() || gid.y >= source.get_height()) {
        return;
    }
    destination.write(float4(source.read(gid).r, 0.0, 0.0, 1.0), gid);
}

// Copy the working rgba32Float field into the requested output format.
kernel void vectorsdf_copy(texture2d<float, access::read> source [[texture(0)]],
                           texture2d<float, access::write> destination [[texture(1)]],
                           uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= source.get_width() || gid.y >= source.get_height()) {
        return;
    }
    destination.write(source.read(gid), gid);
}
