#include <metal_stdlib>
using namespace metal;

// Output transform: linear working space (Display P3, premultiplied, rgba16Float) → a file or
// encoder pixel format. See I-REN-1, I-REN-2, I-SHADER-4. Steps, in order:
//   supersample resolve → background composite → unpremultiply → gamut matrix → tone map
//   → transfer curve → dither → write.
// This is the only place where a transfer curve is applied for export.

enum OutputTransfer : uint { transferLinear = 0, transferSRGB = 1, transferBT709 = 2, transferPQ = 3, transferHLG = 4 };
enum OutputToneMap : uint { toneClamp = 0, toneNeutral = 1, toneNone = 2, toneACES = 3 };

struct OutputParams {
    float4 background;        // linear, in the destination gamut is not needed: composite happens in P3
    float3x3 gamut;           // linear P3 → destination primaries (column-major)
    uint transfer;
    uint toneMap;
    uint compositeBackground; // 1 = opaque output over `background`
    uint straightAlpha;       // 1 = unpremultiply before writing
    uint dither;              // 1 = add triangular noise of ±1 LSB at `ditherBits`
    uint ditherBits;
    uint supersample;         // N: each destination pixel averages N×N source texels
    uint frameIndex;          // dither seed, so noise changes per frame but is deterministic
    float hdrReferenceWhite;  // PQ: nits for linear 1.0
};

static float3 neutralToneMap(float3 color) {
    // Khronos PBR Neutral, as in the library's kit/tonemap.ts.
    const float startCompression = 0.8 - 0.04;
    const float desaturation = 0.15;
    const float x = min(color.x, min(color.y, color.z));
    const float offset = x < 0.08 ? x - 6.25 * x * x : 0.04;
    float3 c = color - offset;
    const float peak = max(c.x, max(c.y, c.z));
    if (peak < startCompression) {
        return c;
    }
    const float d = 1.0 - startCompression;
    const float newPeak = 1.0 - d * d / (peak + d - startCompression);
    c *= newPeak / peak;
    const float g = 1.0 - 1.0 / (desaturation * (peak - newPeak) + 1.0);
    return mix(c, float3(newPeak), g);
}

// The library's ACES filmic curve (kit/tonemap.ts `aces`), on linear Display P3 before the gamut matrix. The same
// math as `fragment_ToneMapAces` in Shaders.metal, which bakes it into the frame when a scene asks for it.
static float3 acesToneMap(float3 color) {
    const float3x3 acesInput = float3x3(
        float3(0.59719, 0.07600, 0.02840),
        float3(0.35458, 0.90834, 0.13383),
        float3(0.04823, 0.01566, 0.83777));
    const float3x3 acesOutput = float3x3(
        float3(1.60475, -0.10208, -0.00327),
        float3(-0.53108, 1.10813, -0.07276),
        float3(-0.07367, -0.00605, 1.07602));
    // No clamp on the input: the curve's matrices mix a slightly negative (out-of-gamut) channel into the
    // others, as the library and the baked `fragment_ToneMapAces` do, so the two paths give the same look.
    float3 v = acesInput * (color / 0.6);
    float3 a = v * (v + 0.0245786) - 0.000090537;
    float3 b = v * (v + 0.4329510) * 0.983729 + 0.238081;
    return clamp(acesOutput * (a / b), float3(0.0), float3(1.0));
}

static float srgbEncode(float v) {
    v = max(v, 0.0);
    return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1.0 / 2.4) - 0.055;
}

static float bt709Encode(float v) {
    v = max(v, 0.0);
    return v < 0.018 ? 4.5 * v : 1.099 * pow(v, 0.45) - 0.099;
}

static float pqEncode(float v, float referenceWhite) {
    // SMPTE ST 2084. Input: linear relative to reference white.
    const float m1 = 2610.0 / 16384.0, m2 = 2523.0 / 4096.0 * 128.0;
    const float c1 = 3424.0 / 4096.0, c2 = 2413.0 / 4096.0 * 32.0, c3 = 2392.0 / 4096.0 * 32.0;
    const float y = clamp(max(v, 0.0) * referenceWhite / 10000.0, 0.0, 1.0);
    const float p = pow(y, m1);
    return pow((c1 + c2 * p) / (1.0 + c3 * p), m2);
}

static float hlgEncode(float v) {
    // BT.2100 HLG OETF. Linear 1.0 (reference white) maps to signal 0.75.
    const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
    const float e = max(v, 0.0) * 0.26496;
    return e <= 1.0 / 12.0 ? sqrt(3.0 * e) : a * log(12.0 * e - b) + c;
}

static float encodeChannel(float v, uint transfer, float referenceWhite) {
    switch (transfer) {
        case transferSRGB: return srgbEncode(v);
        case transferBT709: return bt709Encode(v);
        case transferPQ: return pqEncode(v, referenceWhite);
        case transferHLG: return hlgEncode(v);
        default: return v;
    }
}

static float hashNoise(uint2 p, uint frame, uint channel) {
    // PCG-style integer hash → uniform 0…1. Deterministic per pixel, frame, and channel.
    uint v = p.x * 1973u + p.y * 9277u + frame * 26699u + channel * 7919u;
    v = v * 747796405u + 2891336453u;
    v = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
    v = (v >> 22u) ^ v;
    return float(v) / 4294967295.0;
}

kernel void output_transform(texture2d<float, access::read> source [[texture(0)]],
                             texture2d<float, access::write> destination [[texture(1)]],
                             constant OutputParams& p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= destination.get_width() || gid.y >= destination.get_height()) {
        return;
    }
    // 1. Supersample resolve (box filter).
    float4 color = float4(0.0);
    const uint n = max(p.supersample, 1u);
    for (uint y = 0; y < n; ++y) {
        for (uint x = 0; x < n; ++x) {
            color += source.read(gid * n + uint2(x, y));
        }
    }
    color /= float(n * n);

    // 1b. Scene tone map, on the frame values as the baked curve sees them (before the background composite and
    //     the unpremultiply), so a transparent scene does not tone map its background color.
    if (p.toneMap == toneACES) {
        color.rgb = acesToneMap(color.rgb);
    }
    // 2. Background composite (premultiplied over).
    if (p.compositeBackground != 0) {
        color = float4(color.rgb + p.background.rgb * (1.0 - color.a), 1.0);
    }
    // 3. Unpremultiply for straight-alpha files.
    float3 rgb = color.rgb;
    if (p.straightAlpha != 0 && color.a > 0.0) {
        rgb /= color.a;
    }
    // 4. Gamut: linear P3 → destination primaries. Out-of-gamut (negative) values clamp to 0,
    //    except for unclamped float output, which keeps the extended range.
    rgb = p.gamut * rgb;
    if (p.toneMap != toneNone) {
        rgb = max(rgb, float3(0.0));
    }
    // 5. Tone map.
    if (p.toneMap == toneNeutral) {
        rgb = neutralToneMap(rgb);
    }
    if (p.toneMap != toneNone) {
        rgb = clamp(rgb, 0.0, 1.0);
    }
    // 6. Transfer curve.
    rgb = float3(encodeChannel(rgb.r, p.transfer, p.hdrReferenceWhite),
                 encodeChannel(rgb.g, p.transfer, p.hdrReferenceWhite),
                 encodeChannel(rgb.b, p.transfer, p.hdrReferenceWhite));
    float alpha = color.a;
    // 7. Dither: triangular noise, ±1 LSB, mean 0.
    if (p.dither != 0) {
        const float lsb = 1.0 / float((1u << p.ditherBits) - 1u);
        float3 noise = float3(hashNoise(gid, p.frameIndex, 0) + hashNoise(gid, p.frameIndex, 3),
                              hashNoise(gid, p.frameIndex, 1) + hashNoise(gid, p.frameIndex, 4),
                              hashNoise(gid, p.frameIndex, 2) + hashNoise(gid, p.frameIndex, 5)) - 1.0;
        rgb = clamp(rgb + noise * lsb, 0.0, 1.0);
    }
    destination.write(float4(rgb, alpha), gid);
}
