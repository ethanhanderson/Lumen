#include <metal_stdlib>
#include "Shaders/Core/VectorOutline.h"
using namespace metal;

// UV origin is the top-left of the texture. y grows downward.
// A pass samples child textures. It never writes the texture it samples.
// Glass measures its shape three ways: an analytic SDF, a sampled field (.bin at texture(2)), or the live outline of an
// SVG (buffer(2...4), `kGlassVectorShape`, I-VEC-LIVE).

struct FSIn {
    float4 position [[position]];
    float2 uv;
};

struct ShaderUniforms {
    float time;
    float aspect;
    float2 viewport;
    float4 color;
    float4 p0;
    float4 p1;
    float4 p2;
    float4 p3;
    // x = pixelScale: render pixels per canvas (design) pixel. 1 at the canvas size, 2 for a 2x export or
    // supersample. Effects measured in pixels multiply by it so the picture does not depend on the render size.
    float4 frame;
};

struct AlignProbe {
    float a;
    float2 b;
    float3 c;
    float4 d;
    float e;
};

// ── Alpha (I-REN-7) ────────────────────────────────────────────────────────────────────────────────
// Every layer holds premultiplied linear colour: each render target a pass writes, each photo and each text
// raster, and the frame a host receives. A blend draws every source with the premultiplied "over" blend.
// - A fragment that writes a layer is declared `fragment float4` and returns `writeLayer(...)`. A fragment that
//   writes a field (a distance, a mask, blur weights) is declared `fragment field4`.
// - A layer texture parameter is a `layer2d` and is read only through `sampleLayer*` or `readLayer`.
// - A spatial pass (blur, transform, warp, lens) filters `Premul` values as they are: that is correct without
//   any conversion. A colour pass (grade, saturation, grain) converts with `toStraight`, runs its colour maths on
//   straight colour, and converts back with `toPremul`.
// `ShaderAlphaTests` checks these rules in this source.
using layer2d = texture2d<float>;
typedef float4 field4;

/// Premultiplied colour: rgb already scaled by a.
struct Premul { float4 c; };
/// Straight colour: rgb independent of a.
struct Straight { float4 c; };

/// Alpha below this has no meaningful colour; toStraight returns black there.
constant float kAlphaFloor = 1e-4;

Straight toStraight(Premul p) {
    return Straight{float4(p.c.a > kAlphaFloor ? p.c.rgb / p.c.a : float3(0.0), p.c.a)};
}

Premul toPremul(Straight s) {
    return Premul{float4(s.c.rgb * s.c.a, s.c.a)};
}

Straight straightColor(float3 rgb, float a) {
    return Straight{float4(rgb, a)};
}

/// The layer that is empty everywhere.
Premul clearLayer() {
    return Premul{float4(0.0)};
}

/// `p` with its coverage scaled by `k` (opacity, a wipe, a mask): all four channels scale.
Premul scaleLayer(Premul p, float k) {
    return Premul{p.c * k};
}

/// `top` over `bottom`.
Premul overLayer(Premul top, Premul bottom) {
    return Premul{top.c + bottom.c * (1.0 - top.c.a)};
}

Premul mixLayer(Premul a, Premul b, float t) {
    return Premul{mix(a.c, b.c, t)};
}

/// A filtered read; uv is clamped to the texture.
Premul sampleLayer(layer2d tex, sampler samp, float2 uv) {
    return Premul{tex.sample(samp, clamp(uv, float2(0.0), float2(1.0)))};
}

Premul sampleLayer(layer2d tex, sampler samp, float2 uv, gradient2d grad) {
    return Premul{tex.sample(samp, clamp(uv, float2(0.0), float2(1.0)), grad)};
}

Premul sampleLayerLevel(layer2d tex, sampler samp, float2 uv, float lod) {
    return Premul{tex.sample(samp, clamp(uv, float2(0.0), float2(1.0)), level(lod))};
}

/// An unfiltered read of one texel, clamped to the texture.
Premul readLayer(layer2d tex, int2 texel) {
    int2 last = int2(tex.get_width(), tex.get_height()) - 1;
    return Premul{tex.read(uint2(clamp(texel, int2(0), last)))};
}

float4 writeLayer(Premul p) {
    return p.c;
}
// ── end Alpha ──────────────────────────────────────────────────────────────────────────────────────

vertex FSIn vertexFullscreen(uint vid [[vertex_id]]) {
    float2 positions[3] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};
    FSIn out;
    out.position = float4(positions[vid], 0.0, 1.0);
    float2 ndc = positions[vid];
    out.uv = float2(ndc.x * 0.5 + 0.5, 1.0 - (ndc.y * 0.5 + 0.5));
    return out;
}

constant float kPi = 3.14159265;
constant float kLumaR = 0.2126;
constant float kLumaG = 0.7152;
constant float kLumaB = 0.0722;
// Film grain: unit-variance normalisation of `grainField`, and the encoded-value spread at strength 1.
constant float kGrainNorm = 1.26;
constant float kGrainStrength = 0.04;

float degreesToRadians(float degrees) {
    return degrees * kPi / 180.0;
}

float srgbToLinear(float c) {
    if (c <= 0.04045) {
        return c / 12.92;
    }
    return pow((c + 0.055) / 1.055, 2.4);
}

// Linear sRGB primaries to linear Display P3 (the working space).
float3 srgbPrimariesToP3(float3 c) {
    return float3(
        0.8224621 * c.x + 0.1775380 * c.y,
        0.0331941 * c.x + 0.9668058 * c.y,
        0.0170827 * c.x + 0.0723974 * c.y + 0.9105199 * c.z
    );
}

float3 linearSampleRGB(float3 encoded) {
    return float3(srgbToLinear(encoded.r), srgbToLinear(encoded.g), srgbToLinear(encoded.b));
}

float hash12(float2 p) {
    float2 scaled = p * float2(141421356.0, 2718281828.0);
    uint2 bits = as_type<uint2>(scaled);
    uint mixed = (bits.x ^ bits.y) * 3141592653u;
    return float(mixed) / 4294967295.0;
}

float2 hash22(float2 p) {
    float2 scaled = p * float2(141421356.0, 2718281828.0);
    uint2 bits = as_type<uint2>(scaled);
    uint h = bits.x ^ bits.y;
    uint2 prod = uint2(h, h) * uint2(3141592653u, 1618033988u);
    return float2(float(prod.x), float(prod.y)) / 4294967295.0;
}

float value12(float2 p) {
    float2 i = floor(p);
    float2 f0 = p - i;
    float2 f = f0 * f0 * (3.0 - 2.0 * f0);
    return mix(
        mix(hash12(i), hash12(i + float2(1.0, 0.0)), f.x),
        mix(hash12(i + float2(0.0, 1.0)), hash12(i + float2(1.0, 1.0)), f.x),
        f.y
    );
}

float perlinGrad2(float2 i, float2 f, float ox, float oy) {
    float2 o = float2(ox, oy);
    return dot(normalize(hash22(i + o) - 0.5), f - o);
}

float perlin12(float2 p) {
    float2 i = floor(p);
    float2 f = p - i;
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = perlinGrad2(i, f, 0.0, 0.0);
    float b = perlinGrad2(i, f, 1.0, 0.0);
    float c = perlinGrad2(i, f, 0.0, 1.0);
    float d = perlinGrad2(i, f, 1.0, 1.0);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y) * 0.7 + 0.5;
}

float2 curl22(float2 p) {
    float2 a = float2(perlin12(p + float2(0.1, 0.0)), perlin12(p + float2(0.0, 0.1)));
    float2 b = float2(perlin12(p - float2(0.1, 0.0)), perlin12(p - float2(0.0, 0.1)));
    return (a - b) / 0.1 * 0.5;
}

float paper12_6(float2 p) {
    float2 s = float2(0.0);
    float m = 0.0;
    float a = 1.0;
    float2 pp = p;
    for (int i = 0; i < 6; i++) {
        s += clamp(curl22(pp) * 0.5 + 0.5, float2(0.0), float2(1.0)) * a;
        m += a;
        a *= 0.8;
        pp *= 2.0;
    }
    return length(s / max(m, 1e-6)) / 1.414 * 0.6 + 0.4;
}

float3 linearToSrgb3(float3 color) {
    float3 hi = pow(max(color, float3(0.0)), float3(0.41666)) * 1.055 - 0.055;
    float3 lo = color * 12.92;
    return select(hi, lo, color <= float3(0.0031308));
}

float hash21(float2 p) {
    float2 q = fract(p * float2(0.3183099, 0.3678794)) + 0.1;
    q = q + float2(dot(q, q + float2(19.19)));
    return fract(q.x * q.y);
}

float valueNoise(float2 st) {
    float2 i = floor(st);
    float2 f = fract(st);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    float2 u = f * f * (3.0 - 2.0 * f);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

float luma(float3 rgb) {
    return dot(rgb, float3(kLumaR, kLumaG, kLumaB));
}

float2 imageUV(float2 uv, float fit, float2 imageSize, float2 viewSize, float2 offset) {
    // The web moves the layer in canvas space before the fit: a positive offset moves the picture
    // toward +x / +y by that fraction of the canvas, whatever the fit scale.
    float2 mapped = uv - offset;
    uv = mapped;
    if (fit >= 0.5 && imageSize.x >= 1.0 && imageSize.y >= 1.0 && viewSize.y >= 1.0) {
        float imageAspect = imageSize.x / imageSize.y;
        float viewAspect = viewSize.x / max(viewSize.y, 1.0);
        float ratio = viewAspect / imageAspect;
        bool contain = fit < 1.5;
        if (contain) {
            if (ratio > 1.0) {
                mapped.x = (uv.x - 0.5) * ratio + 0.5;
            } else {
                mapped.y = (uv.y - 0.5) / max(ratio, 1e-4) + 0.5;
            }
        } else if (ratio > 1.0) {
            mapped.y = (uv.y - 0.5) / max(ratio, 1e-4) + 0.5;
        } else {
            mapped.x = (uv.x - 0.5) * ratio + 0.5;
        }
    }
    return mapped;
}

fragment float4 fragment_SolidColor(FSIn in [[stage_in]], constant ShaderUniforms& u [[buffer(0)]]) {
    return writeLayer(toPremul(straightColor(u.color.rgb, u.color.a)));
}

fragment float4 fragment_Stub(FSIn in [[stage_in]], constant ShaderUniforms& u [[buffer(0)]]) {
    return writeLayer(toPremul(straightColor(u.color.rgb, u.color.a)));
}

fragment float4 fragment_Blit(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    return writeLayer(sampleLayer(child, samp, in.uv));
}

// kit/mask.ts: target alpha scaled by the mask's alpha or luminance (optionally inverted).
// p0.x = mask type (0 alpha, 1 alphaInverted, 2 luminance, 3 luminanceInverted).
fragment float4 fragment_MaskApply(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d target [[texture(0)]],
    texture2d<float> shapeMask [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    Premul t = sampleLayer(target, samp, in.uv);
    // The mask raster is a field (BannerMask), read as it is stored.
    float4 m = shapeMask.sample(samp, in.uv);
    float lum = dot(m.rgb, float3(0.2126, 0.7152, 0.0722));
    float k = u.p0.x < 0.5 ? m.a : (u.p0.x < 1.5 ? 1.0 - m.a : (u.p0.x < 2.5 ? lum : 1.0 - lum));
    return writeLayer(scaleLayer(t, k));
}

// Library `opacity`: the node's coverage scaled by p0.x (I-REN-7).
fragment float4 fragment_Opacity(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    Premul c = sampleLayer(child, samp, in.uv);
    return writeLayer(scaleLayer(c, u.p0.x));
}

// `wipe` prop (like After Effects' Linear Wipe): the layer's alpha is scaled by a smoothstep across a
// straight edge. Canvas pixels, origin at the canvas centre, y down. p0 = position (0...1), angle (radians),
// feather (canvas pixels). The seam is at (position - 0.5) * extent along d = (cos a, sin a), where extent is
// the canvas projected on d. Pixels on the low side of the seam are wiped. The layer's coverage scales, as in
// MaskApply.
fragment float4 fragment_LinearWipe(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 canvas = u.viewport / max(u.frame.x, 0.0001);
    float2 d = float2(cos(u.p0.y), sin(u.p0.y));
    float extent = fabs(canvas.x * d.x) + fabs(canvas.y * d.y);
    float seam = (u.p0.x - 0.5) * extent;
    float f = max(u.p0.z, 0.0001);
    float proj = dot((in.uv - 0.5) * canvas, d);
    float k = smoothstep(seam - f * 0.5, seam + f * 0.5, proj);
    Premul c = sampleLayer(child, samp, in.uv);
    return writeLayer(scaleLayer(c, k));
}

// ACES filmic tone map: kit/tonemap.ts `aces` (matrices are column-major, as in the library). Applied to
// the scene's final linear color by the composer when `canvas.toneMapping` is "aces". Alpha passes through; the
// maths runs on straight colour.
fragment float4 fragment_ToneMapAces(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    const float3x3 acesInput = float3x3(
        float3(0.59719, 0.07600, 0.02840),
        float3(0.35458, 0.90834, 0.13383),
        float3(0.04823, 0.01566, 0.83777));
    const float3x3 acesOutput = float3x3(
        float3(1.60475, -0.10208, -0.00327),
        float3(-0.53108, 1.10813, -0.07276),
        float3(-0.07367, -0.00605, 1.07602));
    float4 c = toStraight(sampleLayer(child, samp, in.uv)).c;
    // v5: negatives clamp first. The numerator of the fit is positive for a large negative channel, so it came out bright.
    float3 v = acesInput * (max(c.rgb, float3(0.0)) / 0.6);
    float3 a = v * (v + 0.0245786) - 0.000090537;
    float3 b = v * (v + 0.4329510) * 0.983729 + 0.238081;
    float3 mapped = acesOutput * (a / b);
    return writeLayer(toPremul(straightColor(clamp(mapped, float3(0.0), float3(1.0)), c.a)));
}

// Library layer `transform` (gpu/composer.ts applyNodeTransform + kit/uvTransform.ts applyUVTransform):
// the node's rendered result is sampled at the transformed UV.
// p0 = scale, rotation (deg), offsetX, offsetY; p1 = anchorX, anchorY, edges (0 stretch,
// 1 transparent, 2 mirror, 3 wrap). The layer is premultiplied, so the filtered read needs no conversion (I-REN-7).
fragment float4 fragment_NodeTransform(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float aspect = u.aspect;
    float rad = u.p0.y * 0.017453292519943295;
    float cs = cos(rad);
    float sn = sin(rad);
    float2 anchor = u.p1.xy;
    float cx = (in.uv.x - anchor.x) / u.p0.x;
    float cy = (in.uv.y - anchor.y) / u.p0.x;
    float sqx = cx * aspect;
    float rx = sqx * cs - cy * sn;
    float ry = sqx * sn + cy * cs;
    float2 t = float2(rx / aspect - u.p0.z + anchor.x, ry - u.p0.w + anchor.y);
    int edges = int(u.p1.z + 0.5);
    if (edges == 1 && (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0)) {
        return writeLayer(clearLayer());
    }
    if (edges == 2) {
        float2 m = fmod(fabs(t), float2(2.0));
        t = float2(m.x > 1.0 ? 2.0 - m.x : m.x, m.y > 1.0 ? 2.0 - m.y : m.y);
    } else if (edges == 3) {
        t = fract(t);
    }
    return writeLayer(sampleLayer(child, samp, t));
}

fragment float4 fragment_Image(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 uv = imageUV(in.uv, u.p0.x, u.p0.yz, u.viewport, u.p1.xy);
    // edges: 0 transparent outside the photo, 1 stretch (clamp).
    if (u.p1.z < 0.5 && (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0)) {
        return writeLayer(clearLayer());
    }
    // Mip footprint from the fit mapping itself, one output pixel across: hardware derivatives are wrong at the
    // last row or column of an odd-sized canvas (the 2x2 quad reaches past the edge), where they picked a
    // coarse mip and smeared distant content into the border.
    float2 px = 1.0 / max(u.viewport, float2(1.0));
    float2 gx = imageUV(in.uv + float2(px.x, 0.0), u.p0.x, u.p0.yz, u.viewport, u.p1.xy) - uv;
    float2 gy = imageUV(in.uv + float2(0.0, px.y), u.p0.x, u.p0.yz, u.viewport, u.p1.xy) - uv;
    uv = clamp(uv, float2(0.0), float2(1.0));
    // A photo or a text raster holds premultiplied sRGB-encoded bytes, so the filter and the mips never mix the
    // black of transparent texels into an edge (I-REN-7). Convert to straight for the colour decode.
    Straight sample = toStraight(sampleLayer(child, samp, uv, gradient2d(gx, gy)));
    // The web does not convert photos to Display P3 (its output equals the file's sRGB values), so
    // photos stay unconverted to match the scenes. Hex colors are converted (Props.color).
    return writeLayer(toPremul(straightColor(linearSampleRGB(sample.c.rgb), sample.c.a)));
}

fragment float4 fragment_ChromaticAberration(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float angle = degreesToRadians(u.p0.y);
    float aspect = max(u.aspect, 1e-4);
    float2 direction = float2(cos(angle) / aspect, sin(angle));
    float2 offset = direction * (u.p0.x * 0.1);
    Premul red = sampleLayer(child, samp, in.uv + offset * u.p0.z);
    Premul green = sampleLayer(child, samp, in.uv + offset * u.p0.w);
    Premul blue = sampleLayer(child, samp, in.uv + offset * u.p1.x);
    // Each channel keeps the coverage of its own tap, so the layer covers where any of the three does: a red or
    // blue fringe past the green edge stays visible (premultiplied, each channel is at most the max alpha).
    float coverage = max(red.c.a, max(green.c.a, blue.c.a));
    return writeLayer(Premul{float4(red.c.r, green.c.g, blue.c.b, coverage)});
}

fragment float4 fragment_Saturation(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float4 color = toStraight(sampleLayer(child, samp, in.uv)).c;
    float y = luma(color.rgb);
    float3 gray = float3(y);
    return writeLayer(toPremul(straightColor(mix(gray, color.rgb, u.p0.x), color.a)));
}

fragment float4 fragment_Vibrance(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float4 color = toStraight(sampleLayer(child, samp, in.uv)).c;
    float average = (color.r + color.g + color.b) / 3.0;
    float peak = max(color.r, max(color.g, color.b));
    float amount = (peak - average) * u.p0.x * -3.0;
    float3 vibrant = mix(color.rgb, float3(peak), amount);
    return writeLayer(toPremul(straightColor(vibrant, color.a)));
}

// Film grain. Silver halide grain is not one random value per pixel. It is soft, slightly clumped,
// roughly Gaussian, nearly the same in all three channels, and it shows most in the midtones. So the
// shader builds the grain as a band-limited field in canvas pixels (the same picture at every render
// size), adds it to the encoded (gamma) picture so the noise looks even from shadow to highlight, and
// weights it by tone. Props: p0.x strength, p0.y shadow bias, p0.z animated, p0.w frame seed.

// Unit-variance, near-Gaussian value for one lattice point (two hashes make a triangular distribution).
float grainLattice(float2 cell, float seed) {
    float2 c = cell + float2(seed * 37.0, seed * 59.0);
    return (hash12(c) + hash12(c + float2(113.5, 71.25)) - 1.0) * 2.4494897;
}

// Smooth value noise on a lattice rotated by `angle`, so the cells do not line up with the pixel grid.
float grainNoise(float2 p, float cellSize, float angle, float seed) {
    float cs = cos(angle), sn = sin(angle);
    float2 q = float2(cs * p.x - sn * p.y, sn * p.x + cs * p.y) / cellSize;
    float2 i = floor(q);
    float2 f = q - i;
    float2 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = grainLattice(i, seed);
    float b = grainLattice(i + float2(1.0, 0.0), seed);
    float c = grainLattice(i + float2(0.0, 1.0), seed);
    float d = grainLattice(i + float2(1.0, 1.0), seed);
    return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
}

// Two octaves: fine grain plus the larger clumps that make film grain look organic. About unit variance.
float grainField(float2 p, float cellSize, float seed) {
    float fine = grainNoise(p, cellSize, 0.52, seed);
    float clump = grainNoise(p + float2(31.7, 17.3), cellSize * 2.3, 1.07, seed + 1.0);
    return (fine * 0.88 + clump * 0.47) * kGrainNorm;
}

// Gradient (Perlin) noise in about [-1, 1]. Its zero set is a smooth curve, so |n| < width draws
// even, curly lines (the fibre pattern), which value noise cannot (its contours show the lattice).
float2 grainGradient(float2 cell, float seed) {
    float a = hash12(cell + float2(seed * 17.0, seed * 29.0)) * 6.2831853;
    return float2(cos(a), sin(a));
}

float grainPerlin(float2 p, float seed) {
    float2 i = floor(p);
    float2 f = p - i;
    float2 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = dot(grainGradient(i, seed), f);
    float b = dot(grainGradient(i + float2(1.0, 0.0), seed), f - float2(1.0, 0.0));
    float c = dot(grainGradient(i + float2(0.0, 1.0), seed), f - float2(0.0, 1.0));
    float d = dot(grainGradient(i + float2(1.0, 1.0), seed), f - float2(1.0, 1.0));
    return mix(mix(a, b, w.x), mix(c, d, w.x), w.y) * 1.414;
}

// Film grain with optional diffusion, fibres and pigment mottle. The defaults draw the plain film grain.
// p0 = (strength, bias, animated, frame seed). p1 = (underPaper, grainSize, sharpness, chroma).
// p2 = (scatter, scatterSize, fibers, fiberScale). p3 = (mottle, mottleScale, scatterFlow, 0). color = fiberColor.
fragment float4 fragment_FilmGrain(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    // Work in canvas pixels, so a 2x render, a supersample and a small preview all show the same grain.
    float ps = max(u.frame.x, 1e-3);
    float2 canvasPixel = in.uv * u.viewport / ps;
    float seed = u.p0.z > 0.5 ? floor(u.p0.w * 2.4) : u.p0.w;

    // Scatter (diffusion): each scatter cell reads the child at a random, roughly Gaussian offset, so
    // colours stipple into each other across edges and gradients (airbrush and spray looks).
    float scatter = max(u.p2.x, 0.0);
    float2 sampleUV = in.uv;
    if (scatter > 0.0) {
        float scatterCell = max(u.p2.y, 1.0 / ps);
        float2 sc = floor(canvasPixel / scatterCell) + float2(seed * 13.0, seed * 7.0);
        float u1 = max(hash12(sc + 0.5), 1e-4);
        float u2 = hash12(sc + float2(91.7, 37.3));
        float radius = min(sqrt(-2.0 * log(u1)), 2.5) * scatter;
        float angle = u2 * 6.2831853;
        float2 offset = float2(cos(angle), sin(angle)) * radius;
        // scatterFlow adds a smooth displacement field (about 4 scatter radii across), so whole patches
        // shift together and fingers of one colour reach into the next (spray and pigment drift).
        float flow = clamp(u.p3.z, 0.0, 1.0);
        if (flow > 0.0) {
            float2 fp = canvasPixel / max(scatter * 4.0, 1.0) + float2(seed * 0.13, seed * 0.07);
            float2 field = float2(grainPerlin(fp, 23.0), grainPerlin(fp + 57.3, 29.0));
            offset = mix(offset, offset * 0.5 + field * scatter * 1.6, flow);
        }
        sampleUV += offset * ps / max(u.viewport, float2(1.0));
    }
    float4 color = toStraight(sampleLayer(child, samp, sampleUV)).c;

    // One grain is grainSize canvas pixels (1.6 by default). A preview smaller than the canvas cannot show
    // that, so the grain widens to stay 1.5 render pixels across, and its amplitude follows the larger average.
    float grainSize = max(u.p1.y > 0.0 ? u.p1.y : 1.6, 0.25);
    float cell = max(grainSize, 1.5 / ps);
    float averaging = grainSize / cell;

    // Strength follows the canvas height as before: a small banner holds less grain than a 1080p frame.
    float designHeight = u.viewport.y / ps;
    float sizeScale = clamp(designHeight / 1080.0, 0.15, 1.0);

    // Mostly one luminance grain with a little independent color noise, as in a color negative.
    // sharpness blends the soft film field into hard, per-cell stochastic specks (unit variance both).
    float sharpness = clamp(u.p1.z, 0.0, 1.0);
    float2 hardCell = floor(canvasPixel / cell) + float2(seed * 37.0, seed * 59.0);
    float luma = mix(grainField(canvasPixel, cell, seed), (hash12(hardCell) - 0.5) * 3.4641, sharpness);
    float3 chroma = float3(
        mix(grainField(canvasPixel + float2(101.0, 7.0), cell, seed + 2.0), (hash12(hardCell + 41.3) - 0.5) * 3.4641, sharpness),
        mix(grainField(canvasPixel + float2(53.0, 211.0), cell, seed + 3.0), (hash12(hardCell + 83.9) - 0.5) * 3.4641, sharpness),
        mix(grainField(canvasPixel + float2(197.0, 149.0), cell, seed + 4.0), (hash12(hardCell + 127.1) - 0.5) * 3.4641, sharpness));
    float3 grain = luma * 0.9 + chroma * max(u.p1.w, 0.0);

    float3 encoded = linearToSrgb3(max(color.rgb, float3(0.0)));
    float tone = clamp(dot(encoded, float3(kLumaR, kLumaG, kLumaB)), 0.0, 1.0);
    // Grain shows most in the midtones and fades toward pure black and white. A positive bias also pulls
    // it into the shadows (the prop's meaning in the web library). Hard specks spread more evenly.
    float response = mix(0.35, 1.0, 4.0 * tone * (1.0 - tone));
    response *= pow(max(1.0 - tone, 1e-3), max(u.p0.y, 0.0));
    response = mix(response, 1.0, sharpness * 0.7);

    // Mottle: uneven pigment density in soft blotches, mottleScale canvas pixels across (watercolor wash).
    float mottle = max(u.p3.x, 0.0);
    if (mottle > 0.0) {
        float2 mp = canvasPixel / max(u.p3.y, 1.0);
        float m = grainPerlin(mp + 7.31, 3.0) * 0.65 + grainPerlin(mp * 2.1 + 19.7, 5.0) * 0.35;
        encoded *= 1.0 + m * mottle * 0.35;
    }

    // Fibres: thin, curly light lines on the zero set of gradient noise, broken into short strands by a
    // second noise, a constant ~1 canvas px wide (fwidth keeps the width even and anti-aliased).
    float fibers = clamp(u.p2.z, 0.0, 1.0);
    if (fibers > 0.0) {
        float2 fp = canvasPixel / max(u.p2.w, 1.0);
        float n = grainPerlin(fp + float2(seed * 0.37, seed * 0.21), 11.0);
        float lineWidth = fwidth(n) * ps;
        float strand = 1.0 - smoothstep(lineWidth * 0.5, lineWidth * 1.2, abs(n));
        float keep = smoothstep(-0.1, 0.35, grainPerlin(fp * 0.55 + 41.0, 13.0));
        float3 fiberEncoded = linearToSrgb3(max(u.color.rgb, float3(0.0)));
        encoded = mix(encoded, fiberEncoded, strand * keep * fibers * 0.55);
    }

    float amount = u.p0.x * kGrainStrength * sizeScale * averaging * response * color.a;
    float3 grained = linearSampleRGB(encoded + grain * amount);
    return writeLayer(toPremul(straightColor(max(grained, float3(0.0)), color.a)));
}

// The paper pattern: r = brightness noise, gb = fiber displacement direction. Depends on the grain scale
// (p0.y) and seed (p0.w) and the canvas aspect only, so the executor draws it once (DrawCall.cacheKey).
fragment field4 fragment_PaperField(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]]
) {
    float aspect = u.viewport.x / max(u.viewport.y, 1e-6);
    float2 grainUV = float2(in.uv.x * aspect, in.uv.y) * (u.p0.y * 6.0) + u.p0.w;
    float2 disp = curl22(grainUV);
    return float4(paper12_6(grainUV), disp.x, disp.y, 1.0);
}

fragment float4 fragment_Paper(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    texture2d<float> field [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    float3 pattern = field.sample(samp, in.uv).rgb;
    float2 disp = pattern.gb * u.p0.z * 0.0025;
    float brightness = clamp(1.0 + (pattern.r - 0.7) * (u.p0.x * 1.2), 0.0, 1.5);
    // Scaling premultiplied rgb by a gain is the same as scaling straight rgb, so no conversion is needed.
    Premul color = sampleLayer(child, samp, in.uv + disp);
    return writeLayer(Premul{float4(color.c.rgb * brightness, color.c.a)});
}

float4 tintedScreenGlow(float4 base, float4 glow, float4 tintStrength);

float2 swayUV(float2 uv, float amount, float t) {
    float amp = amount * 0.006;
    float ox = (sin(t * 1.7) * 0.5 + sin(t * 0.9 + 1.3) * 0.5) * amp;
    float oy = (sin(t * 1.3 + 0.7) * 0.5 + sin(t * 2.3) * 0.5) * amp;
    float ang = sin(t * 0.6) * amount * 0.004;
    float c = cos(ang);
    float s = sin(ang);
    float2 p = uv - 0.5;
    return float2(p.x * c - p.y * s + 0.5 + ox, p.x * s + p.y * c + 0.5 + oy);
}

float2 lutAtlasUV(float3 linearColor, float hi, int stock) {
    float3 enc = linearToSrgb3(clamp(linearColor, float3(0.0), float3(1.0)));
    float slice = enc.z * 16.0;
    float s = clamp(floor(slice) + hi, 0.0, 16.0);
    float u = (s * 17.0 + 0.5 + enc.x * 16.0) / 289.0;
    float vIn = (0.5 + enc.y * 16.0) / 17.0;
    return float2(u, (float(stock) + vIn) / 10.0);
}

// texture(0) child, texture(1) halation bloom, texture(2) 10-stock LUT atlas (289 x 170, rgba8).
// p0 = strength, halation prop, halationRadius, weave. Strength of the screen is halation * 10.
fragment float4 fragment_FilmStock(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    layer2d bloom [[texture(1)]],
    texture2d<float> lut [[texture(2)]],
    sampler samp [[sampler(0)]]
) {
    float2 uv = swayUV(in.uv, u.p0.w, u.time);
    float4 base = toStraight(sampleLayer(child, samp, uv)).c;
    int stock = clamp(int(round(u.p1.x)), 0, 9);
    // The lookup coordinate follows the pixel color, so it jumps between neighbouring pixels. The shared
    // sampler is anisotropic (8x), which would blend unrelated LUT cells there (red speckle on teal
    // water). The library reads its LUT with plain bilinear taps.
    constexpr sampler lutSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    float3 tapLo = lut.sample(lutSampler, lutAtlasUV(base.rgb, 0.0, stock), level(0)).rgb;
    float3 tapHi = lut.sample(lutSampler, lutAtlasUV(base.rgb, 1.0, stock), level(0)).rgb;
    float3 enc = linearToSrgb3(clamp(base.rgb, float3(0.0), float3(1.0)));
    float slice = enc.z * 16.0;
    float f = slice - floor(slice);
    float3 graded = linearSampleRGB(mix(tapLo, tapHi, f));
    float4 color = float4(mix(base.rgb, graded, u.p0.x), base.a);
    float4 glow = sampleLayer(bloom, samp, uv).c;
    return writeLayer(toPremul(Straight{tintedScreenGlow(color, glow, float4(1.0, 0.38, 0.16, u.p0.y * 10.0))}));
}

// 25 taps spaced 0.35 sigma, each reading the input mip level that matches the spacing (a box
// prefilter), so sharp text edges do not leave ghost copies and the pass stays cheap.
constant int kDropHalfTaps = 12;
constant float kDropStepPerBlur = 0.875; // 0.35 x sigma (2.5 x blur)

float2 dropShadowUV(float2 uv, float2 viewport, float angleDeg, float distance) {
    float angleRad = angleDeg * kPi / 180.0;
    float dist = distance * 0.2;
    float aspect = viewport.x / max(viewport.y, 1e-6);
    float ox = sin(angleRad) * dist / aspect;
    float oy = -cos(angleRad) * dist;
    return uv - float2(ox, oy);
}

float2 dropShadowTapUV(float2 uv, float2 viewport, float blurRadius, float ox, float oy) {
    return float2(uv.x + ox * blurRadius / viewport.x, uv.y + oy * blurRadius / viewport.y);
}

fragment field4 fragment_DropShadowH(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 at = dropShadowUV(in.uv, u.viewport, u.p0.y, u.p0.x);
    // The web uses 13 taps spaced one blur radius apart, a Gaussian of sigma = 2.5 x blur. Those
    // are 13 separate copies of the silhouette, which show as streaks. Same Gaussian, dense taps.
    float blur = max(u.p0.z, 0.0) * u.frame.x;
    float step = max(blur * kDropStepPerBlur, 0.35);
    float sigma = 2.5 * blur;
    float cover = 0.0;
    float total = 0.0;
    for (int i = -kDropHalfTaps; i <= kDropHalfTaps; i++) {
        float offset = float(i) * step;
        float w = sigma > 0.0 ? exp(-(offset * offset) / (2.0 * sigma * sigma)) : (i == 0 ? 1.0 : 0.0);
        float2 tap = dropShadowTapUV(at, u.viewport, 1.0, offset, 0.0);
        cover += sampleLayerLevel(child, samp, tap, log2(max(step, 1.0))).c.a * w;
        total += w;
    }
    return float4(cover / max(total, 1e-6), 0.0, 0.0, 1.0);
}

fragment float4 fragment_DropShadow(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    texture2d<float> shadowHField [[texture(0)]],
    layer2d child [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    float blur = max(u.p0.z, 0.0) * u.frame.x;
    float step = max(blur * kDropStepPerBlur, 0.35);
    float sigma = 2.5 * blur;
    float cover = 0.0;
    float total = 0.0;
    for (int i = -kDropHalfTaps; i <= kDropHalfTaps; i++) {
        float offset = float(i) * step;
        float w = sigma > 0.0 ? exp(-(offset * offset) / (2.0 * sigma * sigma)) : (i == 0 ? 1.0 : 0.0);
        float2 tap = dropShadowTapUV(in.uv, u.viewport, 1.0, 0.0, offset);
        cover += shadowHField.sample(samp, clamp(tap, float2(0.0), float2(1.0)), level(log2(max(step, 1.0)))).r * w;
        total += w;
    }
    cover /= max(total, 1e-6);
    Premul original = sampleLayer(child, samp, in.uv);
    float shadowA = u.color.a * cover;
    float cutoutA = clamp(shadowA - original.c.a, 0.0, 1.0);
    float3 cutoutRgb = u.color.rgb * u.color.a * cutoutA;
    // Layers are premultiplied, so the shadow goes under the original with the premultiplied "over" operator.
    Premul shadow = Premul{float4(u.color.rgb * u.color.a * cover, shadowA)};
    bool useCut = u.p1.x > 0.5;
    if (useCut) {
        return writeLayer(toPremul(straightColor(cutoutRgb, cutoutA)));
    }
    return writeLayer(overLayer(original, shadow));
}

fragment float4 fragment_Glow(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float4 color = toStraight(sampleLayer(child, samp, in.uv)).c;
    float3 acc = float3(0.0);
    float radius = max(u.p0.z, 0.0) * u.frame.x;
    float2 pixel = radius / max(u.viewport, float2(1.0));
    for (int i = 0; i < 12; i++) {
        float ang = float(i) / 12.0 * 6.2831853;
        float2 tap = in.uv + float2(cos(ang), sin(ang)) * pixel;
        float3 s = toStraight(sampleLayer(child, samp, tap)).c.rgb;
        acc += s * smoothstep(u.p0.y, u.p0.y + 0.25, luma(s));
    }
    acc /= 12.0;
    return writeLayer(toPremul(straightColor(color.rgb + acc * u.p0.x, color.a)));
}

fragment float4 fragment_Watercolor(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    int radius = clamp(int(rint(u.p0.x)), 1, 8);
    int taps = max(2, (radius + 2) / 2);
    float invN = 1.0 / float(taps * taps);
    float t = u.time * 0.03;
    float2 wob = float2(
        value12(in.uv * 5.0 + float2(t, t)),
        value12(in.uv * 5.0 + float2(31.4, 31.4) + float2(t, t))
    ) - 0.5;
    float2 texel = 1.0 / max(u.viewport, float2(1.0));
    float ps = u.frame.x;
    float2 uvBase = in.uv + wob * u.p0.y * texel * 8.0 * ps;
    float4 sums[4] = {float4(0.0), float4(0.0), float4(0.0), float4(0.0)};
    float3 sqs[4] = {float3(0.0), float3(0.0), float3(0.0), float3(0.0)};
    int signsX[4] = {-1, 1, -1, 1};
    int signsY[4] = {-1, -1, 1, 1};
    for (int q = 0; q < 4; q++) {
        for (int j = 0; j < 5; j++) {
            if (j >= taps) { continue; }
            for (int i = 0; i < 5; i++) {
                if (i >= taps) { continue; }
                float ox = (2.0 * float(i) + 0.5) * float(signsX[q]);
                float oy = (2.0 * float(j) + 0.5) * float(signsY[q]);
                float2 tap = float2(uvBase.x + ox * ps / u.viewport.x, uvBase.y + oy * ps / u.viewport.y);
                float4 c = sampleLayer(child, samp, tap).c;
                sums[q] += c;
                sqs[q] += c.rgb * c.rgb;
            }
        }
    }
    float4 picked = sums[0] * invN;
    float best = dot(sqs[0] * invN - picked.rgb * picked.rgb, float3(1.0));
    for (int q = 1; q < 4; q++) {
        float4 mean = sums[q] * invN;
        float sigma = dot(sqs[q] * invN - mean.rgb * mean.rgb, float3(1.0));
        if (sigma < best) {
            best = sigma;
            picked = mean;
        }
    }
    float3 result = toStraight(Premul{picked}).c.rgb;
    float grain = value12(in.uv * u.viewport / ps * 0.5);
    float paper = u.p0.w;
    result = mix(result * mix(1.0, grain, paper), result * u.color.rgb, paper * 0.4);
    float4 originalBleed = toStraight(sampleLayer(child, samp, uvBase)).c;
    return writeLayer(toPremul(straightColor(mix(originalBleed.rgb, result, u.p0.z), originalBleed.a)));
}

float lineMask(float2 uv, float2 viewport, float2 pointA, float2 pointB, float thickness, float style, float dashLength, float gapLength, float capStart, float capEnd) {
    float aspect = viewport.x / max(viewport.y, 1e-6);
    float2 p = float2(uv.x * aspect, uv.y);
    // Points are authored y-down, like every scene position (I-REN-5). The web kit flips them with `1 - y`
    // because its UV is y-up; this UV is already y-down, so no flip here.
    float2 a = float2(pointA.x * aspect, pointA.y);
    float2 b = float2(pointB.x * aspect, pointB.y);
    float2 pa = p - a;
    float2 ba = b - a;
    float len = max(length(ba), 1e-5);
    float t = dot(pa, ba) / len;
    float overshoot = max(max(-t, t - len), 0.0);
    float h = clamp(t / len, 0.0, 1.0);
    float dSeg = length(pa - ba * h);
    float perp = sqrt(max(dSeg * dSeg - overshoot * overshoot, 0.0));
    float halfT = thickness * 0.5;
    float cSolid = t - len * 0.5;
    float axSolid = len * 0.5;
    float rawDash = max(dashLength, 1e-5);
    float rawPeriod = rawDash + gapLength;
    float nDash = max(floor((len + gapLength) / rawPeriod + 0.5), 1.0);
    float scale = len / max(nDash * rawDash + (nDash - 1.0) * gapLength, 1e-5);
    float dashL = rawDash * scale;
    float period = rawPeriod * scale;
    float kDash = clamp(floor(t / max(period, 1e-5)), 0.0, nDash - 1.0);
    float cDash = t - (kDash * period + dashL * 0.5);
    float axDashRound = max(dashL * 0.5 - halfT, 0.0);
    float axDashSquare = dashL * 0.5;
    float rawDotPeriod = max(thickness + gapLength, 1e-5);
    float nDot = max(floor(len / rawDotPeriod + 0.5), 1.0);
    float dotPeriod = len / nDot;
    float kDot = clamp(floor(t / dotPeriod + 0.5), 0.0, nDot);
    float cDot = t - kDot * dotPeriod;
    bool isPattern = style >= 0.5;
    bool isDotted = style >= 1.5;
    float c = isPattern ? (isDotted ? cDot : cDash) : cSolid;
    float axRound = isPattern ? (isDotted ? 0.0 : axDashRound) : axSolid;
    float axSquare = isPattern ? (isDotted ? halfT : axDashSquare) : axSolid;
    float capHere = c > 0.0 ? capEnd : capStart;
    float sdRound = length(float2(max(abs(c) - axRound, 0.0), perp)) - halfT;
    float qx = abs(c) - axSquare;
    float qy = perp - halfT;
    float sdSquare = length(float2(max(qx, 0.0), max(qy, 0.0))) + min(max(qx, qy), 0.0);
    float sd = capHere >= 0.5 ? sdRound : sdSquare;
    float feather = 1.0 / max(viewport.y, 1.0);
    return 1.0 - smoothstep(-feather, feather, sd);
}

fragment float4 fragment_Line(FSIn in [[stage_in]], constant ShaderUniforms& u [[buffer(0)]]) {
    float mask = lineMask(
        in.uv, u.viewport, u.p0.xy, u.p1.xy, u.p0.z, u.p0.w, u.p1.z, u.p1.w, u.p2.x, u.p2.y
    );
    return writeLayer(toPremul(straightColor(u.color.rgb, u.color.a * mask)));
}

// ── AudioSpectrum (native, no web reference) ─────────────────────────────────────────────────
// Buffer(0) ShaderUniforms: only `viewport` is read (aspect). Everything else is in the extended block.
// Buffer(1) AudioSpectrumExtra, a run of 20 float4 (bandCount is at most 64, so at most 16 band float4):
//   e[0] = (style 0 bars | 1 wave, bandCount, barWidth, roundness)
//   e[1] = (mirror 0|1, gain, floor, glow)
//   e[2] = color, linear, straight alpha (like Line; the pass writes it premultiplied, I-REN-7)
//   e[3] = (centerX, centerY, width, height); center in uv, y down (I-REN-5); width a fraction of the canvas
//          width, height a fraction of the canvas height (the full bar height)
//   e[4 ..< 4 + bandCount / 4 rounded up] = band values 0...1, four to a float4; the host writes them each frame
//   e[20], e[21] = tip colours 1 and 2, linear rgb; e[22] = (tips on, threshold, length, tips only 0|1)
// Geometry runs in canvas-height units: x is uv.x * aspect, y is uv.y.
struct AudioSpectrumExtra {
    float4 e[23];
};

float sdRoundedBox(float2 p, float2 b);

float audioBand(constant AudioSpectrumExtra& x, int i, int n) {
    int k = clamp(i, 0, n - 1);
    return x.e[4 + (k >> 2)][k & 3];
}

// Catmull-Rom through the bands at position t (0 ... n - 1).
float audioWave(constant AudioSpectrumExtra& x, float t, int n) {
    int i = int(floor(t));
    float f = t - float(i);
    float p0 = audioBand(x, i - 1, n), p1 = audioBand(x, i, n), p2 = audioBand(x, i + 1, n), p3 = audioBand(x, i + 2, n);
    float v = 0.5 * ((2.0 * p1) + (-p0 + p2) * f + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * f * f
                     + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * f * f * f);
    return max(v, 0.0);
}

fragment float4 fragment_AudioSpectrum(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant AudioSpectrumExtra& x [[buffer(1)]]
) {
    float aspect = u.viewport.x / max(u.viewport.y, 1e-6);
    float pixel = 1.0 / max(u.viewport.y, 1.0);
    float2 p = float2(in.uv.x * aspect, in.uv.y);
    int n = clamp(int(x.e[0].y), 1, 64);
    float barWidth = x.e[0].z, roundness = x.e[0].w;
    bool mirror = x.e[1].x > 0.5;
    float gain = x.e[1].y, floorFrac = x.e[1].z, glow = x.e[1].w;
    float2 center = float2(x.e[3].x * aspect, x.e[3].y);
    float W = x.e[3].z * aspect, H = x.e[3].w;
    float left = center.x - W * 0.5;
    float slotW = W / float(n);
    float xl = p.x - left;
    float sd = 1e5;
    float barFrac = 0.0, along = 0.0;
    if (x.e[0].x < 0.5) {
        // Bars: the bar of this slot and its two neighbours, so a bar edge and a halo cross a slot border cleanly.
        int slot = clamp(int(floor(xl / slotW)), 0, n - 1);
        float bw = slotW * barWidth;
        for (int d = -1; d <= 1; d++) {
            int j = slot + d;
            if (j < 0 || j >= n) { continue; }
            float frac = clamp(max(floorFrac, audioBand(x, j, n) * gain), 0.0, 1.0);
            float h = frac * H;
            float2 half2 = float2(bw * 0.5, h * 0.5);
            float midY = mirror ? center.y : center.y - h * 0.5;
            float r = roundness * min(half2.x, half2.y);
            float2 c = float2(left + (float(j) + 0.5) * slotW, midY);
            float barSD = sdRoundedBox(p - c, half2 - r) - r;
            if (barSD < sd) {
                sd = barSD;
                barFrac = frac;
                // 0 at the bar's root (the centre line when mirrored), 1 at its tip.
                along = mirror ? abs(p.y - center.y) / max(h * 0.5, 1e-6) : (center.y - p.y) / max(h, 1e-6);
            }
        }
    } else {
        // Wave: a filled envelope through the bands, mirrored about the center line when `mirror` is set.
        float t = clamp(xl / max(W, 1e-6), 0.0, 1.0) * float(max(n - 1, 1));
        float frac = clamp(max(floorFrac, audioWave(x, t, n) * gain), 0.0, 1.0);
        float dt = (slotW * 0.5) / max(slotW, 1e-6);
        float fa = clamp(max(floorFrac, audioWave(x, clamp(t - dt, 0.0, float(n - 1)), n) * gain), 0.0, 1.0);
        float fb = clamp(max(floorFrac, audioWave(x, clamp(t + dt, 0.0, float(n - 1)), n) * gain), 0.0, 1.0);
        float slope = (fb - fa) * H * (mirror ? 0.5 : 1.0) / max(slotW, 1e-6);
        float h = frac * H;
        float top = mirror ? center.y - h * 0.5 : center.y - h;
        float bottom = mirror ? center.y + h * 0.5 : center.y;
        float sdY = max(top - p.y, p.y - bottom) / sqrt(1.0 + slope * slope);
        float sdX = max(-xl, xl - W);
        sd = max(sdY, sdX);
    }
    float mask = 1.0 - smoothstep(-pixel * 0.5, pixel * 0.5, sd);
    float halo = glow * exp(-max(sd, 0.0) / 0.015);
    float alpha = clamp(max(mask, halo), 0.0, 1.0);
    float3 rgb = x.e[2].rgb;
    if (x.e[22].x > 0.5 && x.e[0].x < 0.5) {
        // Tips (bars only): the outer `length` of a bar shades from its colour through tip colour 1 to tip colour 2 at
        // the tip. Colour 1 comes in as the bar passes `threshold` of the full height, colour 2 halfway from there to
        // the top, so short bars stay plain and only tall ones take the stops.
        float th = x.e[22].y, len = max(x.e[22].z, 1e-3);
        float a1 = smoothstep(th, th + 0.12, barFrac);
        float th2 = th + (1.0 - th) * 0.5;
        float a2 = smoothstep(th2, th2 + 0.12, barFrac);
        float g = saturate((saturate(along) - (1.0 - len)) / len);
        if (x.e[22].w > 0.5) {
            // Tips only: draw just the coloured part (colour 1 to colour 2), to lay over bars styled by other layers.
            rgb = mix(x.e[20].rgb, x.e[21].rgb, saturate(g * 2.0 - 1.0) * a2);
            alpha = mask * a1 * saturate(g * 2.0);
        } else {
            float3 c1 = mix(rgb, x.e[20].rgb, a1);
            float3 c2 = mix(c1, x.e[21].rgb, a2);
            rgb = g < 0.5 ? mix(rgb, c1, g * 2.0) : mix(c1, c2, g * 2.0 - 1.0);
        }
    }
    return writeLayer(toPremul(straightColor(rgb, x.e[2].a * alpha)));
}

float sdRoundedBox(float2 p, float2 b) {
    float2 q = abs(p) - b;
    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0);
}

// ── Glass (kit/effects/glass.ts, flat analytic path) ─────────────────────────────────────────
// Buffer(0) ShaderUniforms:
//   color = tintColor; p0 = center.xy (authored), scale, rotation
//   p1 = refraction, edgeSoftness, thickness (prop * 0.5), aberration
//   p2 = innerZoom, shape radius, fresnel, highlight
//   p3 = shape kind (0 circleSDF, 1 roundedRectSDF), cutout, tintIntensity, lightAngle
// Buffer(1) GlassExtra (group 0 binding 1, see BindSlot.extendedUniforms).
// Mode 0 draws the analytic field. Mode 1 samples a flat SVG .bin. Mode 2 raymarches an
// extruded SVG field (svgExtrude3D). A 3D shape with no .bin still falls back to the circle.

struct GlassExtra {
    float4 highlightColor;  // rgb
    float4 fresnelColor;    // rgb, darken (w)
    float4 params;          // blur, highlightSoftness, fresnelSoftness, tintPreserveLuminosity
    float4 shape;           // shape height, shape rounding, shape rotation, has frost texture
    float4 march;           // mode (0 analytic, 1 flat SVG, 2 extrude), halfDepth, bevel, rBound
    float4 rot0;            // cos/sin rotX, cos/sin rotY
    float4 rot1;            // cos/sin rotZ, field span (sdfUV) for the gradient texel
};

constant float kGlassDegToRad = 0.017453292519943295;
// glass.ts INV_HLEN_GLASS: lx²+ly²=1, hlz=2 → hLen = sqrt(5).
constant float kInvHLenGlass = 0.4472135954999579;

float2 glassSdfSpaceUV(float2 center, float scale, float rotation, float2 uv, float aspect) {
    // `center` is the authored position. glass.ts receives (x, 1 - y) and flips it back.
    float dxAc = (uv.x - center.x) * aspect;
    float dy = uv.y - center.y;
    float rotRad = rotation * kGlassDegToRad;
    float cosR = cos(rotRad);
    float sinR = sin(rotRad);
    float rdx = dxAc * cosR + dy * sinR;
    float rdy = dy * cosR - dxAc * sinR;
    return float2(rdx / scale + 0.5, rdy / scale + 0.5);
}

float glassRoundedRectSdf(float dx, float dy, float width, float height, float rounding) {
    float qx = abs(dx) - width + rounding;
    float qy = abs(dy) - height + rounding;
    float mqx = max(qx, 0.0);
    float mqy = max(qy, 0.0);
    float outerDist = sqrt(mqx * mqx + mqy * mqy);
    float innerDist = min(max(qx, qy), 0.0);
    return outerDist + innerDist - rounding;
}

// buildAnalyticSdfFn (kit/sdf.ts) for circleSDF and roundedRectSDF.
float glassAnalyticSdf(float2 uv, float kind, float radius, float height, float rounding, float rotation) {
    float dx = uv.x - 0.5;
    float dy = uv.y - 0.5;
    float rotRad = rotation * kGlassDegToRad;
    float cosR = cos(rotRad);
    float sinR = sin(rotRad);
    float rdx = dx * cosR + dy * sinR;
    float rdy = dy * cosR - dx * sinR;
    if (kind > 0.5) {
        return glassRoundedRectSdf(rdx, rdy, radius, height, rounding);
    }
    return sqrt(rdx * rdx + rdy * rdy) - radius;
}

float glassRefrStrength(float sdf, float thickness, float volumetric) {
    float thicknessRange = max(thickness * 0.3, 0.005);
    float depthNorm = clamp(sdf * -1.0 / thicknessRange, 0.0, 1.0);
    float vol = smoothstep(0.0, 1.0, depthNorm);
    float flat = (1.0 - depthNorm) * (1.0 - depthNorm);
    return volumetric > 0.5 ? vol : flat;
}

struct GlassLensUVs {
    float2 lensUV;
    float2 rUV;
    float2 bUV;
};

GlassLensUVs glassLensUVs(
    float2 uv, float2 center, float sdfRaw, float scale, float gradX, float gradY,
    float refraction, float innerZoom, float thickness, float aberration, float aspect, float volumetric
) {
    float sdf = sdfRaw / scale;
    float refrStrength = glassRefrStrength(sdf, thickness, volumetric);
    float refrScale = refraction * 0.15;
    float slopeLen = max(sqrt(gradX * gradX + gradY * gradY), 0.0001);
    float slopeScale = min(1.0, 12.0 / slopeLen);
    float offsetX = gradX * slopeScale * -1.0 * refrScale * refrStrength / aspect;
    float offsetY = gradY * slopeScale * -1.0 * refrScale * refrStrength;
    float zoomedX = center.x + (uv.x - center.x) / innerZoom;
    float zoomedY = center.y + (uv.y - center.y) / innerZoom;
    float lensX = zoomedX + offsetX;
    float lensY = zoomedY + offsetY;
    float chrScale = aberration * 0.06;
    float chrOffX = offsetX * chrScale;
    float chrOffY = offsetY * chrScale;
    GlassLensUVs out;
    out.lensUV = float2(lensX, lensY);
    out.rUV = float2(lensX + chrOffX, lensY + chrOffY);
    out.bUV = float2(lensX - chrOffX, lensY - chrOffY);
    return out;
}

float3 glassTint(float3 rgb, float3 tintColor, float tintIntensity, float preserveLum) {
    float3 lumWeights = float3(0.299, 0.587, 0.114);
    float origLum = dot(rgb, lumWeights);
    float3 tinted = mix(rgb, tintColor, tintIntensity);
    float tintedLum = dot(tinted, lumWeights);
    float3 lumPreserved = tinted * (origLum / max(tintedLum, 0.0001));
    float preserveFactor = preserveLum > 0.5 ? 1.0 : 0.0;
    return mix(tinted, lumPreserved, preserveFactor);
}

float glassBorderHighlight(float sdf, float edgeSoftness, float pxH, float gradX, float gradY, float lightAngle, float highlight, float pixelScale) {
    float sharp = max(edgeSoftness * 0.5, 0.001);
    float w2 = max(sharp * 0.0625, pxH * 1.5);
    // The ring is one canvas pixel wide (pxH is a render pixel), so its brightness does not halve at 2x.
    float sdfOuter = sdf - pxH * pixelScale;
    float rb2base = clamp(sdfOuter * -1.0 / w2, 0.0, 1.0) - clamp(sdf * -1.0 / w2, 0.0, 1.0);
    float lx = cos(lightAngle * kGlassDegToRad);
    float ly = sin(lightAngle * kGlassDegToRad);
    float normalDotLight = gradX * lx + gradY * ly;
    float lightFacing = clamp(normalDotLight * 0.5 + 0.5, 0.0, 1.0);
    return rb2base * lightFacing * highlight;
}

float glassSpecular(float gradX, float gradY, float lightAngle, float highlight, float highlightSoftness, float refrStrength, float volumetric) {
    float lx = cos(lightAngle * kGlassDegToRad);
    float ly = sin(lightAngle * kGlassDegToRad);
    // glass.ts scales the flat shape normal with nz 2. A marched surface gives the true slope, so nz is 1.
    float nz = volumetric > 0.5 ? 1.0 : 2.0;
    float nLen = sqrt(gradX * gradX + gradY * gradY + nz * nz);
    float nx = gradX / nLen;
    float ny = gradY / nLen;
    float nnz = nz / nLen;
    float nDotH = nx * (lx * kInvHLenGlass) + ny * (ly * kInvHLenGlass) + nnz * (2.0 * kInvHLenGlass);
    float shininess = exp2(8.0 - highlightSoftness * 7.0);
    return pow(clamp(nDotH, 0.0, 1.0), shininess) * highlight * refrStrength;
}

float glassFresnelRim(float sdf, float gradX, float gradY, float fresnel, float fresnelSoftness, float rb1, float volumetric) {
    float slopeSq = gradX * gradX + gradY * gradY;
    float cosView = 1.0 / sqrt(slopeSq + 1.0);
    float exponent = mix(6.0, 1.5, clamp(fresnelSoftness, 0.0, 1.0));
    float volRim = pow(1.0 - cosView, exponent) * fresnel * 2.0 * rb1;
    float fresnelWidth = max(fresnelSoftness * 0.06, 0.001);
    float fresnelDepth = clamp(sdf * -1.0 / fresnelWidth, 0.0, 1.0);
    float flatRim = (1.0 - fresnelDepth) * (1.0 - fresnelDepth) * fresnel * rb1;
    return volumetric > 0.5 ? volRim : flatRim;
}

float4 glassComposite(
    float4 baseColor, float4 blurred, float sdfRaw, float scale, float gradX, float gradY, float2 viewportSize,
    float edgeSoftness, float lightAngle, float highlight, float3 highlightColor, float highlightSoftness,
    float fresnel, float3 fresnelColor, float fresnelSoftness, float thickness,
    float3 tintColor, float tintIntensity, float tintPreserveLuminosity, float cutout, float volumetric,
    float pixelScale, float darken, bool layer, float coverage
) {
    float sharp = max(edgeSoftness * 0.5, 0.001);
    float pxH = 1.0 / viewportSize.y;
    float sdf = sdfRaw / scale;
    float w1 = max(sharp * 0.03125, pxH * 1.5);
    float rb1 = clamp(sdf * -1.0 / w1, 0.0, 1.0);
    float refrStrength = glassRefrStrength(sdf, thickness, volumetric);
    float rb2 = glassBorderHighlight(sdf, edgeSoftness, pxH, gradX, gradY, lightAngle, highlight, pixelScale);
    // darken multiplies the tinted colour (linear), so the glass is darker than the backdrop at every pixel,
    // also under a very bright one. The highlight, specular and rim are added after it.
    float3 tintedRgb = glassTint(blurred.rgb, tintColor, tintIntensity, tintPreserveLuminosity) * (1.0 - clamp(darken, 0.0, 1.0));
    float specGlint = glassSpecular(gradX, gradY, lightAngle, highlight, highlightSoftness, refrStrength, volumetric);
    float fresnelRim = glassFresnelRim(sdf, gradX, gradY, fresnel, fresnelSoftness, rb1, volumetric);
    float3 lit = tintedRgb + highlightColor * rb2 + highlightColor * specGlint + fresnelColor * fresnelRim;
    float4 lighting = float4(lit, blurred.a + rb2);
    // `coverage` is the silhouette coverage of the pixel (1 for the flat paths, whose rb1 ramp already
    // anti-aliases the edge).
    float transition = smoothstep(0.0, 1.0, rb1) * coverage;
    // Layer mode: the glass's own pixels with the shape coverage as alpha. Filters run on this layer and
    // fragment_GlassOver puts it on the backdrop (mix by coverage), so a filter never touches the backdrop.
    // The result is straight colour: glassShade converts it to a premultiplied layer.
    if (layer) { return float4(lit, transition); }
    float4 composited = mix(baseColor, lighting, transition);
    float cutoutAlpha = cutout > 0.5 ? transition : 1.0;
    return float4(composited.rgb, composited.a * cutoutAlpha);
}

// I-VEC-LIVE: function constant 0 selects how Glass measures its shape. false (also when the host sets nothing):
// the sampled field at texture(2). true: the live outline of an SVG at buffer(2...4), measured by outlineDistance.
// Each variant binds only its own arguments (function_constant on the entry arguments and on the helper parameters).
constant bool kGlassVectorShapeSet [[function_constant(0)]];
constant bool kGlassVectorShape = is_function_constant_defined(kGlassVectorShapeSet) ? kGlassVectorShapeSet : false;
constant bool kGlassFieldTexture = !kGlassVectorShape;

// The outline buffers of one VectorShapeBuffers (valid only when kGlassVectorShape).
struct GlassOutline {
    constant OutlineInfo* info;
    device const GridCell* cells;
    device const float4* cellSegments;
};

// `exactBand`: (outside, inside) distances up to which the caller needs the exact value and normal (see outlineDistance).
OutlineHit glassOutlineHit(GlassOutline outline, float2 uv, float2 exactBand) {
    return outlineDistance(uv, *outline.info, outline.cells, outline.cellSegments, exactBand);
}

// Explicit LOD so the march can sample inside a data-dependent loop. The outline is not clamped to the unit
// square: outside it `outlineDistance` gives a positive lower bound that grows with the distance (safe to march).
float glassReadSdf(texture2d<float> sdfTex [[function_constant(kGlassFieldTexture)]], GlassOutline outline, sampler samp, float2 uv, float2 exactBand) {
    if (kGlassVectorShape) {
        return glassOutlineHit(outline, uv, exactBand).distance;
    }
    return sdfTex.sample(samp, clamp(uv, float2(0.0), float2(1.0)), level(0.0)).r;
}

float3 glassRotateZXY(float3 v, float4 rot0, float4 rot1) {
    float cx = rot0.x;
    float sx = rot0.y;
    float cy = rot0.z;
    float sy = rot0.w;
    float cz = rot1.x;
    float sz = rot1.y;
    float x1 = v.x * cy + v.z * sy;
    float z1 = v.z * cy - v.x * sy;
    float y2 = v.y * cx - z1 * sx;
    float z2 = v.y * sx + z1 * cx;
    float x3 = x1 * cz - y2 * sz;
    float y3 = x1 * sz + y2 * cz;
    return float3(x3, y3, z2);
}

// svgExtrude3D: 2D field extruded on z, then rounded by the bevel (sdf3d.ts).
float glassExtrudeSdf(float3 p, texture2d<float> sdfTex [[function_constant(kGlassFieldTexture)]], GlassOutline outline, sampler samp, float halfDepth, float bevel, float2 band) {
    float field2d = glassReadSdf(sdfTex, outline, samp, float2(p.x + 0.5, 0.5 - p.y), band);
    float d2 = field2d + bevel;
    float wz = abs(p.z) - halfDepth + bevel;
    float inner = min(max(d2, wz), 0.0);
    float outer = length(float2(max(d2, 0.0), max(wz, 0.0)));
    return inner + outer - bevel;
}

// Field texel in sdfUV units, as the web picks it (sdf3d.ts resolveActiveFieldRes): the active field
// is the smallest bucket with at least one texel per device pixel along the shape span, capped at
// the 1536 desktop allocation. The web bakes its refraction gradient from a B-spline over this
// texel grid, so the gradient is local to about two texels.
float glassFieldTexel(float spanMax, float scale, float viewportH) {
    float target = spanMax * scale * viewportH;
    float res = 1536.0;
    const float buckets[10] = {256.0, 320.0, 384.0, 512.0, 640.0, 768.0, 896.0, 1024.0, 1280.0, 1536.0};
    for (int i = 0; i < 10; i++) {
        if (buckets[i] >= target) { res = buckets[i]; break; }
    }
    return spanMax / res;
}

// Rotated-grid offsets (render pixels) of the silhouette coverage rays. With the centre ray they give 5 levels.
constant float2 kGlassEdgeTaps[4] = {
    float2(0.125, 0.375), float2(-0.375, 0.125), float2(-0.125, -0.375), float2(0.375, -0.125)
};

// One march result. `field`: outside = min distance, inside = -half chord (the thickness the refraction
// strength and the edge fade read). `pos`: the front-surface hit in the screen frame (x right, y up,
// z away from the viewer), or a point just behind the shape on a miss. The surface normal comes from
// the positions of neighbouring rays, never from the thickness: thickness is the same seen from the
// front and from the back, so its gradient cannot tell which face looks at the viewer.
// `clearance`: the deepest the centre ray went into the solid (0 for a miss). The field is 1-Lipschitz, so every point
// within `clearance` of that point is inside too (the coverage taps use it, vector shapes only).
struct GlassHit {
    float field;
    float3 pos;
    float clearance;
};

// Steps of the root refinement inside an entry or exit bracket (glassMarchField).
constant int kGlassRefineSteps = 4;

// First-lobe march. Camera distance `g.rot1.w` > 0 gives a pinhole camera that sits on the screen z
// axis and looks at the shape centre, with rays that cross the z = 0 plane where the orthographic ray
// would (so the silhouette scale at the shape centre does not change). 0 gives the orthographic ray.
// `needsExit` false skips the walk through the solid and the exit crossing: the hit then has `pos` (the entry) only, and
// `field` is not the half chord. The two gradient rays and the coverage taps read only `pos` and the sign of `field`.
GlassHit glassMarchField(float2 fuv, texture2d<float> sdfTex [[function_constant(kGlassFieldTexture)]], GlassOutline outline, sampler samp, constant GlassExtra& g, bool needsExit, float2 band) {
    float halfDepth = g.march.y;
    float bevel = g.march.z;
    float rBound = g.march.w;
    // sdf3d.ts buildRaymarchedFieldFn: steps = clamp(rBound * 220, 96, 384). Deep extrusions seen at
    // grazing angles need the room; the early-outs keep every other ray short.
    int steps = int(clamp(rBound * 220.0, 96.0, 384.0));
    float camDist = g.rot1.w;
    float2 pxy = float2(fuv.x - 0.5, 0.5 - fuv.y);
    float3 oS = camDist > 0.01 ? float3(0.0, 0.0, -camDist) : float3(pxy, -1.2);
    float3 dS = camDist > 0.01 ? normalize(float3(pxy, camDist)) : float3(0.0, 0.0, 1.0);
    float3 ro = glassRotateZXY(oS, g.rot0, g.rot1);
    float3 rd = glassRotateZXY(dS, g.rot0, g.rot1);
    float b = dot(ro, rd);
    float perp = sqrt(max(dot(ro, ro) - b * b, 0.0));
    if (perp > rBound + 0.02) {
        return GlassHit{perp - rBound, oS + dS * (-b + 0.4), 0.0};
    }
    float halfSpan = sqrt(max(rBound * rBound - perp * perp, 0.0));
    float tStart = max(-b - halfSpan, 0.0);
    float tEnd = -b + halfSpan + 0.01;
    float t = tStart;
    float tPrev = tStart;
    // The extrude distance at tPrev (the bracket ends below reuse the values the march already has).
    float dPrev = 0.0;
    float dHit = 0.0;
    float minD = 10.0;
    bool hit = false;
    for (int i = 0; i < steps; i++) {
        float dd = glassExtrudeSdf(ro + rd * t, sdfTex, outline, samp, halfDepth, bevel, band);
        minD = min(minD, dd);
        if (i == 0) {
            dPrev = dd;
        }
        if (dd < 0.0) {
            hit = true;
            dHit = dd;
            break;
        }
        if (t > tEnd) {
            break;
        }
        tPrev = t;
        dPrev = dd;
        t = t + max(dd, 0.002);
    }
    if (!hit) {
        return GlassHit{minD, oS + dS * (tEnd + 0.4), 0.0};
    }
    // Bisection narrows the entry bracket, then one secant step through its field values finds the zero crossing
    // (v5). Bisection alone leaves bracket/1024 of error, which differentiates into per-texel normal noise.
    float eLo = tPrev;
    float eHi = t;
    float dLo = dPrev;
    float dHi = dHit;
    if (!kGlassVectorShape) {
        // The sampled field: bisection (the same pixels as before vector shapes).
        for (int i = 0; i < 10; i++) {
            float mid = (eLo + eHi) * 0.5;
            float dm = glassExtrudeSdf(ro + rd * mid, sdfTex, outline, samp, halfDepth, bevel, band);
            if (dm > 0.0) {
                eLo = mid;
                dLo = dm;
            } else {
                eHi = mid;
                dHi = dm;
            }
        }
    } else
    {
        // Illinois (regula falsi that halves the value of an end kept twice): superlinear, and the sign change stays in
        // [eLo, eHi]. wLo and wHi are the weighted values the secant reads; dLo and dHi stay the true ones.
        float wLo = dLo;
        float wHi = dHi;
        int kept = 0;
        for (int i = 0; i < kGlassRefineSteps; i++) {
            float tm = (eLo * wHi - eHi * wLo) / min(wHi - wLo, -0.000000001);
            float dm = glassExtrudeSdf(ro + rd * tm, sdfTex, outline, samp, halfDepth, bevel, band);
            if (dm > 0.0) {
                eLo = tm;
                dLo = dm;
                wLo = dm;
                if (kept == -1) { wHi *= 0.5; }
                kept = -1;
            } else {
                eHi = tm;
                dHi = dm;
                wHi = dm;
                if (kept == 1) { wLo *= 0.5; }
                kept = 1;
            }
        }
    }
    float tEnter = eLo + (eHi - eLo) * clamp(dLo / max(dLo - dHi, 0.000000001), 0.0, 1.0);
    if (!needsExit) {
        return GlassHit{-0.0001, oS + dS * tEnter, 0.0};
    }
    float sInPrev = eHi;
    float gPrev = dHi;
    float sIn = eHi + 0.002;
    float gOut = 0.0;
    bool outKnown = false;
    float deepest = 0.0;
    for (int i = 0; i < steps; i++) {
        float dd = glassExtrudeSdf(ro + rd * sIn, sdfTex, outline, samp, halfDepth, bevel, band);
        if (dd >= 0.0) {
            gOut = dd;
            outKnown = true;
            break;
        }
        deepest = max(deepest, -dd);
        sInPrev = sIn;
        gPrev = dd;
        sIn = sIn + max(-dd, 0.002);
        if (sIn > tEnd) {
            break;
        }
    }
    float fLo = sInPrev;
    float fHi = sIn;
    float gLo = gPrev;
    float gHi = outKnown ? gOut : glassExtrudeSdf(ro + rd * fHi, sdfTex, outline, samp, halfDepth, bevel, band);
    if (!kGlassVectorShape) {
        for (int i = 0; i < 10; i++) {
            float mid = (fLo + fHi) * 0.5;
            float dm = glassExtrudeSdf(ro + rd * mid, sdfTex, outline, samp, halfDepth, bevel, band);
            if (dm < 0.0) {
                fLo = mid;
                gLo = dm;
            } else {
                fHi = mid;
                gHi = dm;
            }
        }
    } else
    {
        // The same refinement for the exit bracket (fLo inside, fHi outside).
        float wLo = gLo;
        float wHi = gHi;
        int kept = 0;
        for (int i = 0; i < kGlassRefineSteps; i++) {
            float tm = (fLo * wHi - fHi * wLo) / max(wHi - wLo, 0.000000001);
            float dm = glassExtrudeSdf(ro + rd * tm, sdfTex, outline, samp, halfDepth, bevel, band);
            if (dm < 0.0) {
                fLo = tm;
                gLo = dm;
                wLo = dm;
                if (kept == -1) { wHi *= 0.5; }
                kept = -1;
            } else {
                fHi = tm;
                gHi = dm;
                wHi = dm;
                if (kept == 1) { wLo *= 0.5; }
                kept = 1;
            }
        }
    }
    // Secant through the exit bracket (fLo inside, fHi outside), as for the entry.
    float tExit = fLo + (fHi - fLo) * clamp(gLo / min(gLo - gHi, -0.000000001), 0.0, 1.0);
    return GlassHit{-max(tExit - tEnter, 0.0) * 0.5, oS + dS * tEnter, deepest};
}

// The depth below the surface (field units) beyond which flat Glass (mode 1) reads neither the distance nor the normal:
// every ramp that reads the distance (the edge ramp rb1, the refraction strength, the border highlight, the fresnel
// rim) has clamped to its end by then, and the specular and refraction terms are multiplied by a ramp that is 0.
// The widths are the ones glassLensUVs and glassComposite compute from the same uniforms.
float glassFlatBand(constant ShaderUniforms& u, constant GlassExtra& g, float scale) {
    float sharp = max(u.p1.y * 0.5, 0.001);
    float pxH = 1.0 / u.viewport.y;
    float w1 = max(sharp * 0.03125, pxH * 1.5);
    float w2 = max(sharp * 0.0625, pxH * 1.5) + pxH * u.frame.x;
    float thicknessRange = max(u.p1.z * 0.3, 0.005);
    float fresnel = max(g.params.z * 0.06, 0.001);
    return max(max(w1, w2), max(thicknessRange, fresnel)) * scale * 1.05;
}

Premul glassShade(
    FSIn in,
    constant ShaderUniforms& u,
    constant GlassExtra& g,
    layer2d child,
    layer2d frost,
    texture2d<float> sdfField [[function_constant(kGlassFieldTexture)]],
    GlassOutline outline,
    sampler samp,
    bool layer
) {
    float2 uv = in.uv;
    float aspect = u.aspect;
    float2 center = u.p0.xy;
    float scale = u.p0.z;
    float mode = g.march.x;
    float volumetric = mode > 1.5 ? 1.0 : 0.0;
    float kind = u.p3.x;
    float radius = u.p2.y;

    float2 sdfUV = glassSdfSpaceUV(center, scale, u.p0.w, uv, aspect);
    // One render pixel in field units.
    float pxField = 1.0 / max(u.viewport.y * scale, 1e-6);
    // Exact bands for a vector shape (I-VEC-LIVE, outlineDistance): a sample farther from the outline than its band gets
    // the lower bound of its grid cell, with the right sign.
    // March band: a ray hits the side wall and the bevel where the field is in [-bevel, 0], and a cap where the field is
    // below 0; below -bevel the extrude distance does not read the field except as a step bound, so the sign is
    // enough there. The margin (2 px) keeps the 1.5 px miss test on exact values.
    float2 marchBand = float2(2.0 * pxField, g.march.z + 2.0 * pxField);
    float sdfRaw;
    float gradX;
    float gradY;
    // Outside the shape the composite is the backdrop unchanged (transition = 0), so skip the
    // gradients, the frost read and the lighting. A cutout glass leaves nothing outside.
    // A cutout glass leaves nothing outside: the empty layer is what the straight colour with alpha 0 was.
    Premul outside = u.p3.y > 0.5 ? clearLayer() : sampleLayer(child, samp, uv);
    float coverage = 1.0;
    float2 shadeUV = uv;
    if (mode > 1.5) {
        GlassHit hit0 = glassMarchField(sdfUV, sdfField, outline, samp, g, true, marchBand);
        // The thickness ramp (rb1) does not anti-alias a marched silhouette: seen face-on, the chord jumps
        // from 0 to the full depth inside one pixel, so one ray per pixel gave a stair-stepped edge. Near
        // the shape, 4 rotated-grid rays and the centre ray measure the pixel's coverage. A pixel more than
        // 1.5 px outside (the miss distance of the centre ray) keeps the single cheap ray.
        if (hit0.field >= 1.5 * pxField) { return layer ? clearLayer() : outside; }
        int hits = hit0.field < 0.0 ? 1 : 0;
        float2 shadeSdf = sdfUV;
        GlassHit shadeHit = hit0;
        // A centre ray that went deep into a vector shape (exact distance, 1-Lipschitz) has all four taps inside: the
        // taps are at most 0.4 px from it, and the clearance is more than 4 px (a perspective camera widens the tap
        // offset at depth, which the margin covers). They would all hit, so skip them. A sampled field is not exact.
        bool taps = !(kGlassVectorShape && hits == 1 && hit0.clearance > 4.0 * pxField);
        if (!taps) { hits = 5; }
        for (int k = 0; k < (taps ? 4 : 0); k++) {
            float2 tapUV = uv + kGlassEdgeTaps[k] / u.viewport;
            float2 tapSdf = glassSdfSpaceUV(center, scale, u.p0.w, tapUV, aspect);
            // A tap only has to say whether it hits: the walk through the solid is for the one that shades the pixel.
            GlassHit tap = glassMarchField(tapSdf, sdfField, outline, samp, g, false, marchBand);
            if (tap.field < 0.0) {
                // A pixel whose centre misses is shaded from its first covered tap.
                if (hits == 0) {
                    shadeHit = glassMarchField(tapSdf, sdfField, outline, samp, g, true, marchBand);
                    shadeSdf = tapSdf;
                    shadeUV = tapUV;
                }
                hits += 1;
            }
        }
        if (hits == 0) { return layer ? clearLayer() : outside; }
        coverage = float(hits) / 5.0;
        hit0 = shadeHit;
        sdfUV = shadeSdf;
        sdfRaw = hit0.field;
        // The web bakes the gradient of its field texture (cubic B-spline, about two texels wide).
        // A forward difference over one field texel has the same footprint (0.5 px shift, measured
        // 0.03 to 0.05 levels from the web; central cost 2 more marches). The old fixed
        // 0.01 step was 10 to 17 px wide: it smeared refraction across slab edges and doubled them.
        float texel = glassFieldTexel(g.rot1.z, scale, u.viewport.y / max(u.frame.x, 1e-3));
        GlassHit hitX = glassMarchField(sdfUV + float2(texel, 0.0), sdfField, outline, samp, g, false, marchBand);
        GlassHit hitY = glassMarchField(sdfUV + float2(0.0, texel), sdfField, outline, samp, g, false, marchBand);
        // Surface normal from the front-surface positions of the three rays (facing the viewer, which
        // looks along +z). A miss neighbour sits behind the shape, so a silhouette pixel gets a normal
        // that points out of the shape. gradX/gradY are the slope (n.xy / -n.z) in the y-down field
        // frame the lighting reads, as the old thickness gradient was.
        float3 nrm = cross(hitX.pos - hit0.pos, hitY.pos - hit0.pos);
        float nrmLen = length(nrm);
        nrm = nrmLen > 1e-12 ? nrm / nrmLen : float3(0.0, 0.0, -1.0);
        if (nrm.z > 0.0) { nrm = -nrm; }
        float nrmZ = max(-nrm.z, 0.03);
        float2 slope = float2(nrm.x, -nrm.y) / nrmZ;
        float slopeMax = length(slope);
        slope *= slopeMax > 24.0 ? 24.0 / slopeMax : 1.0;
        gradX = slope.x;
        gradY = slope.y;
    } else if (mode > 0.5) {
        if (kGlassVectorShape) {
            // The unit outward normal is the gradient of the distance: no finite difference.
            OutlineHit hit = glassOutlineHit(outline, sdfUV, float2(0.0, glassFlatBand(u, g, scale)));
            sdfRaw = hit.distance;
            if (sdfRaw >= 0.0) { return layer ? clearLayer() : outside; }
            gradX = hit.normal.x;
            gradY = hit.normal.y;
        } else {
            sdfRaw = glassReadSdf(sdfField, outline, samp, sdfUV, float2(0.0));
            if (sdfRaw >= 0.0) { return layer ? clearLayer() : outside; }
            float sdfX = glassReadSdf(sdfField, outline, samp, sdfUV + float2(0.01, 0.0), float2(0.0));
            float sdfY = glassReadSdf(sdfField, outline, samp, sdfUV + float2(0.0, 0.01), float2(0.0));
            gradX = (sdfX - sdfRaw) / 0.01;
            gradY = (sdfY - sdfRaw) / 0.01;
        }
    } else {
        sdfRaw = glassAnalyticSdf(sdfUV, kind, radius, g.shape.x, g.shape.y, g.shape.z);
        if (sdfRaw >= 0.0) { return layer ? clearLayer() : outside; }
        float sdfX = glassAnalyticSdf(sdfUV + float2(0.01, 0.0), kind, radius, g.shape.x, g.shape.y, g.shape.z);
        float sdfY = glassAnalyticSdf(sdfUV + float2(0.0, 0.01), kind, radius, g.shape.x, g.shape.y, g.shape.z);
        gradX = (sdfX - sdfRaw) / 0.01;
        gradY = (sdfY - sdfRaw) / 0.01;
    }

    GlassLensUVs lens = glassLensUVs(
        shadeUV, center, sdfRaw, scale, gradX, gradY,
        u.p1.x, u.p2.x, u.p1.z, u.p1.w, aspect, volumetric
    );

    bool blurEnabled = g.params.x > 0.0 && g.shape.w > 0.5;
    bool aberrationEnabled = u.p1.w > 0.0;
    // The taps filter premultiplied values as they are; the lighting maths below runs on straight colour.
    Premul blurred;
    if (blurEnabled) {
        // Compute path: the frost texture is the 1024x640 Gaussian, sampled at canvas UV.
        if (aberrationEnabled) {
            Premul fr = sampleLayer(frost, samp, lens.rUV);
            Premul fg = sampleLayer(frost, samp, lens.lensUV);
            Premul fb = sampleLayer(frost, samp, lens.bUV);
            blurred = Premul{float4(fr.c.r, fg.c.g, fb.c.b, fg.c.a)};
        } else {
            blurred = sampleLayer(frost, samp, lens.lensUV);
        }
    } else if (!aberrationEnabled) {
        blurred = sampleLayer(child, samp, lens.lensUV);
    } else {
        Premul cr = sampleLayer(child, samp, lens.rUV);
        Premul cg = sampleLayer(child, samp, lens.lensUV);
        Premul cb = sampleLayer(child, samp, lens.bUV);
        blurred = Premul{float4(cr.c.r, cg.c.g, cb.c.b, cg.c.a)};
    }

    float4 blurredStraight = toStraight(blurred).c;
    float4 baseColor = toStraight(sampleLayer(child, samp, uv)).c;
    float4 composed = glassComposite(
        baseColor, blurredStraight, sdfRaw, scale, gradX, gradY, u.viewport,
        u.p1.y, u.p3.w, u.p2.w, g.highlightColor.rgb, g.params.y,
        u.p2.z, g.fresnelColor.rgb, g.params.z, u.p1.z,
        u.color.rgb, u.p3.z, g.params.w, u.p3.y, volumetric, u.frame.x, g.fresnelColor.w, layer, coverage
    );
    return toPremul(Straight{composed});
}

fragment float4 fragment_Glass(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant GlassExtra& g [[buffer(1)]],
    layer2d child [[texture(0)]],
    layer2d frost [[texture(1)]],
    texture2d<float> sdfField [[texture(2), function_constant(kGlassFieldTexture)]],
    constant OutlineInfo& outlineInfo [[buffer(2), function_constant(kGlassVectorShape)]],
    device const GridCell* outlineCells [[buffer(3), function_constant(kGlassVectorShape)]],
    device const float4* outlineSegments [[buffer(4), function_constant(kGlassVectorShape)]],
    sampler samp [[sampler(0)]]
) {
    GlassOutline outline = GlassOutline{&outlineInfo, outlineCells, outlineSegments};
    return writeLayer(glassShade(in, u, g, child, frost, sdfField, outline, samp, false));
}

// The glass as a layer: lit colour where the shape is, coverage in alpha, nothing outside it (premultiplied).
fragment float4 fragment_GlassLayer(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant GlassExtra& g [[buffer(1)]],
    layer2d child [[texture(0)]],
    layer2d frost [[texture(1)]],
    texture2d<float> sdfField [[texture(2), function_constant(kGlassFieldTexture)]],
    constant OutlineInfo& outlineInfo [[buffer(2), function_constant(kGlassVectorShape)]],
    device const GridCell* outlineCells [[buffer(3), function_constant(kGlassVectorShape)]],
    device const float4* outlineSegments [[buffer(4), function_constant(kGlassVectorShape)]],
    sampler samp [[sampler(0)]]
) {
    GlassOutline outline = GlassOutline{&outlineInfo, outlineCells, outlineSegments};
    return writeLayer(glassShade(in, u, g, child, frost, sdfField, outline, samp, true));
}

// Puts a (filtered) glass layer on its backdrop. p0.x = 1 for a cutout glass: only the shape stays.
fragment float4 fragment_GlassOver(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d backdrop [[texture(0)]],
    layer2d layer [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    float4 base = toStraight(sampleLayer(backdrop, samp, in.uv)).c;
    float4 top = toStraight(sampleLayer(layer, samp, in.uv)).c;
    float alpha = u.p0.x > 0.5 ? top.a : base.a;
    return writeLayer(toPremul(straightColor(mix(base.rgb, top.rgb, top.a), alpha)));
}

// ── LensDistortion (std/effects/lens.ts spectralLens over kit/lensParts.ts) ────────────────
// Stages in order: lensGeometryStmts → spreadAxisStmts → spectralFanStmts → grainOverlayStmts,
// The taps and the result are premultiplied layers. `center` is the authored position (lensParts flips (x, 1 - y)).
// Packing: p0 = center.xy, spread, bias; p1 = angle, perspective, count, dispersion;
// p2 = dispersionShift, dispersionColor, focusCenter, focusEdges; p3 = swirl, noise,
// noiseFrequency, noiseOffset; color = lensBulge, lensCircle, grainMixer, grainOverlay.

// The web caps the fan at 50 taps (LENS_MAX_SAMPLES). A banner fan is 100+ px long, so 24 to 50 taps
// leave a speckled, banded edge. Taps follow the fan length in pixels, up to this cap; past it each tap
// reads a mip level that matches the spacing.
constant float kLensMaxTaps = 64.0;

// valueNoiseStmts: hash21 value noise (0.3183099, 0.3678794, 19.19).
float lensValueNoise(float2 st) {
    float2 fi = floor(st);
    float2 ff = fract(st);
    float2 qa = fract((fi + float2(0.0, 0.0)) * float2(0.3183099, 0.3678794)) + float2(0.1);
    qa = qa + float2(dot(qa, qa + float2(19.19)));
    float ha = fract(qa.x * qa.y);
    float2 qb = fract((fi + float2(1.0, 0.0)) * float2(0.3183099, 0.3678794)) + float2(0.1);
    qb = qb + float2(dot(qb, qb + float2(19.19)));
    float hb = fract(qb.x * qb.y);
    float2 qc = fract((fi + float2(0.0, 1.0)) * float2(0.3183099, 0.3678794)) + float2(0.1);
    qc = qc + float2(dot(qc, qc + float2(19.19)));
    float hc = fract(qc.x * qc.y);
    float2 qd = fract((fi + float2(1.0, 1.0)) * float2(0.3183099, 0.3678794)) + float2(0.1);
    qd = qd + float2(dot(qd, qd + float2(19.19)));
    float hd = fract(qd.x * qd.y);
    float2 uu = ff * ff * (float2(3.0) - 2.0 * ff);
    return mix(mix(ha, hb, uu.x), mix(hc, hd, uu.x), uu.y);
}

fragment float4 fragment_LensDistortion(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    // ── Stage 1: lensGeometry ──
    float2 uv = in.uv;
    float aspect = u.aspect;
    float invAspect = 1.0 / aspect;
    float inradius = 0.5 * min(aspect, 1.0);
    float outradius = 0.5 * length(float2(aspect, 1.0));
    float spread = u.p0.z;
    float reach = 0.7 * pow(spread, 1.3 + 2.7 * spread);
    float2 c = u.p0.xy;
    float2 fromCenter = float2((uv.x - c.x) * aspect, uv.y - c.y);
    float radius = length(fromCenter);
    float lensBulge = u.color.x;
    float lensCircle = u.color.y;

    float bulgeFade = 1.0;
    float2 warped = fromCenter;
    float rSafe = max(radius, 1e-5);
    if (lensBulge != 0.0) {
        float rn = rSafe / inradius;
        float bulgeAmt = abs(lensBulge) * (lensBulge > 0.0 ? 1.4 : 1.2);
        bulgeFade = lensBulge > 0.0 ? 1.0 - smoothstep(1.45, 1.53, rn * bulgeAmt) : 1.0;
        float mapPos = tan(min(rn * bulgeAmt, 1.53)) / tan(bulgeAmt);
        float mapNeg = atan(rn * tan(bulgeAmt)) / bulgeAmt;
        float bulgeScale = (lensBulge > 0.0 ? mapPos : mapNeg) / rn;
        warped = warped * bulgeScale;
    }
    if (lensCircle > 0.0) {
        float wr = length(warped);
        float2 dir = warped / max(wr, 1e-5);
        float2 halfBox = float2(aspect, 1.0) * 0.5;
        float2 boxOff = float2((c.x - 0.5) * aspect, c.y - 0.5);
        float rBox = min(
            (halfBox.x - sign(dir.x) * boxOff.x) / max(abs(dir.x), 1e-4),
            (halfBox.y - sign(dir.y) * boxOff.y) / max(abs(dir.y), 1e-4)
        );
        float band = inradius * mix(0.03, 0.2, 0.5 * (lensBulge + 1.0));
        float over = smoothstep(0.0, 1.0, (wr - (inradius - band)) / band);
        float g = wr + (rBox - inradius) * pow(over, 14.0);
        warped = dir * mix(wr, g, lensCircle);
    }

    float2 baseUV = float2(warped.x * invAspect, warped.y) + c;
    float2 baseDeriv = fwidth(baseUV);
    float edgeAA = clamp(2.0 * max(baseDeriv.x, baseDeriv.y), 0.001, 0.02);
    float2 grainUV = (uv - float2(0.5)) * (0.8 / float2(length(dfdx(uv)), length(dfdy(uv)))) + float2(0.5);

    // ── Stage 2: spreadAxis ──
    float angleRad = u.p1.x * (kPi / 180.0);
    float2 uniformDir = float2(cos(angleRad), sin(angleRad));
    float invInradius = 1.0 / inradius;
    float maxLen = (outradius + reach) * invInradius;
    float radialLen = radius * invInradius;
    float2 radialDir = fromCenter * invInradius * min(1.0, maxLen / max(radialLen, 1e-6));
    float bandProximity = smoothstep(inradius * 0.8, inradius, radius);
    float circleMaxing = bandProximity * lensCircle * lensCircle * lensCircle;
    float2 spreadDir = mix(mix(uniformDir, radialDir, u.p1.y), radialDir, circleMaxing);
    float2 warpedAbs = abs(baseUV - float2(0.5));
    float focusCenter = u.p2.z;
    float inner = mix(1.0, smoothstep(0.0, mix(inradius, outradius, focusCenter), radius), focusCenter);
    float boxDist = max(warpedAbs.x, warpedAbs.y) * 2.0;
    float outer = mix(1.0, 1.0 - min(boxDist, 1.0), u.p2.w);
    float strength = inner * outer * mix(1.0, mix(0.15, 0.03, max(-lensBulge, 0.0)), circleMaxing);
    float2 outside = max(warpedAbs - float2(0.5), float2(0.0));
    float margin = max(reach * length(spreadDir) * (1.0 - lensCircle), edgeAA);
    strength = strength * (1.0 - smoothstep(0.0, margin, length(outside)));
    float2 axis = spreadDir * (reach * strength);
    float noise = u.p3.y;
    if (noise > 0.0) {
        float turnNoise = lensValueNoise(fromCenter * (u.p3.z * 18.0) + float2(u.p3.w * 30.0));
        float turn = (turnNoise - 0.5) * 2.0 * noise;
        float tc = cos(turn);
        float ts = sin(turn);
        axis = float2(tc * axis.x + ts * axis.y, -ts * axis.x + tc * axis.y);
    }
    axis = float2(axis.x * invAspect, axis.y);
    float grainMixer = u.color.z;
    if (grainMixer > 0.0) {
        float grainSeed = lensValueNoise(grainUV);
        float2 jit = fract(grainSeed * float2(157.31, 113.57)) * 2.0 - float2(1.0);
        axis = axis + jit * (0.3 * grainMixer * length(axis));
    }

    // ── Stage 3: spectralFan ──
    float countF = kLensMaxTaps;
    float hueBase = u.p2.y + 0.5;
    float bias = u.p0.w;
    float biasPower = 1.0 + 2.0 * abs(bias);
    bool biasNeg = bias < 0.0;
    float dispShift = u.p2.x;
    float icMask = 1.0 - smoothstep(0.5 * inradius, 1.1 * inradius, radius);
    float dispAmt = u.p1.w * mix(clamp(1.0 + dispShift, 0.0, 1.0), clamp(1.0 - dispShift, 0.0, 1.0), icMask);
    float dispPower = pow(dispAmt, 0.8);
    float warpedRadius = length(warped);
    // L(0.4 * PI) in lensParts.ts.
    float swirlAngle = u.p3.x * 1.2566370614359172 * strength * spread * min(1.0, inradius / max(warpedRadius, 1e-4));
    float texel = max((baseDeriv.x + baseDeriv.y) * 0.5, 1e-6);
    float fanPx = (2.0 * length(axis) + abs(swirlAngle) * warpedRadius) / texel;
    float tapsF = clamp(ceil(fanPx * biasPower) + 1.0, 2.0, countF);
    // One tap per pixel up to the cap. Past it the taps spread out, and each reads the input's mip level
    // that matches the spacing (a box prefilter), so a 300 px fan costs 64 taps and not 300.
    float tapSpacing = max(fanPx * biasPower / max(tapsF - 1.0, 1.0), 1.0);
    float tapLod = log2(tapSpacing);
    float invCount = 1.0 / tapsF;
    float invSpan = 1.0 / max(tapsF - 1.0, 1.0);

    float3 colorSum = float3(0.0);
    float3 weightSum = float3(0.0);
    float coverSum = 0.0;
    uint taps = uint(tapsF);
    for (uint i = 0u; i < taps; i++) {
        float layer = float(i);
        float hue = hueBase + layer * invCount;
        float t0 = layer * invSpan;
        float curved = pow(biasNeg ? 1.0 - t0 : t0, biasPower);
        float spreadT = biasNeg ? 1.0 - curved : curved;
        float fanPos = 1.0 - 2.0 * spreadT;
        float2 tap0 = baseUV + axis * fanPos - c;
        float sa = swirlAngle * fanPos;
        float sc = cos(sa);
        float ss = sin(sa);
        float tx = tap0.x * aspect;
        float2 sampleUV = float2((sc * tx - ss * tap0.y) * invAspect, ss * tx + sc * tap0.y) + c;
        // Edge-extend instead of fading to white: a white frame ring, weighted per channel by the
        // dispersion hues, was a saturated colored border on every banner.
        float4 tapC = sampleLayerLevel(child, samp, sampleUV, tapLod).c;
        float cover = tapC.a;
        float3 hraw = hue * 6.0 + float3(0.0, 4.0, 2.0);
        float3 hmod = hraw - 6.0 * floor(hraw / 6.0);
        float3 hclamped = clamp(abs(hmod - float3(3.0)) - float3(1.0), float3(0.0), float3(1.0));
        float3 hrgb = hclamped * hclamped * (float3(3.0) - 2.0 * hclamped);
        float3 weight = float3(1.0) - dispPower * hrgb;
        colorSum = colorSum + tapC.rgb * weight;
        weightSum = weightSum + weight;
        coverSum = coverSum + cover;
    }
    // Premultiplied accumulation: the dispersion hues split color inside the picture, and the
    // alpha is the plain tap average. The old "over white" ground made a colored halo (a shadow)
    // around every soft or transparent edge.
    float alpha = clamp(coverSum * invCount, 0.0, 1.0);
    float3 premul = min(colorSum / max(weightSum, float3(1e-4)), float3(alpha));
    float4 outColor = float4(premul, alpha) * bulgeFade;

    // ── Stage 4: grainOverlay ──
    float grainOverlay = u.color.w;
    if (grainOverlay > 0.0) {
        float c1 = 0.5403023058681398;   // cos(1)
        float s1 = 0.8414709848078965;   // sin(1)
        float c2 = -0.4161468365471424;  // cos(2)
        float s2 = 0.9092974268256817;   // sin(2)
        float2 gr1 = float2(c1 * grainUV.x - s1 * grainUV.y, s1 * grainUV.x + c1 * grainUV.y) + float2(3.0);
        float2 gr2 = float2(c2 * grainUV.x - s2 * grainUV.y, s2 * grainUV.x + c2 * grainUV.y) + float2(-1.0);
        float gn1 = lensValueNoise(gr1);
        float gn2 = lensValueNoise(gr2);
        float grain = pow(mix(gn1, gn2, 0.5), 1.3);
        float grainV = grain * 2.0 - 1.0;
        float grainStrength = pow(grainOverlay * abs(grainV), 0.8) * outColor.a;
        outColor = float4(mix(outColor.rgb, float3(step(0.0, grainV)) * outColor.a, 0.35 * grainStrength), outColor.a);
    }
    return writeLayer(Premul{outColor});
}

kernel void kernelAlignProbe(device uint* out [[buffer(0)]], constant AlignProbe& probe [[buffer(1)]]) {
    out[0] = (uint)sizeof(AlignProbe);
    constant char* base = (constant char*)&probe;
    out[1] = (uint)((constant char*)&probe.b - base);
    out[2] = (uint)((constant char*)&probe.c - base);
    out[3] = (uint)((constant char*)&probe.d - base);
    out[4] = (uint)((constant char*)&probe.e - base);
    out[5] = as_type<uint>(probe.a);
}

// ── Blur kit (gpu/kit/blur.ts) ───────────────────────────────────────────────────────────────
// WGSL `round` rounds half to even. MSL `round` rounds half away from zero, so these kernels use
// `rint` (round to nearest even under the default rounding mode) for the same tap positions.
// `d.i32(x)` truncates toward zero, like MSL `int(x)`.

constant int kBlurHalfKernel = 24; // DEFAULT_HALF_KERNEL
constant float kBlurPassthrough = 0.5; // PASSTHROUGH_THRESHOLD
constant float kBlurMaxTapSpan = 8.0; // MAX_TAP_SPAN: the widest run (texels) one spread-out fixed-blur tap covers

struct BlurKitParams {
    float inputWidth;
    float inputHeight;
    float computeWidth;
    float computeHeight;
    float radius;      // variable blur: radius in input pixels
    float jitter;      // variable blur: tap-comb dither 0–1
    float scaleY;      // variable blur V: inputHeight / computeHeight
    float threshold;   // bloom extract
    int activeHalf;    // fixed blur: active half-kernel for this pass
    float stride;      // fixed blur: tap spacing in the pass's own units (1 = unit taps, above 1 = area-weighted taps)
    int pad1;
    int pad2;
};

// bloomExtractSoftKnee: 4x4 area average of the canvas child, quadratic soft knee, Rec.709 luma. The child and the
// bright map are premultiplied layers: the average and the mask scale all four channels.
kernel void kernelBloomExtractSoftKnee(
    texture2d<float, access::read> childSource [[texture(0)]],
    texture2d<float, access::write> brightMap [[texture(1)]],
    constant BlurKitParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= brightMap.get_width() || gid.y >= brightMap.get_height()) { return; }
    float iw = p.inputWidth;
    float ih = p.inputHeight;
    int inputWm1 = int(iw - 1.0);
    int inputHm1 = int(ih - 1.0);
    float4 sample = float4(0.0);
    for (int ty = 0; ty < 4; ty++) {
        for (int tx = 0; tx < 4; tx++) {
            float su = (float(gid.x) + (float(tx) + 0.5) / 4.0) / p.computeWidth;
            float sv = (float(gid.y) + (float(ty) + 0.5) / 4.0) / p.computeHeight;
            int sx = clamp(int(su * iw), 0, inputWm1);
            int sy = clamp(int(sv * ih), 0, inputHm1);
            sample += childSource.read(uint2(uint(sx), uint(sy)));
        }
    }
    sample = sample * 0.0625;
    float knee = p.threshold * 0.5 + 1e-4;
    float lum = dot(sample.xyz, float3(0.2126, 0.7152, 0.0722));
    float soft = clamp(lum - p.threshold + knee, 0.0, knee * 2.0);
    float softCurve = (soft * soft) / (knee * 4.0);
    float mask = max(softCurve, lum - p.threshold) / max(lum, 1e-4);
    brightMap.write(float4(sample.xyz * mask, sample.w * mask), gid);
}

// variableBlurH (plain): a uniform radius stands in for the blur map (every texel = radius).
kernel void kernelVariableBlurH(
    texture2d<float, access::read> input [[texture(0)]],
    texture2d<float, access::write> intermediate [[texture(1)]],
    constant float* weights [[buffer(0)]],
    constant BlurKitParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= intermediate.get_width() || gid.y >= intermediate.get_height()) { return; }
    float blurRadius = p.radius;
    float inputCx = (float(gid.x) + 0.5) * p.inputWidth / p.computeWidth - 0.5;
    float inputCy = (float(gid.y) + 0.5) * p.inputHeight / p.computeHeight - 0.5;
    int inputWm1 = int(p.inputWidth - 1.0);
    int inputHm1 = int(p.inputHeight - 1.0);
    int inputCyI = clamp(int(rint(inputCy)), 0, inputHm1);
    if (blurRadius < kBlurPassthrough) {
        int cxClamp = clamp(int(rint(inputCx)), 0, inputWm1);
        intermediate.write(input.read(uint2(uint(cxClamp), uint(inputCyI))), gid);
        return;
    }
    float invHalf = 1.0 / float(kBlurHalfKernel);
    float jitterH = (fract(52.9829189 * fract(float(gid.x) * 0.06711056 + float(gid.y) * 0.00583715)) - 0.5) * p.jitter;
    float4 sum = float4(0.0);
    for (int i = -kBlurHalfKernel; i <= kBlurHalfKernel; i++) {
        float offset = (float(i) + jitterH) * invHalf * blurRadius;
        int sampleX = clamp(int(rint(inputCx + offset)), 0, inputWm1);
        sum += input.read(uint2(uint(sampleX), uint(inputCyI))) * weights[i + kBlurHalfKernel];
    }
    intermediate.write(sum, gid);
}

// variableBlurV (plain): taps in compute-Y pixels (radius / scaleY), the other noise phase.
kernel void kernelVariableBlurV(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant float* weights [[buffer(0)]],
    constant BlurKitParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
    float blurRadius = p.radius;
    if (blurRadius < kBlurPassthrough) {
        output.write(src.read(gid), gid);
        return;
    }
    int computeHm1 = int(p.computeHeight) - 1;
    int yi = int(gid.y);
    float radiusComputeY = blurRadius / p.scaleY;
    float invHalf = 1.0 / float(kBlurHalfKernel);
    float jitterV = (fract(52.9829189 * fract(float(gid.x) * 0.00583715 + float(gid.y) * 0.06711056)) - 0.5) * p.jitter;
    float4 sum = float4(0.0);
    for (int i = -kBlurHalfKernel; i <= kBlurHalfKernel; i++) {
        float offset = (float(i) + jitterV) * invHalf * radiusComputeY;
        int sampleY = clamp(yi + int(rint(offset)), 0, computeHm1);
        sum += src.read(uint2(gid.x, uint(sampleY))) * weights[i + kBlurHalfKernel];
    }
    output.write(sum, gid);
}

// gaussianBlurH (createGaussianBlurCompute): canvas input → compute-res intermediate.
kernel void kernelGaussianFixedH(
    texture2d<float, access::read> input [[texture(0)]],
    texture2d<float, access::write> intermediate [[texture(1)]],
    constant float* weights [[buffer(0)]],
    constant BlurKitParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= intermediate.get_width() || gid.y >= intermediate.get_height()) { return; }
    float inputCx = (float(gid.x) + 0.5) * p.inputWidth / p.computeWidth - 0.5;
    float inputCy = (float(gid.y) + 0.5) * p.inputHeight / p.computeHeight - 0.5;
    int inputWm1 = int(p.inputWidth - 1.0);
    int inputHm1 = int(p.inputHeight - 1.0);
    int inputCxI = int(rint(inputCx));
    int inputCyI = clamp(int(rint(inputCy)), 0, inputHm1);
    int ah = p.activeHalf;
    int count = ah * 2 + 1;
    float stride = p.stride;
    float4 sum = float4(0.0);
    if (stride <= 1.0) {
        for (int i = 0; i < count; i++) {
            int off = i - ah;
            int sampleX = clamp(inputCxI + off, 0, inputWm1);
            sum += input.read(uint2(uint(sampleX), uint(inputCyI))) * weights[off + kBlurHalfKernel];
        }
    } else {
        // Area-weighted taps: each tap stands for the `stride`-wide run of input centred on it and takes every texel
        // that run overlaps by the overlap, so the runs tile the row with no gaps. Past kBlurMaxTapSpan the run stops
        // growing (bounded cost per tap).
        float centerX = float(inputCxI);
        float width = min(stride, kBlurMaxTapSpan);
        float halfSpan = width * 0.5;
        float invWidth = 1.0 / width;
        int texels = int(ceil(width)) + 1;
        for (int i = 0; i < count; i++) {
            int off = i - ah;
            float x = centerX + float(off) * stride;
            float lo = x - halfSpan;
            float hi = x + halfSpan;
            int first = int(floor(lo + 0.5));
            float4 run = float4(0.0);
            for (int j = 0; j < texels; j++) {
                int k = first + j;
                float kf = float(k);
                float cover = max(min(hi, kf + 0.5) - max(lo, kf - 0.5), 0.0);
                int sx = clamp(k, 0, inputWm1);
                run += input.read(uint2(uint(sx), uint(inputCyI))) * cover;
            }
            sum += run * (weights[off + kBlurHalfKernel] * invWidth);
        }
    }
    intermediate.write(sum, gid);
}

// gaussianBlurV: compute-res intermediate → compute-res output (sigma pre-scaled by 1/scaleY).
kernel void kernelGaussianFixedV(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant float* weights [[buffer(0)]],
    constant BlurKitParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) { return; }
    int av = p.activeHalf;
    int count = av * 2 + 1;
    int cyi = int(gid.y);
    int computeHm1 = int(p.computeHeight) - 1;
    float stride = p.stride;
    float4 sum = float4(0.0);
    if (stride <= 1.0) {
        for (int i = 0; i < count; i++) {
            int off = i - av;
            int sampleY = clamp(cyi + off, 0, computeHm1);
            sum += src.read(uint2(gid.x, uint(sampleY))) * weights[off + kBlurHalfKernel];
        }
    } else {
        // Area-weighted taps, as in the H pass.
        float centerY = float(cyi);
        float width = min(stride, kBlurMaxTapSpan);
        float halfSpan = width * 0.5;
        float invWidth = 1.0 / width;
        int texels = int(ceil(width)) + 1;
        for (int i = 0; i < count; i++) {
            int off = i - av;
            float y = centerY + float(off) * stride;
            float lo = y - halfSpan;
            float hi = y + halfSpan;
            int first = int(floor(lo + 0.5));
            float4 run = float4(0.0);
            for (int j = 0; j < texels; j++) {
                int k = first + j;
                float kf = float(k);
                float cover = max(min(hi, kf + 0.5) - max(lo, kf - 0.5), 0.0);
                int sy = clamp(k, 0, computeHm1);
                run += src.read(uint2(gid.x, uint(sy))) * cover;
            }
            sum += run * (weights[off + kBlurHalfKernel] * invWidth);
        }
    }
    output.write(sum, gid);
}

// Zero a simulation history texture once, when SimulationHistory allocates it.
kernel void kernelClearTexture(
    texture2d<float, access::write> target [[texture(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= target.get_width() || gid.y >= target.get_height()) { return; }
    target.write(float4(0.0), gid);
}

// glowCompose (kit/blur.ts): original + bloom × intensity; the aura extends the alpha. Both inputs and the
// result are premultiplied: the bloom is light added on top of the layer.
float4 glowCompose(float4 original, float4 bloom, float intensity) {
    float3 finalColor = original.xyz + bloom.xyz * intensity;
    float glowAlpha = clamp(bloom.w * intensity, 0.0, 1.0);
    float finalAlpha = original.w + glowAlpha * (1.0 - original.w);
    return float4(finalColor, finalAlpha);
}

// tintedScreenGlow (std/effects/blurs.ts): FilmStock halation screen. `base` is straight colour, `glow` is a
// premultiplied layer (light), tintStrength = (rgb, strength). The result is straight colour.
float4 tintedScreenGlow(float4 base, float4 glow, float4 tintStrength) {
    float strength = tintStrength.w;
    float3 bloomC = clamp(glow.xyz * tintStrength.xyz * strength, float3(0.0), float3(1.0));
    float3 one = float3(1.0);
    float3 screened = one - (one - base.xyz) * (one - bloomC);
    float a = base.w + glow.w * strength * (1.0 - base.w);
    return float4(screened, clamp(a, 0.0, 1.0));
}

// Glow with a compute bloom (std/effects/blurs.ts bloom → composeBlurredOverSharp).
// texture(0) = sharp child (canvas res), texture(1) = blurred bright buffer (compute res).
fragment float4 fragment_GlowBloom(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    layer2d bloomLayer [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    float4 original = sampleLayer(child, samp, in.uv).c;
    float4 bloomSample = sampleLayer(bloomLayer, samp, in.uv).c;
    return writeLayer(Premul{glowCompose(original, bloomSample, u.p0.x)});
}

// ── Bloom (native, no web original) ──────────────────────────────────────────────────────────
// A mip-chain diffusion bloom for the hazy, mist-filter look. The chain starts at half the design
// size, so the picture does not depend on the render size. Down: 13-tap filter (Jimenez, "Next
// Generation Post Processing in Call of Duty: Advanced Warfare"), Karis average on the glow
// prefilter so single bright pixels do not flicker. Up: 9-tap tent, mixed with each finer level
// by `scatter` (an energy-conserving spread). Textures hold premultiplied linear colour.

struct BloomChainParams {
    float threshold;  // luminance where the glow starts; 0 passes all light (mist)
    float knee;       // soft-knee width, in luminance
    float scatter;    // upsample mix toward the coarser level, 0–1
    float karis;      // 1 = Karis-weighted prefilter groups
};

constexpr sampler bloomSampler(filter::linear, address::clamp_to_edge, coord::normalized);

float bloomKarisWeight(float4 c) {
    return 1.0 / (1.0 + luma(c.rgb));
}

// 13 taps in five overlapping 4-tap boxes. `texel` is half a destination texel in source uv.
float4 bloomDownsample13(texture2d<float, access::sample> src, float2 uv, float2 texel, bool karis) {
    float4 a = src.sample(bloomSampler, uv + texel * float2(-2.0, -2.0));
    float4 b = src.sample(bloomSampler, uv + texel * float2( 0.0, -2.0));
    float4 c = src.sample(bloomSampler, uv + texel * float2( 2.0, -2.0));
    float4 d = src.sample(bloomSampler, uv + texel * float2(-2.0,  0.0));
    float4 e = src.sample(bloomSampler, uv);
    float4 f = src.sample(bloomSampler, uv + texel * float2( 2.0,  0.0));
    float4 g = src.sample(bloomSampler, uv + texel * float2(-2.0,  2.0));
    float4 h = src.sample(bloomSampler, uv + texel * float2( 0.0,  2.0));
    float4 i = src.sample(bloomSampler, uv + texel * float2( 2.0,  2.0));
    float4 j = src.sample(bloomSampler, uv + texel * float2(-1.0, -1.0));
    float4 k = src.sample(bloomSampler, uv + texel * float2( 1.0, -1.0));
    float4 l = src.sample(bloomSampler, uv + texel * float2(-1.0,  1.0));
    float4 m = src.sample(bloomSampler, uv + texel * float2( 1.0,  1.0));
    float4 g0 = (j + k + l + m) * 0.25;
    float4 g1 = (a + b + d + e) * 0.25;
    float4 g2 = (b + c + e + f) * 0.25;
    float4 g3 = (d + e + g + h) * 0.25;
    float4 g4 = (e + f + h + i) * 0.25;
    if (!karis) {
        return g0 * 0.5 + (g1 + g2 + g3 + g4) * 0.125;
    }
    float w0 = bloomKarisWeight(g0) * 0.5;
    float w1 = bloomKarisWeight(g1) * 0.125;
    float w2 = bloomKarisWeight(g2) * 0.125;
    float w3 = bloomKarisWeight(g3) * 0.125;
    float w4 = bloomKarisWeight(g4) * 0.125;
    return (g0 * w0 + g1 * w1 + g2 * w2 + g3 * w3 + g4 * w4) / max(w0 + w1 + w2 + w3 + w4, 1e-4);
}

// 3x3 tent (1 2 1) at one texel of `src`.
float4 bloomTent9(texture2d<float, access::sample> src, float2 uv, float2 texel) {
    float4 s = src.sample(bloomSampler, uv) * 4.0;
    s += (src.sample(bloomSampler, uv + float2(-texel.x, 0.0)) + src.sample(bloomSampler, uv + float2(texel.x, 0.0))
        + src.sample(bloomSampler, uv + float2(0.0, -texel.y)) + src.sample(bloomSampler, uv + float2(0.0, texel.y))) * 2.0;
    s += src.sample(bloomSampler, uv - texel) + src.sample(bloomSampler, uv + texel)
        + src.sample(bloomSampler, uv + float2(texel.x, -texel.y)) + src.sample(bloomSampler, uv + float2(-texel.x, texel.y));
    return s * (1.0 / 16.0);
}

// Prefilter: canvas child (a premultiplied layer) → first chain level, then the soft-knee threshold on the brightest channel.
kernel void kernelBloomPrefilter(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant BloomChainParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float4 c = bloomDownsample13(src, uv, 0.5 / size, p.karis > 0.5);
    float bright = max(c.r, max(c.g, c.b));
    float knee = max(p.knee, 1e-5);
    float soft = clamp(bright - p.threshold + knee, 0.0, 2.0 * knee);
    soft = soft * soft / (4.0 * knee);
    float weight = max(soft, bright - p.threshold) / max(bright, 1e-5);
    dst.write(c * clamp(weight, 0.0, 1.0), gid);
}

// Plain step down the chain (also the render-res pre-steps when the export is larger than 2x).
kernel void kernelBloomDownsample(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant BloomChainParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    dst.write(bloomDownsample13(src, uv, 0.5 / size, false), gid);
}

// Up the chain: tent of the coarser result, mixed into this level by scatter.
kernel void kernelBloomUpsample(
    texture2d<float, access::sample> coarse [[texture(0)]],
    texture2d<float, access::sample> fine [[texture(1)]],
    texture2d<float, access::write> dst [[texture(2)]],
    constant BloomChainParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 coarseTexel = 1.0 / float2(coarse.get_width(), coarse.get_height());
    float4 wide = bloomTent9(coarse, uv, coarseTexel);
    float4 near = fine.sample(bloomSampler, uv);
    dst.write(mix(near, wide, p.scatter), gid);
}

// Bloom composite. texture(0) child (canvas res, premultiplied), texture(1) glow chain,
// texture(2) mist chain (both half design res, premultiplied).
// color = tint. p0 = (intensity, mist, veil, saturation). p1 = (dispersion, shoulder, pulse, pulseSpeed).
fragment float4 fragment_Bloom(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    texture2d<float, access::sample> glowChain [[texture(1)]],
    texture2d<float, access::sample> mistChain [[texture(2)]],
    sampler samp [[sampler(0)]]
) {
    float4 base = sampleLayer(child, samp, in.uv).c;
    float intensity = max(u.p0.x, 0.0);
    float mistAmount = clamp(u.p0.y, 0.0, 1.0);
    float veil = max(u.p0.z, 0.0);
    float saturation = max(u.p0.w, 0.0);
    float dispersion = u.p1.x;
    float shoulder = clamp(u.p1.y, 0.0, 1.0);
    float pulse = 1.0 + u.p1.z * sin(6.2831853 * u.p1.w * u.time);

    // Glow, with a radial colour split: red reaches further out than blue, like a soft lens.
    float2 glowTexel = 1.0 / float2(glowChain.get_width(), glowChain.get_height());
    float2 split = (in.uv - 0.5) * dispersion * 0.03;
    float4 glowG = bloomTent9(glowChain, in.uv, glowTexel);
    float3 glow = float3(
        bloomTent9(glowChain, in.uv - split, glowTexel).r,
        glowG.g,
        bloomTent9(glowChain, in.uv + split, glowTexel).b
    );
    glow = max(mix(float3(luma(glow)), glow, saturation), float3(0.0)) * u.color.rgb;

    // Mist: energy-conserving mix toward the wide, unthresholded blur (a diffusion filter).
    float2 mistTexel = 1.0 / float2(mistChain.get_width(), mistChain.get_height());
    float4 mist = bloomTent9(mistChain, in.uv, mistTexel);
    float3 mistTinted = mix(mist.rgb, mist.rgb * u.color.rgb, 0.5);

    float3 rgb = mix(base.rgb, mistTinted, mistAmount);
    float a = max(base.a, mix(base.a, mist.a, mistAmount));
    // Veil: the wide light fills the shadows (a milky lift that follows the nearby colour).
    rgb += veil * mistTinted * (1.0 - clamp(luma(rgb), 0.0, 1.0));
    rgb += glow * intensity * max(pulse, 0.0);
    a = max(a, clamp(glowG.a * intensity, 0.0, 1.0));

    // Shoulder: roll the peak channel toward 1 above a knee, so glow cores stay soft, not clipped.
    if (shoulder > 0.0) {
        float start = 1.0 - 0.6 * shoulder;
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        if (peak > start) {
            float range = 1.0 - start;
            float rolled = start + range * (1.0 - exp(-(peak - start) / range));
            rgb *= rolled / peak;
        }
    }
    return writeLayer(Premul{float4(rgb, a)});
}

// ── TextTexture (native, no web original) ────────────────────────────────────────────────────
// Texture inside a text (or any alpha) layer, not an overlay. A jump-flood distance field grows or
// thins every stroke evenly (weight) and shakes the edge (roughness); a Gaussian (spread) with a
// re-cut (bleed) merges the ink; the fill carries grain and dropout. Sizes are in design pixels.

struct InkBlurParams {
    float sigma;        // render pixels
    float horizontal;   // 1 = H pass, 0 = V pass
    float pad0;
    float pad1;
    float4 box;         // pixels (x0, y0, x1, y1) outside which the result is known to be empty; x1 <= x0 = whole texture
};

// Separable Gaussian for the ink field. The source is a premultiplied layer. Up to 49 taps; a wider sigma steps over texels with
// bilinear reads (the step stays under sigma / 16, so no gaps show).
kernel void kernelInkBlur(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant InkBlurParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    if (p.box.z > p.box.x && (float(gid.x) < p.box.x || float(gid.x) >= p.box.z || float(gid.y) < p.box.y || float(gid.y) >= p.box.w)) {
        dst.write(float4(0.0), gid);
        return;
    }
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 uv = (float2(gid) + 0.5) / size;
    float2 axis = p.horizontal > 0.5 ? float2(1.0 / size.x, 0.0) : float2(0.0, 1.0 / size.y);
    float sigma = max(p.sigma, 1e-3);
    float reach = ceil(sigma * 3.0);
    float stepSize = max(1.0, reach / 24.0);
    int taps = int(ceil(reach / stepSize));
    float4 sum = float4(0.0);
    float total = 0.0;
    for (int i = -taps; i <= taps; i++) {
        float offset = float(i) * stepSize;
        float w = exp(-offset * offset / (2.0 * sigma * sigma));
        float4 c = src.sample(bloomSampler, uv + axis * offset);
        sum += c * w;
        total += w;
    }
    dst.write(sum / max(total, 1e-5), gid);
}

// Jump flood (Rong and Tan 2006) for the ink distance field. Seeds are points on the 0.5-alpha edge,
// placed to sub-pixel precision from the alpha gradient. rg32Float holds the seed in render pixels;
// x < 0 = no seed yet.
constant float kInkNoSeed = -1.0e6;

float inkAlphaAt(texture2d<float, access::read> inkSource, int x, int y, uint w, uint h) {
    return inkSource.read(uint2(uint(clamp(x, 0, int(w) - 1)), uint(clamp(y, 0, int(h) - 1)))).a;
}

kernel void kernelInkSeed(
    texture2d<float, access::read> inkSource [[texture(0)]],
    texture2d<float, access::write> seeds [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = seeds.get_width(), h = seeds.get_height();
    if (gid.x >= w || gid.y >= h) { return; }
    int x = int(gid.x), y = int(gid.y);
    float a = inkAlphaAt(inkSource, x, y, w, h);
    float l = inkAlphaAt(inkSource, x - 1, y, w, h), r = inkAlphaAt(inkSource, x + 1, y, w, h);
    float t = inkAlphaAt(inkSource, x, y - 1, w, h), b = inkAlphaAt(inkSource, x, y + 1, w, h);
    bool inside = a >= 0.5;
    // An edge pixel is one where the 0.5 level is crossed toward a neighbour. Faint alpha that never reaches 0.5
    // (a soft border, a stray row of 3% coverage) is not an edge: seeding it made a full-strength glow there.
    bool edge = (l >= 0.5) != inside || (r >= 0.5) != inside || (t >= 0.5) != inside || (b >= 0.5) != inside;
    if (!edge) {
        seeds.write(float4(kInkNoSeed, kInkNoSeed, 0.0, 0.0), gid);
        return;
    }
    // Signed distance to the edge from the coverage: the 0.5 level lies (0.5 - a) pixels away across an
    // edge row, scaled by the pixel's extent along the edge normal (|nx| + |ny|, 1 for an axis-aligned edge).
    float2 g = float2(r - l, b - t) * 0.5;
    float g2 = dot(g, g);
    float2 offset = float2(0.0);
    if (g2 > 1e-6) {
        float2 n = g * rsqrt(g2);
        offset = n * ((0.5 - a) * (abs(n.x) + abs(n.y)));
    }
    float len = length(offset);
    if (len > 0.75) { offset *= 0.75 / len; }
    seeds.write(float4(float2(gid) + 0.5 + offset, 0.0, 0.0), gid);
}

kernel void kernelInkJumpFlood(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant int& stepSize [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(dst.get_width()), h = int(dst.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) { return; }
    float2 here = float2(gid) + 0.5;
    float2 best = src.read(gid).xy;
    float bestD = best.x > kInkNoSeed * 0.5 ? distance_squared(best, here) : 3.0e38;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            if (i == 0 && j == 0) { continue; }
            int2 q = int2(gid) + int2(i, j) * stepSize;
            if (q.x < 0 || q.y < 0 || q.x >= w || q.y >= h) { continue; }
            float2 s = src.read(uint2(q)).xy;
            if (s.x < kInkNoSeed * 0.5) { continue; }
            float d = distance_squared(s, here);
            if (d < bestD) { bestD = d; best = s; }
        }
    }
    dst.write(float4(best, 0.0, 0.0), gid);
}

float inkNoise(float2 p);

struct InkOffsetParams {
    float weight;          // render pixels; + grows the strokes
    float roughness;       // render pixels of edge displacement
    float roughnessScale;  // canvas pixels per noise cell
    float pixelScale;
    float seed;
    float softness;        // render pixels of extra edge ramp
    float grainEdge;       // render pixels of grain-driven edge shake (the fuzzy edge)
    float grainSize;       // canvas pixels per grain cell
};

// Signed distance to the edge → offset (weight) and shaken (roughness) coverage, 1 render pixel AA.
// The colour of a grown pixel is the glyph colour at its nearest edge point. Writes premultiplied.
kernel void kernelInkOffset(
    texture2d<float, access::read> inkSource [[texture(0)]],
    texture2d<float, access::read> seeds [[texture(1)]],
    texture2d<float, access::write> dst [[texture(2)]],
    constant InkOffsetParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = dst.get_width(), h = dst.get_height();
    if (gid.x >= w || gid.y >= h) { return; }
    float2 here = float2(gid) + 0.5;
    float4 own = inkSource.read(gid);
    bool inside = own.a >= 0.5;
    float2 seed = seeds.read(gid).xy;
    bool found = seed.x > kInkNoSeed * 0.5;
    float d = found ? distance(seed, here) : 1.0e4;
    float signedDistance = inside ? -d : d;
    // On the anti-aliased edge row the coverage itself gives a smooth distance. The nearest-seed distance
    // is quantized there, which showed as stair steps on the edge.
    if (own.a > 0.02 && own.a < 0.98) {
        float l = inkAlphaAt(inkSource, int(gid.x) - 1, int(gid.y), w, h), r = inkAlphaAt(inkSource, int(gid.x) + 1, int(gid.y), w, h);
        float t = inkAlphaAt(inkSource, int(gid.x), int(gid.y) - 1, w, h), b = inkAlphaAt(inkSource, int(gid.x), int(gid.y) + 1, w, h);
        float2 g = float2(r - l, b - t) * 0.5;
        float g2 = dot(g, g);
        if (g2 > 1e-4) {
            float2 n = g * rsqrt(g2);
            float local = (0.5 - own.a) * (abs(n.x) + abs(n.y));
            if (abs(local) < 1.0) { signedDistance = local; }
        }
    }
    float2 canvasPixel = here / max(p.pixelScale, 1e-3);
    float2 seedOffset = float2(p.seed * 37.17, p.seed * 11.31);
    float shake = p.roughness * inkNoise(canvasPixel / max(p.roughnessScale, 0.25) + seedOffset);
    // Fuzzy edge: the grain moves the edge a little, in or out, so the rim looks dusted with the grain.
    // The shake is bounded (grainEdge), so no ink appears away from the strokes.
    if (p.grainEdge > 0.0) {
        float2 grainUV = canvasPixel / max(p.grainSize, 1.0 / max(p.pixelScale, 1e-3)) + seedOffset;
        shake += p.grainEdge * (valueNoise(grainUV) - 0.5) * 2.0;
    }
    float ramp = 1.0 + max(p.softness, 0.0);
    float coverage = clamp(0.5 - (signedDistance - p.weight - shake) / ramp, 0.0, 1.0);
    // Colour: the pixel's own where it is mostly ink; otherwise the most opaque pixel around the
    // nearest edge point (a half-covered edge pixel holds an imprecise colour). The source is premultiplied,
    // so the glyph colour is its straight colour.
    float3 rgb = toStraight(Premul{own}).c.rgb;
    if (own.a < 0.9 && found) {
        int2 centre = int2(floor(seed));
        float bestA = own.a;
        for (int j = -2; j <= 2; j++) {
            for (int i = -2; i <= 2; i++) {
                int2 q = clamp(centre + int2(i, j), int2(0), int2(int(w) - 1, int(h) - 1));
                float4 c = inkSource.read(uint2(q));
                if (c.a > bestA) { bestA = c.a; rgb = toStraight(Premul{c}).c.rgb; }
            }
        }
    }
    dst.write(float4(rgb * coverage, coverage), gid);
}

float inkNoise(float2 p) {
    // Two octaves of value noise in [-1, 1].
    return (valueNoise(p) * 0.65 + valueNoise(p * 2.03 + float2(17.3, 5.1)) * 0.35) * 2.0 - 1.0;
}

// e[0] = (spatter, spatterReach canvas px, spatterSize canvas px, spatterAngle deg).
// e[1] = (spatterCone, patches, patchScale canvas px, dissolve).
// e[2] = (tooth, toothSize canvas px, toothAlpha, toothClump).
struct TextTextureExtra {
    float4 e[3];
};

// Ink tooth: a continuous density noise with about unit standard deviation and no isolated dots. The finest
// part is value noise at one cell (neighbouring pixels agree a little, as in a low-resolution, compressed print: the poster's
// pixel-to-pixel correlation is 0.4; per-cell hashes were blocky and uncorrelated); a medium and a
// coarse octave of rotated value noise add the clumping of paint that lands unevenly. `clump` 0 = fine only.
float textTooth(float2 g, float clump) {
    float fine = (valueNoise(g + 61.7) - 0.5) / 0.2;
    float mid = (valueNoise(float2x2(0.8, -0.6, 0.6, 0.8) * (g / 2.3) + 17.0) - 0.5) / 0.2;
    float coarse = (valueNoise(float2x2(0.28, 0.96, -0.96, 0.28) * (g / 6.0) + 43.0) - 0.5) / 0.2;
    float wMid = 0.55 * clump;
    float wCoarse = 0.4 * clump;
    float norm = sqrt(1.0 + wMid * wMid + wCoarse * wCoarse);
    return (fine + wMid * mid + wCoarse * coarse) / norm;
}

// Spatter: ink droplets thrown off the strokes. Each grid cell may hold one round droplet; the droplet
// stays only if ink lies within `reach` behind it along its flight direction, and fewer stay farther out,
// so the spray is dense at the edge and thins to single specks. Returns (coverage, source rgb).
float4 textSpatter(layer2d inkLayer, layer2d child, sampler samp, float2 canvasPixel,
                   float2 viewport, float ps, float2 seedOffset, float amount, constant TextTextureExtra& x) {
    float reach = max(x.e[0].y, 0.5);
    float cone = clamp(x.e[1].x, 0.0, 1.0);
    float best = 0.0;
    float3 rgb = float3(0.0);
    // Two droplet sizes: clumps, and specks half as big (about twice as many).
    for (int layer = 0; layer < 2; layer++) {
        float size = max(x.e[0].z * (layer == 0 ? 1.0 : 0.5), 1.0 / ps);
        float2 offset = seedOffset * float(layer + 1) + float(layer) * 31.7;
        float2 g = canvasPixel / size + offset;
        float2 cell = floor(g);
        if (hash12(cell + 911.3) > amount * (layer == 0 ? 0.6 : 1.0)) { continue; }
        float r = mix(0.18, 0.42, hash12(cell + 37.9));
        float2 centre = r + float2(hash12(cell + 73.1), hash12(cell + 151.7)) * (1.0 - 2.0 * r);
        float cover = clamp((r - length(fract(g) - centre)) * size * ps + 0.5, 0.0, 1.0);
        if (cover <= 0.0) { continue; }
        float theta = x.e[0].w * (M_PI_F / 180.0) + (hash12(cell + 211.0) - 0.5) * 2.0 * M_PI_F * cone;
        float2 flight = float2(cos(theta), sin(theta));
        float2 centrePixel = (cell + centre - offset) * size;
        float found = -1.0;
        float2 sourceUV = float2(0.0);
        for (int k = 0; k <= 8; k++) {
            float t = reach * float(k) / 8.0;
            float2 q = (centrePixel - flight * t) * ps / max(viewport, float2(1.0));
            if (sampleLayer(inkLayer, samp, q).c.a > 0.5) { found = t; sourceUV = q; break; }
        }
        if (found < 0.0) { continue; }
        float stay = 1.0 - found / reach;
        if (hash12(cell + 307.3) > stay * stay) { continue; }
        float c = cover * mix(0.55, 1.0, hash12(cell + 401.1));
        if (c > best) { best = c; rgb = toStraight(sampleLayer(child, samp, sourceUV)).c.rgb; }
    }
    return float4(rgb, best);
}

// Dissolve: the inside of the edge breaks into ink dots, as dry ink or a worn print does. Each cell of a
// grid (spatterSize) measures how far the paper is along its own random direction; within `depth` canvas
// px of the paper a round hole opens with a chance that rises toward the edge. Holes in neighbouring cells
// merge near the edge, so the ink there is left as dots. Returns how much ink to keep (0..1).
float textDissolve(layer2d inkLayer, sampler samp, float2 canvasPixel, float2 viewport, float ps,
                   float2 seedOffset, float amount, float depth, float size) {
    size = max(size * 0.8, 1.0 / ps);
    float2 g = canvasPixel / size + seedOffset + 7.3;
    float2 cell = floor(g);
    float theta = hash12(cell + 29.1) * 2.0 * M_PI_F;
    float2 dir = float2(cos(theta), sin(theta));
    float2 centrePixel = (cell + 0.5 - seedOffset - 7.3) * size;
    float found = -1.0;
    for (int k = 1; k <= 8; k++) {
        float t = depth * float(k) / 8.0;
        float2 q = (centrePixel + dir * t) * ps / max(viewport, float2(1.0));
        if (sampleLayer(inkLayer, samp, q).c.a < 0.5) { found = t; break; }
    }
    if (found < 0.0) { return 1.0; }
    float nearEdge = 1.0 - found / depth;
    if (hash12(cell + 613.7) > amount * nearEdge) { return 1.0; }
    float r = mix(0.38, 0.62, hash12(cell + 97.3));
    float2 centre = 0.5 + (float2(hash12(cell + 5.1), hash12(cell + 8.9)) - 0.5) * 0.3;
    // A hole keeps a fifth of the ink: dry ink leaves a thin stain between the dots, not bare paper, so
    // a gradient map shows the dissolved area in its middle tones.
    return 1.0 - 0.8 * clamp((r - length(fract(g) - centre)) * size * ps + 0.5, 0.0, 1.0);
}

// texture(0) child (premultiplied). texture(1) the ink layer (premultiplied): the offset and/or
// blurred child, or the child again when weight, roughness and spread are all 0 (p2.x = 0).
// color = grainColor. p0 = (bleed, softness, spread ran, 0). p1 = (grain, grainSize, dropout, feather).
// p2 = (hasField, animated, fps, seed). p3 = (grainSmooth, grainChroma, mottle, mottleScale).
fragment float4 fragment_TextTexture(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant TextTextureExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    layer2d inkField [[texture(1)]],
    sampler samp [[sampler(0)]]
) {
    Premul sharpLayer = sampleLayer(child, samp, in.uv);
    float4 sharp = toStraight(sharpLayer).c;
    bool hasField = u.p2.x > 0.5;
    float4 field = hasField ? sampleLayer(inkField, samp, in.uv).c : sharpLayer.c;

    float ps = max(u.frame.x, 1e-3);
    float2 canvasPixel = in.uv * u.viewport / ps;
    float frameSeed = u.p2.y > 0.5 ? floor(u.time * max(u.p2.z, 0.0)) : 0.0;
    float seed = u.p2.w + frameSeed;
    float2 seedOffset = float2(seed * 37.17, seed * 11.31);

    // Edge: re-cut the ink field at a threshold that bleed moves. With spread, a lower threshold
    // swells the ink into gaps and fills small counters; a higher one thins it.
    float bleed = clamp(u.p0.x, -1.0, 1.0);
    float edgeNoise = inkNoise(canvasPixel / 6.0 + seedOffset);
    float threshold = clamp(0.5 - bleed * 0.45, 0.02, 0.98);
    float a = field.a;
    float coverage;
    if (u.p0.z > 0.5) {
        // Spread ran: re-cut the blurred field to a firm edge, softness canvas px wide.
        float aa = fwidth(a) * 0.75;
        float width = clamp(u.p0.y * 0.08, aa, 0.5);
        coverage = smoothstep(threshold - width, threshold + width, a);
    } else {
        // The field already has its edge (distance field or the child): keep it, shifted by bleed.
        coverage = clamp(a + (0.5 - threshold), 0.0, 1.0);
    }
    // Feather: a faint ink wash just outside the cut edge.
    float feather = clamp(u.p1.w, 0.0, 1.0);
    coverage = max(coverage, feather * 0.35 * smoothstep(0.0, threshold, a) * (0.75 + 0.25 * edgeNoise));

    // Ink colour: the sharp fill where the glyph is, the spread colour where the ink grew.
    float3 spreadColor = field.a > kAlphaFloor ? toStraight(Premul{field}).c.rgb : sharp.rgb;
    float3 ink = mix(spreadColor, sharp.rgb, sharp.a);
    // Patches: the distress (spatter, dropout, mottle) only where a coarse noise is high, so worn areas
    // and clean areas alternate along the text as on a real print. patches 0 = everywhere.
    float patches = clamp(x.e[1].y, 0.0, 1.0);
    float distress = 1.0;
    if (patches > 0.0) {
        float n = inkNoise(canvasPixel / max(x.e[1].z, 1.0) + seedOffset * 0.23 + float2(5.3, 61.7)) * 0.5 + 0.5;
        distress = smoothstep(patches - 0.12, patches + 0.12, n);
    }
    float spatter = clamp(x.e[0].x, 0.0, 1.0) * distress;
    if (spatter > 0.0 && coverage < 0.999) {
        float4 drop = textSpatter(inkField, child, samp, canvasPixel, u.viewport, ps, seedOffset, spatter, x);
        if (drop.a > coverage) { ink = mix(ink, drop.rgb, step(sharp.a, 0.5)); coverage = drop.a; }
    }

    // Grain cells are grainSize canvas pixels, never under one render pixel.
    float cellSize = max(u.p1.y, 1.0 / ps);
    float2 cell = floor(canvasPixel / cellSize) + seedOffset;
    float grain = max(u.p1.x, 0.0);
    float3 encoded = linearToSrgb3(max(ink, float3(0.0)));
    // grainSmooth blends per-cell hashes (hard specks) into value noise at the same scale (soft
    // toner clumps); 1.7 brings the value noise to about the hash's spread.
    float grainSmooth = clamp(u.p3.x, 0.0, 1.0);
    float2 grainUV = canvasPixel / cellSize + seedOffset;
    float lumaNoise = mix(hash12(cell) - 0.5, (valueNoise(grainUV) - 0.5) * 1.7, grainSmooth);
    float3 chromaNoise = mix(
        float3(hash12(cell + 71.3), hash12(cell + 143.9), hash12(cell + 217.1)) - 0.5,
        (float3(valueNoise(grainUV + 71.3), valueNoise(grainUV + 143.9), valueNoise(grainUV + 217.1)) - 0.5) * 1.7,
        grainSmooth);
    float chroma = clamp(u.p3.y, 0.0, 1.0);
    float lowMottle = inkNoise(canvasPixel / 28.0 + seedOffset * 0.1);
    encoded += (lumaNoise * (1.0 - chroma) + chromaNoise * chroma) * grain * 0.5 + lowMottle * grain * 0.04;
    ink = linearSampleRGB(clamp(encoded, float3(0.0), float3(1.0)));
    // Sparkles: a few cells take the grain colour (light caught in the ink).
    float sparkle = hash12(cell + 389.7);
    ink = mix(ink, u.color.rgb, step(sparkle, grain * 0.12) * 0.85 * smoothstep(0.3, 0.9, coverage));

    // Dropout: holes where the paper shows through the ink (soft-edged when grainSmooth is up).
    float dropout = clamp(u.p1.z, 0.0, 1.0) * 0.5 * distress;
    float hardHole = step(hash12(cell + 523.1), dropout);
    // Soft holes are about 2.5 grain cells across and only part-clear (thin toner, not bare paper).
    // Two rotated value-noise lattices, averaged, so the thresholded holes do not show the grid.
    float2 holeUV = grainUV * 0.4 + 523.1;
    float holeNoise = 0.5 * (valueNoise(float2x2(0.8, -0.6, 0.6, 0.8) * holeUV)
        + valueNoise(float2x2(0.28, 0.96, -0.96, 0.28) * holeUV + 17.0));
    float holeLevel = 0.5 - (0.5 - dropout) * 0.7;
    float softHole = 1.0 - smoothstep(holeLevel - 0.12, holeLevel + 0.12, holeNoise);
    float holeDepth = mix(0.9, 0.6, grainSmooth);
    coverage *= 1.0 - mix(hardHole, softHole * step(1e-4, dropout), grainSmooth) * holeDepth;
    float dissolve = clamp(x.e[1].w, 0.0, 1.0) * distress;
    if (dissolve > 0.0 && coverage > 0.0) {
        coverage *= textDissolve(inkField, samp, canvasPixel, u.viewport, ps, seedOffset, dissolve,
                                 max(x.e[0].y, 0.5), x.e[0].z);
    }

    // Mottle: toner density blotches, mottleScale canvas px across, that thin the coverage.
    float mottle = clamp(u.p3.z, 0.0, 1.0) * distress;
    if (mottle > 0.0) {
        float blotch = inkNoise(canvasPixel / max(u.p3.w, 0.5) + seedOffset * 0.37 + float2(41.0, 9.0));
        coverage *= 1.0 - mottle * smoothstep(-0.3, 0.8, blotch);
    }

    // Tooth: the even, fine density noise of spray paint or a low-resolution print. It moves the ink's
    // brightness (neutral, in encoded values: tooth 1 = a standard deviation of 4 % before the output transform, whose highlight shoulder
    // compresses it on bright ink, so light ink wants 2 to 3) and, with toothAlpha, thins
    // the coverage a little in step, so the layer behind shows through the thin spots. No dots, no holes.
    float tooth = clamp(x.e[2].x, 0.0, 4.0);
    float toothAlpha = clamp(x.e[2].z, 0.0, 1.0);
    if ((tooth > 0.0 || toothAlpha > 0.0) && coverage > 0.0) {
        float size = max(x.e[2].y, 1.0 / ps);
        float n = textTooth(canvasPixel / size + seedOffset * 0.53 + 133.7, clamp(x.e[2].w, 0.0, 1.0));
        float3 toothed = linearToSrgb3(max(ink, float3(0.0))) + n * tooth * 0.04;
        ink = linearSampleRGB(clamp(toothed, float3(0.0), float3(1.0)));
        coverage *= 1.0 - toothAlpha * clamp(0.5 + 0.3 * n, 0.0, 1.0);
    }

    return writeLayer(toPremul(straightColor(ink, clamp(coverage, 0.0, 1.0))));
}

// ── InkFringe (native, no web original) ──────────────────────────────────────────────────────
// A text layer over its backdrop with one blur per colour channel: the layer's coverage for the red, green and
// blue channels comes from three Gaussians of different sigma (the tool-made copy of a lens with chromatic
// aberration: green sharp, red a little soft, blue wide). The colour of each channel is the layer's colour in
// that blur. Where the sigmas differ the edge picks up a thin coloured rim that depends on the backdrop, and the
// wide channel reads as a glow. texture(0) backdrop (premultiplied), texture(1) layer (premultiplied),
// texture(2..4) the premultiplied blurs for R, G, B. p0 = (gainR, gainG, gainB, amount).
fragment float4 fragment_InkFringe(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d backdrop [[texture(0)]],
    layer2d layer [[texture(1)]],
    layer2d blurR [[texture(2)]],
    layer2d blurG [[texture(3)]],
    layer2d blurB [[texture(4)]],
    sampler samp [[sampler(0)]]
) {
    // The mix runs on encoded (sRGB) values, as an image editor mixes: it is how the edge of the poster this
    // was measured on behaves, and a linear mix would move the 50 % crossing of each channel by a different amount.
    float4 under = toStraight(sampleLayer(backdrop, samp, in.uv)).c;
    float4 sharp = toStraight(sampleLayer(layer, samp, in.uv)).c;
    float4 b[3] = { sampleLayer(blurR, samp, in.uv).c, sampleLayer(blurG, samp, in.uv).c, sampleLayer(blurB, samp, in.uv).c };
    float gain[3] = { u.p0.x, u.p0.y, u.p0.z };
    float amount = clamp(u.p0.w, 0.0, 1.0);
    float3 base = linearToSrgb3(under.rgb) * under.a;
    float3 sharpEncoded = linearToSrgb3(sharp.rgb);
    float3 out = base;
    float coverage[3];
    for (int c = 0; c < 3; c++) {
        float a = clamp(b[c].a * gain[c], 0.0, 1.0);
        a = mix(sharp.a, a, amount);
        float colour = b[c].a > kAlphaFloor ? linearToSrgb3(toStraight(Premul{b[c]}).c.rgb)[c] : sharpEncoded[c];
        colour = mix(sharpEncoded[c], colour, amount);
        out[c] = base[c] * (1.0 - a) + colour * a;
        coverage[c] = a;
    }
    float a = 1.0 - (1.0 - under.a) * (1.0 - coverage[1]);
    return writeLayer(toPremul(straightColor(a > 1e-4 ? linearSampleRGB(clamp(out / a, float3(0.0), float3(1.0))) : float3(0.0), a)));
}

// ── Halation (native, no web original) ───────────────────────────────────────────────────────
// Film halation built like an outer glow: the glow sits behind the light, so a letter keeps its own
// colour, and the warm glow fills the dark around it. Measured on film-look posters, the glow has one
// fixed hue and falls off about exponentially from the edge, so it is made from an exact distance field,
// not from a blur. The executor writes two textures (`encodeHaloField`):
//   core  — the source, premultiplied and Gaussian-softened by `softness` (out-of-focus light);
//   glow  — the falloff f(distance from the core's 0.5 edge) in alpha: 1 inside, contour outside.
// Echoes are stepped copies of the core and its glow, shifted back along one direction (light trails).

struct HaloGlowParams {
    float size;       // render px: e-fold (exponential), sigma (gaussian) or end (linear)
    float spread;     // render px of full strength before the falloff starts
    float contour;    // 0 exponential, 1 gaussian, 2 linear
    float tail;       // weight of a second, 3x wider exponential (the long scatter tail of halation)
};

kernel void kernelHaloGlow(
    texture2d<float, access::read> haloSource [[texture(0)]],
    texture2d<float, access::read> seeds [[texture(1)]],
    texture2d<float, access::write> dst [[texture(2)]],
    constant HaloGlowParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) { return; }
    float a = haloSource.read(gid).a;
    float2 seed = seeds.read(gid).xy;
    float f = 0.0;
    if (a >= 0.5) {
        f = 1.0;
    } else if (seed.x > kInkNoSeed * 0.5) {
        float d = distance(seed, float2(gid) + 0.5);
        float x = max(d - p.spread, 0.0) / max(p.size, 1e-3);
        int contour = int(rint(p.contour));
        f = contour == 1 ? exp(-0.5 * x * x) : (contour == 2 ? max(1.0 - x, 0.0) : exp(-x));
        float tail = clamp(p.tail, 0.0, 1.0);
        f = mix(f, exp(-x / 3.0), tail);
        // Blend into the core's own soft edge so there is no seam at the 0.5 line.
        f = max(f, a * 2.0);
    }
    dst.write(float4(f), gid);
}

// texture(0) child (premultiplied, not read), texture(1) soft core (premultiplied), texture(2) glow falloff (field, alpha).
// color = glow colour. p0 = (intensity, placement: 0 behind 1 over, echo core, echo glow).
// p1 = (echo count, echo spacing canvas px, echo angle deg, echo decay). p2 = (echo tint, glow offset px, glow offset deg, 0).
// p3 = near colour (rgb) and its amount (a): a gradient glow from the edge outward.
// Streak extras at buffer(1): s0 = (amount, length px, angle deg, balance), s1 = (spread px, ripple, ripple
// spacing px, tint), s2 = (taps, source: 0 area 1 edges, edge focus, mode: 0 smear 1 extrude).
struct HaloExtra {
    float4 s0;
    float4 s1;
    float4 s2;
};

// Streak: the light smeared along one direction with an exponential falloff (a light trail). Integrating the
// light backward along the direction picks the edges by itself: an edge across the direction (a stem) casts a
// full trail, an edge along it (an arm) casts almost none. The core has a mip chain; each tap reads the level
// that matches the tap spacing (and the spread), so long trails stay smooth with few taps.
float4 haloStreak(layer2d core, sampler samp, float2 uv, float2 viewport, float ps,
                  constant HaloExtra& h) {
    float len = max(h.s0.y, 0.5) * ps;                    // render px, e-fold
    float rad = h.s0.z * 0.017453292519943295;
    float2 dirPx = float2(cos(rad), -sin(rad));            // screen direction the light streams toward
    float balance = clamp(h.s0.w, 0.0, 1.0);               // 1: only toward the angle, 0.5: both ways
    int taps = clamp(int(rint(h.s2.x)), 8, 64);
    float reach = len * 4.0;
    float stepPx = reach / float(taps);
    float spread = max(h.s1.x, 0.0) * ps;
    float lod = log2(max(max(stepPx, spread), 1.0));
    float ripple = clamp(h.s1.y, 0.0, 1.0);
    float spacing = max(h.s1.z, 1.0) * ps;
    float4 sum = float4(0.0);
    float norm = 0.0;
    bool edges = h.s2.y > 0.5;
    float focus = max(h.s2.z, 0.0);
    float2 normPx = float2(-dirPx.y, dirPx.x);
    for (int side = 0; side < 2; side++) {
        float sideWeight = side == 0 ? balance : 1.0 - balance;
        if (sideWeight <= 0.0) { continue; }
        float sgn = side == 0 ? 1.0 : -1.0;
        for (int k = 0; k < taps; k++) {
            float d = (float(k) + 0.5) * stepPx;
            float w = exp(-d / len) * sideWeight;
            // Ripples: bands along the trail, as stepped exposures of a moving light.
            w *= 1.0 - ripple * 0.5 * (1.0 - cos(6.2831853 * d / spacing));
            float2 at = uv - sgn * dirPx * d / viewport;    // the light that streams to here came from behind
            if (edges) {
                // Edge source: emit where the light ends along the streak (alpha drops one tap further on),
                // weighted by how squarely the edge faces the streak. With the offset equal to the tap
                // spacing the drops telescope: crossing an edge emits 1 in all, so the trail is e^(-s/length).
                float4 here = sampleLayerLevel(core, samp, at, lod).c;
                float ahead = sampleLayerLevel(core, samp, at + sgn * dirPx * stepPx / viewport, lod).c.a;
                float drop = max(here.a - ahead, 0.0);
                if (drop > 1e-4) {
                    float side1 = sampleLayerLevel(core, samp, at + normPx * stepPx / viewport, lod).c.a;
                    float side2 = sampleLayerLevel(core, samp, at - normPx * stepPx / viewport, lod).c.a;
                    float across = 0.5 * abs(side1 - side2);
                    float facing = drop * drop / max(drop * drop + across * across, 1e-8);
                    float emit = drop * pow(facing, focus);
                    float3 light = toStraight(Premul{here}).c.rgb;
                    sum += float4(light * emit, emit) * w;
                }
                norm = 1.0;
            } else {
                sum += sampleLayerLevel(core, samp, at, lod).c * w;
                norm += exp(-d / len) * sideWeight;
            }
        }
    }
    return sum / max(norm, 1e-5);
}

// Extrude: copies of the light stacked along the direction, nearest first, each over the ones behind it
// ("over" compositing front to back, as a continuous extrusion). Opacity falls off as e^(-d/length); colour runs
// from the light's own colour near the letter to the glow colour far away (`tint` = how far the light colour
// reaches, in lengths). Returns a premultiplied layer that goes behind the letter.
float4 haloExtrude(layer2d core, sampler samp, float2 uv, float2 viewport, float ps,
                   constant HaloExtra& h, float3 glowColor) {
    float len = max(h.s0.y, 0.5) * ps;
    float rad = h.s0.z * 0.017453292519943295;
    float2 dirPx = float2(cos(rad), -sin(rad));
    int taps = clamp(int(rint(h.s2.x)), 8, 64);
    float reach = len * 4.0;
    float stepPx = reach / float(taps);
    float lod = log2(max(max(stepPx, max(h.s1.x, 0.0) * ps), 1.0));
    float reachTint = max(h.s1.w, 0.0) * len;
    float ripple = clamp(h.s1.y, 0.0, 1.0);
    float spacing = max(h.s1.z, 1.0) * ps;
    float4 acc = float4(0.0);
    for (int k = 0; k < taps && acc.a < 0.995; k++) {
        float d = (float(k) + 0.5) * stepPx;
        float4 c = sampleLayerLevel(core, samp, uv - dirPx * d / viewport, lod).c;
        if (c.a <= 1e-4) { continue; }
        float fade = exp(-d / len) * (1.0 - ripple * 0.5 * (1.0 - cos(6.2831853 * d / spacing)));
        float3 light = toStraight(Premul{c}).c.rgb;
        float3 col = mix(glowColor, light, reachTint > 0.0 ? exp(-d / reachTint) : 0.0);
        float a = c.a * fade;
        acc += (1.0 - acc.a) * float4(col * a, a);
    }
    return acc;
}

fragment float4 fragment_Halation(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant HaloExtra& hx [[buffer(1)]],
    layer2d child [[texture(0)]],
    layer2d coreTex [[texture(1)]],
    texture2d<float, access::sample> glowField [[texture(2)]],
    sampler samp [[sampler(0)]]
) {
    float4 core = sampleLayer(coreTex, samp, in.uv).c;
    float intensity = max(u.p0.x, 0.0);
    // Offset glow: the glow field is read from a point back along the offset, so the glow sits shifted toward
    // the offset angle (light thrown one way, like a drop shadow made of light). p2.y px, p2.z deg.
    float2 glowUV = in.uv;
    if (u.p2.y != 0.0) {
        float orad = u.p2.z * 0.017453292519943295;
        glowUV -= float2(cos(orad), -sin(orad)) * u.p2.y * max(u.frame.x, 1e-3) / max(u.viewport, float2(1.0));
    }
    float glow = glowField.sample(samp, glowUV).a * intensity;

    // Echoes: copy k shows the light that was k steps away, so sample against the direction.
    // Echoes: ghost copies of the core (coloured between the light and the glow by echoTint) and their
    // own glow (which adds glow strength). They sit behind the core with the glow.
    int count = clamp(int(rint(u.p1.x)), 0, 24);
    float echoGlow = 0.0;
    float3 echoRGB = float3(0.0);
    float echoA = 0.0;
    float echoTint = clamp(u.p2.x, 0.0, 1.0);
    if (count > 0) {
        float ps = max(u.frame.x, 1e-3);
        float rad = u.p1.z * 0.017453292519943295;
        float2 stepUV = float2(cos(rad), -sin(rad)) * u.p1.y * ps / max(u.viewport, float2(1.0));
        float decay = clamp(u.p1.w, 0.0, 1.0);
        float weight = 1.0;
        for (int k = 1; k <= count; k++) {
            weight *= decay;
            float2 at = in.uv - stepUV * float(k);
            float4 copy = sampleLayer(coreTex, samp, at).c;
            float w = weight * max(u.p0.z, 0.0);
            echoRGB += mix(copy.rgb, copy.a * u.color.rgb, echoTint) * w;
            echoA += copy.a * w;
            echoGlow += glowField.sample(samp, at).a * intensity * max(u.p0.w, 0.0) * weight;
        }
    }

    // The layer under the core: the glow and the echo trails. Where they pile up they saturate smoothly
    // (1 - e^-x) instead of clipping. They saturate as one strength, then take the colour, so the hue is
    // the same at every distance (per-channel saturation turns it yellow).
    // Streak: adds glow strength along one direction; its colour runs from the glow colour toward the light's
    // own colour by `tint`.
    float streakAmount = max(hx.s0.x, 0.0);
    float4 streak = float4(0.0);
    float4 extrude = float4(0.0);
    bool extrudeMode = hx.s2.w > 0.5;
    if (streakAmount > 0.0 && !extrudeMode) {
        streak = haloStreak(coreTex, samp, in.uv, u.viewport, max(u.frame.x, 1e-3), hx) * streakAmount;
    }
    float glowStrength = 1.0 - exp(-(glow + echoGlow + streak.a));
    // Gradient glow: near the edge the glow takes nearColor (p3, alpha = amount), fading to color outward.
    float nearAmount = clamp(u.p3.a, 0.0, 1.0);
    float3 glowColor = u.color.rgb;
    if (nearAmount > 0.0) {
        float f = glowField.sample(samp, glowUV).a;
        glowColor = mix(u.color.rgb, u.p3.rgb, nearAmount * smoothstep(0.25, 0.95, f));
    }
    float ghostA = 1.0 - exp(-echoA);
    float3 ghost = echoA > 1e-4 ? echoRGB / echoA * ghostA : float3(0.0);
    if (streakAmount > 0.0 && extrudeMode) {
        // The extrusion sits with the echoes in front of the glow, behind the letter. Amount scales its opacity.
        extrude = haloExtrude(coreTex, samp, in.uv, u.viewport, max(u.frame.x, 1e-3), hx, glowColor);
        extrude *= min(streakAmount, 1.0);
        ghost = extrude.rgb + ghost * (1.0 - extrude.a);
        ghostA = extrude.a + ghostA * (1.0 - extrude.a);
    }
    // Ghost copies over the glow (both behind the core).
    // Glow colour weighted by the share each source adds: the round glow and echoes in glowColor, the streak
    // between glowColor and the light's colour.
    float glowShare = glow + echoGlow;
    float3 streakColor = mix(glowColor * streak.a, streak.rgb, clamp(hx.s1.w, 0.0, 1.0));
    float3 mixedColor = (glowColor * glowShare + streakColor) / max(glowShare + streak.a, 1e-5);
    float3 under = ghost + mixedColor * glowStrength * (1.0 - ghostA);
    float underA = ghostA + glowStrength * (1.0 - ghostA);
    float4 result;
    if (u.p0.y > 0.5) {
        // Over: the glow also lies on the core (screen), for light that blooms past its own edge.
        float3 rgb = core.rgb + under * (1.0 - clamp(core.rgb, 0.0, 1.0));
        result = float4(rgb, max(core.a, underA));
    } else {
        // Behind (outer glow): the core covers the glow, so the light keeps its own colour.
        result = float4(core.rgb + under * (1.0 - core.a), core.a + underA * (1.0 - core.a));
    }
    return writeLayer(Premul{result});
}

// ── Wave Warp (native, no web original) ──────────────────────────────────────────────────────
// A transverse wave that bends the child (as After Effects' Wave Warp): pixels move across the
// direction the wave travels. Sizes are canvas px, so the bend is the same at every render size.
// p0 = (amplitude, wavelength, direction deg, phase deg). p1 = (shape, speed cycles/s, turbulence, edges).
// shape: 0 sine, 1 triangle, 2 square (softened), 3 smooth noise. edges: 0 clamp, 1 transparent.
float waveShape(float x, int shape, float seed) {
    float t = fract(x);
    switch (shape) {
    case 1: return 1.0 - 4.0 * abs(t - 0.5);
    case 2: return clamp(sin(x * 6.2831853) * 4.0, -1.0, 1.0);
    case 3: return grainPerlin(float2(x * 1.7, seed), 31.0) * 1.4;
    default: return sin(x * 6.2831853);
    }
}

fragment float4 fragment_WaveWarp(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float ps = max(u.frame.x, 1e-3);
    float2 canvasPixel = in.uv * u.viewport / ps;
    float rad = u.p0.z * 0.017453292519943295;
    // Travel direction in screen space (90 = up); the bend is perpendicular to it.
    float2 travel = float2(cos(rad), -sin(rad));
    float2 across = float2(-travel.y, travel.x);
    float wavelength = max(u.p0.y, 1.0);
    float along = dot(canvasPixel, travel) / wavelength + u.p0.w / 360.0 + u.p1.y * u.time;
    int shape = clamp(int(rint(u.p1.x)), 0, 3);
    float wave = waveShape(along, shape, 3.0);
    // Turbulence: a second, slower wave along the bend direction makes the lines irregular.
    float turbulence = max(u.p1.z, 0.0);
    if (turbulence > 0.0) {
        float cross = dot(canvasPixel, across) / (wavelength * 1.7);
        wave += turbulence * grainPerlin(float2(along * 0.6, cross) + 11.0, 37.0);
    }
    float2 shiftPx = across * wave * u.p0.x;
    float2 uv = in.uv - shiftPx * ps / max(u.viewport, float2(1.0));
    if (u.p1.w > 0.5 && (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0)) {
        return writeLayer(clearLayer());
    }
    return writeLayer(sampleLayer(child, samp, uv));
}

// ── Ripple (native, no web original) ─────────────────────────────────────────────────────────
// Concentric water rings over the child. Light through a rippled surface bends with the surface slope, so each
// pixel moves along the radius by cos(phase): the rings show as lines of stretch and squeeze, with no added light
// unless crest is on. Sizes are canvas px, so the rings are round and the same at every render size.
// p0 = (centre x, centre y (uv, y down), wavelength px, amplitude px).
// p1 = (speed cycles/s outward, phase deg, decay per ring, edges: 0 clamp, 1 mirror, 2 transparent).
// p2 = (crest 0..1, chroma 0..1, 0, 0).
// p2 = (crest 0..1, chroma 0..3, pattern: 0 rings, 1 field, field inner distance px). p3 = (gravity px, gravity reach px, gravity hold px, 0).
// RippleExtra e[0] = (audio on, gain px, trail s, band); e[241] = source (0 point | 1 bars, bands, width uv, 0).
// Point: e[1..16] = 64 peak levels, sample k around time - k * trail / 63.
// Bars: band b, sample k (around time - k * trail / 23) is float b * 24 + k from e[1].
// e[242], e[243] = glow colours 1 and 2, linear rgb; e[244] = (glow amount, threshold, gain, 0).
struct RippleExtra {
    float4 e[245];
};

/// The audio level a ring carries `delay` seconds after it left the centre (linear between history samples).
float rippleLevel(constant RippleExtra& x, float delay) {
    float k = clamp(delay / max(x.e[0].z, 1e-3) * 63.0, 0.0, 63.0);
    int i = min(int(k), 62);
    float a = x.e[1 + i / 4][i % 4];
    float b = x.e[1 + (i + 1) / 4][(i + 1) % 4];
    return mix(a, b, k - float(i));
}

float rippleBarSample(constant RippleExtra& x, int band, int k) {
    int i = band * 24 + k;
    return x.e[1 + i / 4][i % 4];
}

/// The level a wave carries `delay` seconds after it left the bars at `s` (0 left end, 1 right end): linear between the two
/// nearest bands and the two nearest history samples.
float rippleBarLevel(constant RippleExtra& x, float s, float delay) {
    int n = max(int(x.e[241].y), 1);
    float t = clamp(s * float(n) - 0.5, 0.0, float(n - 1));
    int b0 = int(t);
    int b1 = min(b0 + 1, n - 1);
    float k = clamp(delay / max(x.e[0].z, 1e-3) * 23.0, 0.0, 23.0);
    int k0 = min(int(k), 22);
    float fk = k - float(k0);
    float l0 = mix(rippleBarSample(x, b0, k0), rippleBarSample(x, b0, k0 + 1), fk);
    float l1 = mix(rippleBarSample(x, b1, k0), rippleBarSample(x, b1, k0 + 1), fk);
    return mix(l0, l1, t - float(b0));
}

/// Smooth noise in -1...1 for the field pattern: two octaves of value noise.
float rippleField(float2 p) {
    return (valueNoise(p) * 0.6 + valueNoise(p * 2.03 + float2(17.3, 5.1)) * 0.4) * 2.0 - 1.0;
}

/// Mirrored repeat of a uv coordinate: 1.2 reads 0.8, -0.1 reads 0.1.
float rippleMirror(float v) {
    float t = fmod(abs(v), 2.0);
    return t > 1.0 ? 2.0 - t : t;
}

fragment float4 fragment_Ripple(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant RippleExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 canvas = u.viewport / max(u.frame.x, 1e-3);
    bool bars = x.e[241].x > 0.5;
    // A bars source is a horizontal segment (the bars of an AudioSpectrum): distance and direction are from its
    // nearest point, so the waves leave each bar upward and downward and round the two ends.
    float halfWidth = bars ? x.e[241].z * 0.5 : 0.0;
    float nearX = clamp(in.uv.x, u.p0.x - halfWidth, u.p0.x + halfWidth);
    float2 d = (in.uv - float2(nearX, u.p0.y)) * canvas;
    float r = length(d);
    float wavelength = max(u.p0.z, 1.0);
    float speed = u.p1.x;
    float amplitude = u.p0.w;
    float level = 0.0;
    float glowLevel = 0.0;
    if (x.e[0].x > 0.5) {
        // A ring carries the level of the moment it left the source: the delay is the distance over the ring speed.
        // Past the reach (trail x ring speed) the history has no level, so the sound fades out there.
        float velocity = abs(speed) * wavelength;
        float delay = velocity > 1e-3 ? r / velocity : 0.0;
        float reach = 1.0 - smoothstep(0.85, 1.0, delay / max(x.e[0].z, 1e-3));
        float s = halfWidth > 0.0 ? (nearX - (u.p0.x - halfWidth)) / (2.0 * halfWidth) : 0.5;
        level = (bars ? rippleBarLevel(x, s, delay) : rippleLevel(x, delay)) * reach;
        amplitude += x.e[0].y * level;
    }
    float phase = (r / wavelength - speed * u.time + u.p1.y / 360.0) * 6.2831853;
    bool field = u.p2.z > 0.5;
    float2 shift;
    float strength;
    if (field) {
        // Field: a smooth noise displacement (cells one wavelength wide) that drifts at `speed` cells/s, bent by the
        // same strength as the rings and fading with distance from the source.
        // `inner` px clear around the source: the field rises to full there and fades with decay beyond it.
        float inner = max(u.p2.w, 0.0);
        strength = amplitude * smoothstep(0.0, max(inner, 1.0), r) * exp(-max(u.p1.z, 0.0) * max(r - inner, 0.0) / wavelength);
        float2 g = in.uv * canvas / wavelength;
        float t = speed * u.time;
        float2 n = float2(rippleField(g + float2(0.0, t)), rippleField(g + float2(31.7, 11.3) - float2(0.7 * t, 0.0)));
        shift = n * strength / canvas;
    } else {
        // Decay fades the rings with distance (per wavelength); the centre fades in over half a wavelength, where the
        // radius has no direction.
        float envelope = exp(-max(u.p1.z, 0.0) * r / wavelength) * smoothstep(0.0, 0.5 * wavelength, r);
        strength = amplitude * envelope;
        float2 dir = d / max(r, 1e-3);
        shift = dir * cos(phase) * strength / canvas;
    }
    if (u.p3.x > 0.0) {
        // Gravity: the picture is drawn in toward the source as much as the sound there now (each bar's live level, no
        // travel delay). It holds full strength `hold` px around the source (under the bars and a little past them),
        // then decays exponentially (reach px per e-fold). It rises from 0 at the source line, where the direction to
        // the source has no meaning.
        float reachPx = max(u.p3.y, 1.0);
        float hold = max(u.p3.z, 0.0);
        float live = 1.0;
        if (x.e[0].x > 0.5) {
            float s = halfWidth > 0.0 ? (nearX - (u.p0.x - halfWidth)) / (2.0 * halfWidth) : 0.5;
            live = bars ? rippleBarLevel(x, s, 0.0) : rippleLevel(x, 0.0);
        }
        float fall = r <= hold ? 1.0 : exp(-(r - hold) / reachPx);
        float pull = u.p3.x * live * fall * smoothstep(0.0, max(0.5 * hold, 0.25 * reachPx), r);
        shift -= d / max(r, 1e-3) * pull / canvas;
        // The glow reads a wider average of the bars than the pull (wider further out), so it spreads as soft light
        // instead of a column per bar.
        float soft = live;
        if (bars && x.e[0].x > 0.5) {
            float s0 = halfWidth > 0.0 ? (nearX - (u.p0.x - halfWidth)) / (2.0 * halfWidth) : 0.5;
            float spread = 0.04 + r / max(canvas.x * 2.0 * halfWidth, 1.0) * 0.5;
            soft = 0.0;
            for (int k = -3; k <= 3; k++) {
                soft += rippleBarLevel(x, saturate(s0 + float(k) / 3.0 * spread), 0.0) * (4.0 - abs(float(k)));
            }
            soft /= 16.0;
        }
        glowLevel = soft * fall;
    }
    float2 uv = in.uv - shift;
    int edges = int(rint(u.p1.w));
    if (edges == 2 && (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0)) {
        return writeLayer(clearLayer());
    }
    float chroma = u.p2.y;
    Premul p;
    if (chroma > 0.0) {
        // Chroma splits red and blue along the shift: red bends further, blue less (above 1, blue bends the other way),
        // so colour fringes show only where a wave bends the picture.
        float2 uvR = in.uv - shift * (1.0 + chroma);
        float2 uvB = in.uv - shift * (1.0 - chroma);
        if (edges == 1) {
            uv = float2(rippleMirror(uv.x), rippleMirror(uv.y));
            uvR = float2(rippleMirror(uvR.x), rippleMirror(uvR.y));
            uvB = float2(rippleMirror(uvB.x), rippleMirror(uvB.y));
        }
        float4 g = sampleLayer(child, samp, uv).c;
        p = Premul{float4(sampleLayer(child, samp, uvR).c.r, g.g, sampleLayer(child, samp, uvB).c.b, g.a)};
    } else {
        if (edges == 1) { uv = float2(rippleMirror(uv.x), rippleMirror(uv.y)); }
        p = sampleLayer(child, samp, uv);
    }
    if (x.e[244].x > 0.0) {
        // Glow: the gravity area takes the tip colours of the bars above it. As in AudioSpectrum tips, colour 1 comes
        // in as the bar (live level x gain) passes the threshold and colour 2 halfway from there to the top, and the
        // colour fades with the gravity pull. It is added as light, so dark areas take it most.
        float live = glowLevel * x.e[244].z;
        float th = x.e[244].y;
        float a1 = smoothstep(th, th + 0.12, live);
        float th2 = th + (1.0 - th) * 0.5;
        float a2 = smoothstep(th2, th2 + 0.12, live);
        float3 tint = mix(x.e[242].rgb * a1, x.e[243].rgb, a2);
        p.c.rgb += tint * x.e[244].x * saturate(glowLevel * 1.5) * p.c.a;
    }
    float crest = field ? 0.0 : u.p2.x;
    if (crest > 0.0) {
        // A soft white line on each crest, as light catching the top of a wave; it grows with the ring height.
        float lift = crest * pow(saturate(sin(phase)), 6.0) * saturate(abs(strength) / 12.0);
        p.c.rgb += lift * p.c.a;
    }
    return writeLayer(p);
}

// ── SoundForm (native, no web original) ─────────────────────────────────────────────────────
// A liquid gradient form that the sound shapes, after a looping motion study: a rounded-square form with a light
// band that sweeps and turns through it, colour fringes on its glass rim, and colours that drift through a palette.
// It is a filter: the child picture shows through the form, bent like glass, and bends toward the form when it is loud.
// The top and bottom edges follow the spectrum (band 0 at the left, or at the centre with `mirror`), so the form replaces
// a bar visualizer.
// Coordinates: canvas (design) pixels, y down. The extra block is `SoundFormExtra`; `SceneComposer.soundFormExtended`
// documents each vector, and `SceneComposer.withAudio` writes the bands (e[15...30]) and the mean level (e[4].z).

struct SoundFormExtra {
    float4 e[31];
};

/// The band level at `s` (0 left edge, 1 right edge): a soft average over the nearest seven bands (weights 1 to 4),
/// smooth between bands, so the outline rises in rounded lobes and not in steps.
float soundFormLevel(constant SoundFormExtra& x, float s) {
    int n = clamp(int(x.e[3].z), 2, 64);
    float level = 0.0;
    for (int k = -3; k <= 3; k++) {
        // With mirror, taps past the centre reflect back, so the centre has no crease.
        float sk = s + float(k) * 1.2 / float(n);
        float pos = saturate(x.e[4].w > 0.5 ? abs(sk) : sk) * float(n - 1);
        int i = min(int(pos), n - 2);
        float t = pos - float(i);
        t = t * t * (3.0 - 2.0 * t);
        float a = x.e[15 + i / 4][i % 4];
        float b = x.e[15 + (i + 1) / 4][(i + 1) % 4];
        level += mix(a, b, t) * (4.0 - abs(float(k)));
    }
    return level / 16.0;
}

/// The shape metric at `q` (px from the centre): 1 on the outline, below 1 inside. A superellipse whose half height at
/// each x grows with the band there (`bulge`), whose half width grows with the mean level, and whose outline wobbles
/// slowly with `wobble` noise.
float soundFormMetric(constant SoundFormExtra& x, float2 q, float2 halfSize, float time, float wobble) {
    // Mirror: band 0 at the centre and the high bands at both ends, so the form stays symmetric under centred type.
    float s = x.e[4].w > 0.5 ? saturate(abs(q.x) / max(halfSize.x, 1.0)) : saturate(0.5 + 0.5 * q.x / max(halfSize.x, 1.0));
    float bulge = x.e[1].y;
    float2 h = float2(halfSize.x * (1.0 + 0.2 * bulge * x.e[4].z), halfSize.y * (1.0 + bulge * soundFormLevel(x, s)));
    float n = x.e[1].x;
    float2 a = abs(q) / max(h, float2(1.0));
    float m = pow(pow(a.x, n) + pow(a.y, n), 1.0 / n);
    float angle = atan2(q.y / max(h.y, 1.0), q.x / max(h.x, 1.0));
    float2 ring = float2(cos(angle), sin(angle)) * 1.3;
    return m * (1.0 + wobble * (valueNoise(ring + float2(time * 0.35, 3.1)) - 0.5));
}

/// Colour `k` of the random sequence through `count` palette colours: each block of `count` steps is a shuffle
/// (from the seed), and a block that would start with the colour that ended the last one swaps its first two. So no
/// colour shows twice in a row, and every colour comes back once per block.
int soundFormShuffle(int block, int i, int count, float seed) {
    int p[8] = {0, 1, 2, 3, 4, 5, 6, 7};
    for (int j = count - 1; j > 0; j--) {
        int r = min(int(hash21(float2(float(block) * 1.37 + seed * 7.13, float(j) * 3.71 + 0.5)) * float(j + 1)), j);
        int keep = p[j];
        p[j] = p[r];
        p[r] = keep;
    }
    return p[clamp(i, 0, 7)];
}

int soundFormPick(int k, int count, float seed) {
    if (count <= 1) { return 0; }
    int block = k >= 0 ? k / count : (k - count + 1) / count;
    int i = k - block * count;
    if (count == 2) { return (k + int(hash21(float2(seed, 1.0)) * 2.0)) & 1; }
    if (i < 2 && soundFormShuffle(block, 0, count, seed) == soundFormShuffle(block - 1, count - 1, count, seed)) {
        return soundFormShuffle(block, 1 - i, count, seed);
    }
    return soundFormShuffle(block, i, count, seed);
}

/// The palette colour `offset` steps after the current one at `time`, crossfading into the next in the last part of
/// each cycle.
float3 soundFormColor(constant SoundFormExtra& x, float time, int offset) {
    int count = clamp(int(x.e[2].z), 1, 8);
    float steps = time / max(x.e[2].x, 0.1) + x.e[2].y * 0.37;
    int k = int(floor(steps)) + offset;
    float fade = smoothstep(0.55, 1.0, fract(steps));
    float3 a = x.e[7 + soundFormPick(k, count, x.e[2].y)].rgb;
    float3 b = x.e[7 + soundFormPick(k + 1, count, x.e[2].y)].rgb;
    return mix(a, b, fade);
}

/// Lobes shape: a row of soft lens lobes along a centre line, as a sound wave drawn as discs. Each lobe's height
/// follows its band (mirrored or left to right) under an envelope that tapers to the ends; each lobe spins about its
/// vertical axis (`spin`), narrowing as it turns edge-on, when its core goes dark and its rim stays bright. Colour runs
/// from the lead colour in the core through the accent to the edge colour (`edgeColor`) in the soft outer glow; outer lobes lean
/// toward the accent. Returns premultiplied colour and coverage of the lobes alone.
float4 soundFormLobes(constant SoundFormExtra& x, float2 q, float2 halfSize, float t, float3 lead, float3 accent,
                      float3 third) {
    int count = clamp(int(x.e[5].y), 1, 15);
    float spacing = 2.0 * halfSize.x / float(count);
    bool mirror = x.e[4].w > 0.5;
    float3 rgb = float3(0.0);
    float keep = 1.0;
    for (int i = 0; i < count; i++) {
        float cx = -halfSize.x + spacing * (float(i) + 0.5);
        float u = cx / max(halfSize.x, 1.0);
        float s = mirror ? abs(u) : 0.5 + 0.5 * u;
        float lv = soundFormLevel(x, s);
        float env = exp(-2.4 * u * u);
        float h = halfSize.y * env * (0.35 + x.e[1].y * lv * 1.2) + 2.0;
        float phase = t * x.e[5].z * (0.7 + 0.6 * hash21(float2(float(i), 7.0 + x.e[2].y))) + float(i) * 1.7 + lv * 1.2;
        float c = abs(cos(phase));
        float w = spacing * (0.4 + 0.5 * c) * (0.8 + 0.4 * env);
        float2 d = float2((q.x - cx) / w, q.y / h);
        float r = length(d);
        if (r > 2.2) { continue; }
        float body = 1.0 - smoothstep(0.5, 1.0, r);
        float halo = exp(-max(r - 0.8, 0.0) * 4.0) * (1.0 - body);
        // Edge-on, the disc shows its rim: the core darkens in a column down its middle.
        float hollow = mix(1.0, smoothstep(0.1, 0.8, abs(d.x)), (1.0 - c) * 0.92);
        float3 core = mix(lead, accent, saturate(abs(u) * 1.1));
        float3 col = mix(core * 1.15, accent, smoothstep(0.35, 0.85, r));
        col = mix(col, x.e[6].rgb * 1.2, smoothstep(0.6, 1.0, r));
        col += lead * 0.35 * exp(-r * r * 5.0) * hollow;
        float a = saturate(body * mix(0.15, 0.95, hollow) + halo * 0.8);
        rgb = rgb * (1.0 - a * 0.4) + col * a;
        keep *= 1.0 - a;
    }
    // The centre line: thin and bright, fading toward the ends, with a soft glow in the third colour.
    float lineK = x.e[5].w * (1.0 - smoothstep(halfSize.x * 0.75, halfSize.x * 1.05, abs(q.x)));
    float core = exp(-abs(q.y) / 0.9) * lineK;
    float glowLine = exp(-abs(q.y) / 6.0) * lineK * 0.5;
    rgb += mix(third, float3(1.0), 0.6) * core + x.e[6].rgb * glowLine;
    keep *= 1.0 - saturate(core + glowLine);
    return float4(rgb, 1.0 - keep);
}

/// One blob of the blobs shape: its centre, its radii and its band level. Blob `i` of `count` sits at its slot along the
/// centre line and drifts about it; its height follows its band under an envelope that tapers to the ends.
struct SoundFormBlob { float2 c; float2 r; float level; };

SoundFormBlob soundFormBlob(constant SoundFormExtra& x, int i, int count, float2 halfSize, float t) {
    float spacing = 2.0 * halfSize.x / float(count);
    float h = hash21(float2(float(i), 3.0 + x.e[2].y));
    float slot = -halfSize.x + spacing * (float(i) + 0.5);
    float u = slot / max(halfSize.x, 1.0);
    float lv = soundFormLevel(x, x.e[4].w > 0.5 ? abs(u) : 0.5 + 0.5 * u);
    float env = exp(-2.0 * u * u);
    float drift = spacing * 0.3 * sin(t * (0.45 + 0.35 * h) + float(i) * 2.1);
    SoundFormBlob b;
    b.c = float2(slot + drift, halfSize.y * 0.05 * sin(t * (0.9 + 0.5 * h) + float(i) * 1.3) * (0.4 + lv));
    b.r = float2(spacing * (0.42 + 0.22 * lv), halfSize.y * env * (0.28 + x.e[1].y * lv * 1.2) + 4.0);
    b.level = lv;
    return b;
}

/// The blobs field at `q`: a sum of soft elliptical blobs (each 0.5 at its radius) that merge where they meet, two
/// satellites per blob that orbit it and pinch off and rejoin as the sound moves (`spin` sets their speed), and a
/// thin bridge along the centre line, so the whole form stays one connected shape. The edge is the 0.5 contour.
float soundFormBlobField(constant SoundFormExtra& x, float2 q, float2 halfSize, float t) {
    int count = clamp(int(x.e[5].y), 1, 15);
    float f = 0.0;
    for (int i = 0; i < count; i++) {
        SoundFormBlob b = soundFormBlob(x, i, count, halfSize, t);
        float2 d = (q - b.c) / b.r;
        f += exp(-dot(d, d) * 0.6931);
        for (int j = 0; j < 2; j++) {
            float a = t * x.e[5].z * (0.8 + 0.5 * hash21(float2(float(i), float(j) + 9.0))) + float(j) * 3.1416
                + float(i) * 0.9;
            float2 sc = b.c + float2(cos(a) * b.r.x * 1.0, sin(a) * b.r.y * (0.85 + 0.5 * b.level));
            float sr = min(b.r.x, b.r.y) * (0.4 + 0.3 * b.level) + 2.0;
            float2 sd = (q - sc) / sr;
            f += 0.8 * exp(-dot(sd, sd) * 0.6931);
        }
    }
    float bridgeY = (q.y) / (halfSize.y * 0.06 + 3.0);
    f += 0.7 * exp(-bridgeY * bridgeY * 0.6931) * (1.0 - smoothstep(halfSize.x * 0.7, halfSize.x * 1.0, abs(q.x)));
    return f;
}

/// The colour inside the blobs at `q`: the blobs' palette colours, each blob one colour of the cycle, blended by how
/// much each blob adds to the field there, so colours flow into each other where blobs merge.
float3 soundFormBlobColor(constant SoundFormExtra& x, float2 q, float2 halfSize, float t) {
    int count = clamp(int(x.e[5].y), 1, 15);
    float3 sum = float3(0.0);
    float weight = 1e-4;
    for (int i = 0; i < count; i++) {
        SoundFormBlob b = soundFormBlob(x, i, count, halfSize, t);
        float2 d = (q - b.c) / (b.r * 1.3);
        float w = exp(-dot(d, d) * 0.6931);
        sum += soundFormColor(x, t, i % 5) * w;
        weight += w;
    }
    return sum / weight;
}

fragment float4 fragment_SoundForm(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant SoundFormExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float amount = x.e[3].w;
    Premul source = sampleLayer(child, samp, in.uv);
    if (amount <= 0.0) {
        return writeLayer(source);
    }
    float2 canvas = u.viewport / max(u.frame.x, 1e-3);
    float2 pos = in.uv * canvas;
    float2 center = x.e[0].xy * canvas;
    // The form grows into place with `amount`.
    float2 halfSize = x.e[0].zw * canvas * 0.5 * (0.8 + 0.2 * amount);
    float level = x.e[4].z;
    float flow = x.e[2].w;
    float t = u.time;
    float2 q = pos - center;
    if (x.e[5].x > 1.5) {
        // Blobs: one connected form. The field's gradient gives the edge distance and the surface normal.
        float e = 1.5;
        float f = soundFormBlobField(x, q, halfSize, t);
        float2 grad = float2(soundFormBlobField(x, q + float2(e, 0.0), halfSize, t) - f,
                             soundFormBlobField(x, q + float2(0.0, e), halfSize, t) - f) / e;
        float gl = max(length(grad), 1e-4);
        float dist = (f - 0.5) / gl;
        float2 normal = -grad / gl;
        // The picture bends toward the form's edge, as much as the sound is loud.
        float reachPx = max(x.e[4].x, 0.0) * halfSize.y * 0.5 + 1.0;
        float2 shift = -normal * x.e[1].z * amount * (0.2 + 1.2 * level) * exp(-abs(dist) / reachPx);
        float chromaB = x.e[4].y * (0.6 + 1.4 * level);
        float2 uvB = shift / canvas;
        float4 gB = sampleLayer(child, samp, in.uv + uvB).c;
        float4 picture = float4(sampleLayer(child, samp, in.uv + uvB * (1.0 + chromaB)).c.r, gB.g,
                                sampleLayer(child, samp, in.uv + uvB * (1.0 - chromaB)).c.b, gB.a);
        float3 edgeC = x.e[6].rgb;
        float3 col = soundFormBlobColor(x, q, halfSize, t);
        // Inside: the colour brightens toward the thick middle and shimmers slowly; a band of the edge colour lines
        // the rim, and a soft highlight sits on the upper-left of the surface.
        float depth = saturate(dist / max(halfSize.y * 0.35, 1.0));
        float shimmer = valueNoise(q / max(halfSize.y * 0.6, 1.0) + float2(t * flow * 3.0, -t * flow * 2.0));
        // Shallow parts take a deeper, more saturated tone, so the form reads as a rounded body.
        float3 fill = mix(mix(col, col * col, 0.55), col * 1.1, sqrt(depth))
            * (0.95 + 0.2 * (shimmer - 0.5) + 0.2 * level);
        float rimPx = x.e[1].w;
        float rimBand = exp(-max(dist, 0.0) / max(rimPx, 0.5));
        fill = mix(fill, edgeC * 1.3 + col * 0.2, rimBand * 0.7);
        float lit = pow(saturate(dot(normal, normalize(float2(0.6, 0.8)))), 3.0) * (1.0 - depth);
        fill += float3(1.0) * lit * 0.25;
        float cover = smoothstep(-1.0, 1.0, dist) * x.e[3].y * amount;
        float glowOut = x.e[3].x * (0.25 + 0.75 * level) * exp(min(dist, 0.0) / max(rimPx * 2.5, 1.0))
            * (1.0 - smoothstep(-1.0, 1.0, dist));
        float lineK = x.e[5].w * (1.0 - smoothstep(halfSize.x * 0.75, halfSize.x * 1.05, abs(q.x)));
        float core = exp(-abs(q.y) / 0.9) * lineK * (1.0 - 0.6 * smoothstep(0.0, 6.0, dist));
        float4 outC = picture * (1.0 - cover) + float4(fill, 1.0) * cover;
        outC.rgb += (edgeC * glowOut + mix(col, float3(1.0), 0.6) * core) * amount;
        outC.a = max(outC.a, saturate(cover + glowOut * amount + core * amount));
        return writeLayer(mixLayer(source, Premul{outC}, saturate(amount * 4.0)));
    }
    if (x.e[5].x > 0.5) {
        float3 lead = soundFormColor(x, t, 0);
        float3 accent = soundFormColor(x, t, 1);
        float3 third = soundFormColor(x, t, 2);
        // The picture bends toward the centre line near the lobes, as much as the sound is loud.
        float reachPx = max(x.e[4].x, 0.0) * halfSize.y;
        float across = 1.0 - smoothstep(halfSize.x * 0.7, halfSize.x * 1.25, abs(q.x));
        float bend = reachPx > 0.0 ? exp(-abs(q.y) / reachPx) * across : 0.0;
        float2 lobeShift = float2(0.0, sign(q.y)) * x.e[1].z * amount * (0.2 + 1.2 * level) * bend;
        float chromaL = x.e[4].y * (0.6 + 1.4 * level);
        float2 uvL = lobeShift / canvas;
        float4 gl = sampleLayer(child, samp, in.uv + uvL).c;
        Premul bentL = Premul{float4(sampleLayer(child, samp, in.uv + uvL * (1.0 + chromaL)).c.r, gl.g,
                                     sampleLayer(child, samp, in.uv + uvL * (1.0 - chromaL)).c.b, gl.a)};
        float4 lobes = soundFormLobes(x, q, halfSize, t, lead, accent, third);
        float k = x.e[3].y * amount;
        Premul out = Premul{bentL.c * (1.0 - lobes.a * k) + float4(lobes.rgb, lobes.a) * k};
        return writeLayer(mixLayer(source, out, saturate(amount * 4.0)));
    }
    float wobble = 0.05;
    float m = soundFormMetric(x, q, halfSize, t, wobble);
    float minHalf = max(min(halfSize.x, halfSize.y), 1.0);

    // The outline normal, from the metric's slope (one pixel steps).
    float2 grad = float2(soundFormMetric(x, q + float2(1.0, 0.0), halfSize, t, wobble) - soundFormMetric(x, q - float2(1.0, 0.0), halfSize, t, wobble),
                         soundFormMetric(x, q + float2(0.0, 1.0), halfSize, t, wobble) - soundFormMetric(x, q - float2(0.0, 1.0), halfSize, t, wobble));
    float slope = max(length(grad) * 0.5, 1e-5);
    float2 normal = grad / max(length(grad), 1e-6);
    // Signed distance to the outline in px (negative inside), from the metric and its slope.
    float dist = (m - 1.0) / slope;

    // Glass: inside, the picture bends outward near the rim like a lens. Outside, it is pulled toward the form as far as
    // `reach` half heights, as much as the sound is loud.
    float refraction = x.e[1].z * amount;
    float2 shift = float2(0.0);
    if (dist < 0.0) {
        float lens = 1.0 - smoothstep(0.0, minHalf * 0.9, -dist);
        shift = normal * refraction * lens * lens;
    } else {
        float reach = max(x.e[4].x, 0.0) * minHalf;
        float pull = reach > 0.0 ? exp(-dist / reach) * smoothstep(0.0, 6.0, dist) : 0.0;
        shift = -normal * refraction * (0.25 + 1.5 * level) * pull;
    }
    float chroma = x.e[4].y * (0.6 + 1.4 * level);
    float2 uvShift = shift / canvas;
    float4 g = sampleLayer(child, samp, in.uv + uvShift).c;
    Premul bent = Premul{float4(sampleLayer(child, samp, in.uv + uvShift * (1.0 + chroma)).c.r, g.g,
                                sampleLayer(child, samp, in.uv + uvShift * (1.0 - chroma)).c.b, g.a)};

    // The gradient inside, as in the study: a dark core, and colour that glows in from the rim in layers (accent, then
    // the lead colour, then the third, brightest at the edge), stronger on the side that a slow light turns toward. A
    // soft light band sweeps and turns across the form; the sound widens it and pushes all of the light brighter.
    float3 lead = soundFormColor(x, t, 0);
    float3 accent = soundFormColor(x, t, 1);
    float3 third = soundFormColor(x, t, 2);
    float depth = saturate(-dist / (minHalf * 0.85));
    float sideTurn = t * flow * 0.9 + x.e[2].y;
    float facing = 0.55 + 0.45 * dot(normal, float2(cos(sideTurn), sin(sideTurn)));
    float edge = pow(1.0 - depth, 1.6) * (0.55 + 0.45 * facing) * (0.95 + 0.5 * level);
    float3 core = lead * 0.035 + float3(0.006, 0.007, 0.012);
    float3 fillColor = core;
    fillColor = mix(fillColor, accent * 0.5, smoothstep(0.05, 0.5, edge));
    fillColor = mix(fillColor, lead * 1.1, smoothstep(0.35, 0.8, edge));
    fillColor = mix(fillColor, third * 1.15, smoothstep(0.82, 1.1, edge));
    float2 p = q / float2(halfSize.x, halfSize.y * (1.0 + x.e[1].y * level));
    float turn = 0.7 + 0.5 * sin(t * flow * 1.7 + x.e[2].y) + 0.6 * level;
    float2 axis = float2(cos(turn), sin(turn));
    float warp = (valueNoise(p * 1.1 + float2(t * flow, -t * flow * 0.6)) - 0.5) * 0.9;
    float v = dot(p, axis) + warp;
    float sweep = 0.8 * sin(t * flow * 2.3 + x.e[2].y * 1.9);
    float width = 0.3 + 0.3 * level;
    float band = exp(-pow((v - sweep) / width, 2.0));
    float3 bandColor = mix(accent, lead, smoothstep(-width, width, v - sweep));
    fillColor = mix(fillColor, bandColor * (0.95 + 0.5 * level), band * (0.7 + 0.3 * level) * (1.0 - edge * 0.5));

    // Rim: a thin bright line on the outline with colour fringes, warm at the edge and cool just inside it (red rings
    // wider than blue), brighter with the sound.
    float rimPx = x.e[1].w;
    float ca = rimPx * (0.5 + 1.2 * level);
    float3 rimDist = float3(-dist + ca * 0.35, -dist, -dist - ca * 0.35);
    float3 rimMask = exp(-max(rimDist, float3(0.0)) / (rimPx * 0.6)) * step(float3(0.0), rimDist + 0.75);
    float3 rimColor = rimMask * mix(float3(1.0), third, 0.4) * (0.5 + 0.7 * level);

    float aa = 1.0;
    float cover = (1.0 - smoothstep(-aa, aa, dist)) * x.e[3].y * amount;
    Premul result = Premul{bent.c * (1.0 - cover) + float4(fillColor, 1.0) * cover};
    result.c.rgb += rimColor * cover;
    // Glow: soft light outside the outline in the accent colour, as wide as `glow` half heights.
    float glowWidth = max(x.e[3].x, 1e-3) * minHalf;
    float glow = dist > 0.0 ? exp(-dist / glowWidth) : 1.0 - cover;
    result.c.rgb += mix(accent, lead, 0.4) * glow * (0.2 + 0.6 * level) * amount * step(1e-4, x.e[3].x) * result.c.a;
    return writeLayer(mixLayer(source, result, saturate(amount * 4.0)));
}

// ── Warp (native, no web original) ───────────────────────────────────────────────────────────
// The envelope warps of Photoshop Warp Text and Illustrator Envelope Distort: a named style with a
// Bend, then Horizontal and Vertical Distortion (perspective), inside a box placed on the canvas.
// The warp is a forward map from the source box to the warped box; each output pixel finds its
// source point with Newton iterations (numerical Jacobian), so every style is exact, not a guess.
// Box coordinates: x across the box (-1..1, scaled by its aspect), y up (-1..1).
// p0 = (style, bend, horizontal, vertical). p1 = (centre x, centre y, width, height) in canvas uv.
// p2 = (rotation deg, skew deg, stretch, 0). Stretch scales the source vertically before the skew.

constant float kWarpPi = 3.14159265;

float2 warpStyle(float2 s, int style, float b, float aspect) {
    float x = s.x, y = s.y;
    float u = x / aspect;               // -1..1 along the box
    switch (style) {
    case 0: {                           // arc: rows bend round a centre, letters turn radially
        if (abs(b) < 1e-4) { return s; }
        float phi = b * kWarpPi;        // total angle
        float radius = 2.0 * aspect / phi;
        float theta = x / radius;
        float r = radius + y;
        return float2(r * sin(theta), r * cos(theta) - radius);
    }
    case 1:                             // arch: rows bend, letters stay upright
        return float2(x, y + b * (1.0 - u * u) * 0.75);
    case 2:                             // bulge: the middle grows in height
        return float2(x, y * (1.0 + b * (1.0 - u * u)));
    case 3:                             // flag: an S-wave along the box
        return float2(x, y + b * 0.5 * sin(kWarpPi * u));
    case 4:                             // wave: an S-wave whose top and bottom are out of step
        return float2(x, y + b * 0.5 * sin(kWarpPi * u + y * kWarpPi * 0.5));
    case 5:                             // rise: the right end rises on a half wave
        return float2(x, y + b * 0.75 * sin(kWarpPi * 0.5 * u));
    case 6:                             // fish: one end opens, the other closes
        return float2(x, y * (1.0 + b * u * 0.6) + b * 0.25 * (1.0 - u * u));
    case 7: {                           // fisheye: a lens bulge from the centre
        float2 q = float2(u, y);
        float r2 = dot(q, q);
        float k = 1.0 + b * max(1.0 - r2 * 0.5, 0.0) * 0.6;
        return float2(x * k, y * k);
    }
    case 8:                             // inflate: both directions swell in the middle
        return float2(x * (1.0 + b * (1.0 - y * y) * 0.3), y * (1.0 + b * (1.0 - u * u) * 0.6));
    case 9:                             // squeeze: the middle pinches in height, the ends hold
        return float2(x, y * (1.0 - b * (1.0 - u * u) * 0.6));
    case 10: {                          // twist: rotation that grows toward the centre
        float2 q = float2(u, y);
        float a = b * kWarpPi * 0.5 * max(1.0 - length(q), 0.0);
        float cs = cos(a), sn = sin(a);
        return float2((u * cs - y * sn) * aspect, u * sn + y * cs);
    }
    default:
        return s;
    }
}

float2 warpForward(float2 s, int style, float b, float hd, float vd, float skew, float stretch, float aspect) {
    float2 q = float2(s.x + skew * s.y * stretch, s.y * stretch);
    q = warpStyle(q, style, b, aspect);
    // Horizontal / vertical distortion: a projective tilt, so one side comes nearer and grows.
    float w = 1.0 - 0.5 * (hd * q.x / aspect + vd * q.y);
    return q / max(w, 0.05);
}

// Warp extras at [[buffer(1)]] (BindSlot.extendedUniforms), 25 float4:
//   e[0..1] top-edge offsets (8, box heights, + up), e[2..3] bottom-edge offsets (8),
//   e[4] = (top count, bottom count, bulge count, crisp), e[5..8] bulges (x, y uv; radius canvas heights; strength),
//   e[9] = (flow amount px, flow scale px, flow stretch, flow angle deg), e[10] = (octaves, speed, seed, evolve),
//   e[11] = (flow x weight, flow y weight, 0, 0),
//   e[12..13] top-edge sideways shifts (8, box heights, + right), e[14..15] bottom-edge shifts (8),
//   e[16] = (top shift count, bottom shift count, pull count, 0),
//   e[17 + 2k] = pull k (x, y uv; radius canvas heights; twirl deg), e[18 + 2k] = (drag x px, drag y px, 0, 0).
struct WarpExtra {
    float4 e[25];
};

float warpCurve(constant float4* v, int n, float u);

// Catmull-Rom weights for 4 points at fraction f.
float4 warpCatmullWeights(float f) {
    float f2 = f * f, f3 = f2 * f;
    return 0.5 * float4(-f3 + 2.0 * f2 - f, 3.0 * f3 - 5.0 * f2 + 2.0, -3.0 * f3 + 4.0 * f2 + f, f3 - f2);
}

// One curve at a shared segment: the four points around segment i, clamped to the n values.
float warpCurveSeg(constant float4* v, int n, int i, float4 w) {
    if (n <= 0) { return 0.0; }
    if (n == 1) { return v[0].x; }
    int k0 = clamp(i - 1, 0, n - 1), k1 = clamp(i, 0, n - 1), k2 = clamp(i + 1, 0, n - 1), k3 = clamp(i + 2, 0, n - 1);
    return w.x * v[k0 >> 2][k0 & 3] + w.y * v[k1 >> 2][k1 & 3] + w.z * v[k2 >> 2][k2 & 3] + w.w * v[k3 >> 2][k3 & 3];
}

// g(u) for the 1D envelope solve, and the height fraction t(u): all four edge curves at u in one pass. Curves
// with fewer points than 8 are sampled on their own grid, so each gets its own segment.
float2 warpEnvelopeAt(constant WarpExtra& x, int nT, int nB, int nTS, int nBS, float u, float2 p, float aspect) {
    float a = clamp(u * 0.5 + 0.5, 0.0, 1.0);
    float top = 1.0, bottom = -1.0, ts = 0.0, bs = 0.0;
    if (nT > 1) { float t = a * float(nT - 1); int i = min(int(t), nT - 2); top += 2.0 * warpCurveSeg(&x.e[0], nT, i, warpCatmullWeights(t - float(i))); }
    else if (nT == 1) { top += 2.0 * x.e[0].x; }
    if (nB > 1) { float t = a * float(nB - 1); int i = min(int(t), nB - 2); bottom += 2.0 * warpCurveSeg(&x.e[2], nB, i, warpCatmullWeights(t - float(i))); }
    else if (nB == 1) { bottom += 2.0 * x.e[2].x; }
    if (nTS > 1) { float t = a * float(nTS - 1); int i = min(int(t), nTS - 2); ts = warpCurveSeg(&x.e[12], nTS, i, warpCatmullWeights(t - float(i))); }
    else if (nTS == 1) { ts = x.e[12].x; }
    if (nBS > 1) { float t = a * float(nBS - 1); int i = min(int(t), nBS - 2); bs = warpCurveSeg(&x.e[14], nBS, i, warpCatmullWeights(t - float(i))); }
    else if (nBS == 1) { bs = x.e[14].x; }
    float tf = (p.y - bottom) / max(top - bottom, 1e-3);
    return float2(u * aspect + 2.0 * mix(bs, ts, tf) - p.x, top - bottom > 1e-3 ? tf : -1e6);
}

// Envelope forward map: box (u across -1..1, v up -1..1) → the band between the edges, with the edges also
// shifted sideways (Envelope Distort mesh rows moved in 2D). Returns box units (x scaled by the aspect).
float2 warpEnvelope(float2 uv, constant WarpExtra& x, int nTop, int nBottom, int nTopShift, int nBottomShift, float aspect) {
    float t = uv.y * 0.5 + 0.5;
    float top = 1.0 + 2.0 * warpCurve(&x.e[0], nTop, uv.x);
    float bottom = -1.0 + 2.0 * warpCurve(&x.e[2], nBottom, uv.x);
    float shift = 2.0 * mix(warpCurve(&x.e[14], nBottomShift, uv.x), warpCurve(&x.e[12], nTopShift, uv.x), t);
    return float2(uv.x * aspect + shift, mix(bottom, top, t));
}

float warpCurveAt(constant float4* v, int n, int k) {
    k = clamp(k, 0, n - 1);
    return v[k / 4][k % 4];
}

// Catmull-Rom through n evenly spaced values across u in [-1, 1] (clamped ends); 0 with no values.
float warpCurve(constant float4* v, int n, float u) {
    if (n <= 0) { return 0.0; }
    if (n == 1) { return v[0].x; }
    float t = clamp((u * 0.5 + 0.5) * float(n - 1), 0.0, float(n - 1));
    int i = min(int(floor(t)), n - 2);
    float f = t - float(i);
    float p0 = warpCurveAt(v, n, i - 1), p1 = warpCurveAt(v, n, i);
    float p2 = warpCurveAt(v, n, i + 1), p3 = warpCurveAt(v, n, i + 2);
    return 0.5 * ((2.0 * p1) + (-p0 + p2) * f + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * f * f
        + (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * f * f * f);
}

// Flow: fBm of gradient noise, two channels, in anisotropic cells (stretch > 1 elongates along the angle).
float2 warpFlow(float2 p, float4 f0, float4 f1, float time) {
    float rad = f0.w * 0.017453292519943295;
    float cs = cos(rad), sn = sin(rad);
    float2 q = float2(cs * p.x + sn * p.y, -sn * p.x + cs * p.y);
    q = float2(q.x / max(f0.z, 0.05), q.y) / max(f0.y, 1e-3);
    float t = time * f1.y;
    float2 drift = float2(t * 0.37, t * 0.21) + f1.z * 7.13;
    int octaves = clamp(int(rint(f1.x)), 1, 4);
    float2 d = float2(0.0);
    float amp = 1.0, norm = 0.0;
    for (int o = 0; o < octaves; o++) {
        float evolve = t * f1.w;
        d += amp * float2(grainPerlin(q + drift + float2(0.0, evolve), 41.0 + float(o)),
                          grainPerlin(q + drift + float2(19.7, -evolve) + 3.1, 59.0 + float(o)));
        norm += amp;
        amp *= 0.5;
        q = float2x2(1.6, 1.2, -1.2, 1.6) * q;
    }
    return d / norm;
}

// Warp. Backward map, each stage inverted exactly: output pixel → liquify bulges (canvas) → box space
// (undo rotation) → flow field → envelope (top / bottom edges) → style + perspective (Newton, only when
// used) → skew / stretch → source. Sampling follows the source footprint: magnified pixels re-sharpen the
// alpha edge (crisp), minified pixels take 4 rotated-grid taps.
fragment float4 fragment_Warp(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant WarpExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    int style = clamp(int(rint(u.p0.x)), -1, 10);
    float b = u.p0.y, hd = u.p0.z, vd = u.p0.w;
    float2 centre = u.p1.xy;
    float2 halfSize = max(u.p1.zw, float2(1e-4)) * 0.5;
    float canvasAspect = u.aspect;
    float boxAspect = (halfSize.x * canvasAspect) / halfSize.y;
    float rad = u.p2.x * 0.017453292519943295;
    float skew = tan(clamp(u.p2.y, -80.0, 80.0) * 0.017453292519943295);
    float stretch = max(u.p2.z, 0.05);
    float ps = max(u.frame.x, 1e-3);
    float designHeight = u.viewport.y / ps;

    // 1. Liquify bulges, in canvas space (x scaled by the aspect so they are round).
    float2 uv = in.uv;
    int bulges = clamp(int(rint(x.e[4].z)), 0, 4);
    for (int k = 0; k < bulges; k++) {
        float4 g = x.e[5 + k];
        float2 d = float2((uv.x - g.x) * canvasAspect, uv.y - g.y);
        float r = length(d) / max(g.z, 1e-4);
        if (r < 1.0) {
            float fall = (1.0 - r * r);
            fall *= fall;
            // strength > 0 magnifies (bloat), < 0 shrinks (pucker); the centre moves least.
            d *= max(1.0 - g.w * fall, 0.05);
            uv = float2(g.x + d.x / canvasAspect, g.y + d.y);
        }
    }

    // 1b. Liquify Forward Warp pulls (drag, with an optional twirl), in canvas-height units. Content moves along
    // the drag where the Gaussian falloff is high. Integrated backward as a flow in N steps, each below the fold
    // limit, so even a strong drag stretches and never folds or tears.
    int pulls = clamp(int(rint(x.e[16].z)), 0, 4);
    if (pulls > 0) {
        float2 q = float2(uv.x * canvasAspect, uv.y);
        float bound = 0.0;
        for (int k = 0; k < pulls; k++) {
            float4 a = x.e[17 + 2 * k], d = x.e[18 + 2 * k];
            float radius = max(a.z, 1e-3);
            bound += length(d.xy) / designHeight / radius * 0.86 + abs(a.w) * 0.017453292519943295 * 1.3;
        }
        int steps = clamp(int(ceil(bound / 0.7)), 1, 24);
        float h = 1.0 / float(steps);
        for (int i = 0; i < steps; i++) {
            float2 v = float2(0.0);
            for (int k = 0; k < pulls; k++) {
                float4 a = x.e[17 + 2 * k], d = x.e[18 + 2 * k];
                float2 c = float2(a.x * canvasAspect, a.y);
                float2 r = q - c;
                float radius = max(a.z, 1e-3);
                float fall = exp(-dot(r, r) / (radius * radius));
                float twirl = a.w * 0.017453292519943295;
                v += fall * (d.xy / designHeight + twirl * float2(-r.y, r.x));
            }
            q -= v * h;    // backward: sample where the content came from
        }
        uv = float2(q.x / canvasAspect, q.y);
    }

    // 2. Box space: x across (box-height units), y up, rotation undone.
    float2 dd = float2((uv.x - centre.x) * canvasAspect, -(uv.y - centre.y)) / halfSize.y;
    float cs = cos(rad), sn = sin(rad);
    float2 p = float2(dd.x * cs + dd.y * sn, -dd.x * sn + dd.y * cs);

    // 3. Flow field (canvas px converted to box units). The displacement is integrated as a flow: the
    // position moves through the velocity field in N small steps. Each step moves less than the field's
    // features (step x max gradient < 0.7), so each step is one-to-one, and so is their composition: the map
    // never folds or tears, at any strength. N grows with the strength; a gentle flow takes one step.
    float4 f0 = x.e[9];
    float4 f1 = x.e[10];
    if (f0.x != 0.0) {
        float pxToBox = 1.0 / max(halfSize.y * designHeight, 1e-3);
        float4 g = f0;
        g.y *= pxToBox;
        float amount = f0.x * pxToBox;
        float2 w = x.e[11].xy;
        int octaves = clamp(int(rint(f1.x)), 1, 4);
        float norm = 2.0 - pow(0.5, float(octaves - 1));          // sum of octave amplitudes
        float cellMin = g.y * min(max(f0.z, 0.05), 1.0);          // smallest feature, box units
        const float kGradient = 3.0;                              // bound on |grad| of grainPerlin per cell
        float gradient = abs(amount) * kGradient * float(octaves) / norm / max(cellMin, 1e-4)
            * max(abs(w.x), abs(w.y));
        int steps = clamp(int(ceil(gradient / 0.7)), 1, 16);
        float h = 1.0 / float(steps);
        for (int k = 0; k < steps; k++) {
            p += warpFlow(p, g, f1, u.time) * w * amount * h;
        }
    }

    // 4. Envelope: the band between the top and bottom edges maps back to the box (-1..1 in y).
    int nTop = clamp(int(rint(x.e[4].x)), 0, 8);
    int nBottom = clamp(int(rint(x.e[4].y)), 0, 8);
    int nTopShift = clamp(int(rint(x.e[16].x)), 0, 8);
    int nBottomShift = clamp(int(rint(x.e[16].y)), 0, 8);
    if (nTopShift > 0 || nBottomShift > 0) {
        // Edges move sideways too. For a fixed position u along the word the height fraction t is exact, so
        // only u is unknown: solve g(u) = u A + shift(u, t(u)) - X = 0 in 1D (Newton, numeric derivative). All four
        // edge curves are evaluated in one pass; the solve stops at 2e-4 box units (about 0.02 px).
        float u0 = p.x / boxAspect;
        const float he = 1e-3;
        float2 r0 = warpEnvelopeAt(x, nTop, nBottom, nTopShift, nBottomShift, u0, p, boxAspect);
        for (int i = 0; i < 6 && abs(r0.x) > 2e-4; i++) {
            float g1 = warpEnvelopeAt(x, nTop, nBottom, nTopShift, nBottomShift, u0 + he, p, boxAspect).x;
            float slope = (g1 - r0.x) / he;
            if (abs(slope) < 1e-6) { break; }
            u0 -= clamp(r0.x / slope, -0.5, 0.5);
            r0 = warpEnvelopeAt(x, nTop, nBottom, nTopShift, nBottomShift, u0, p, boxAspect);
        }
        if (r0.y < -1e5) { return writeLayer(clearLayer()); }
        p = float2(u0 * boxAspect, r0.y * 2.0 - 1.0);
    } else if (nTop > 0 || nBottom > 0) {
        float uu = p.x / boxAspect;
        float top = 1.0 + 2.0 * warpCurve(&x.e[0], nTop, uu);
        float bottom = -1.0 + 2.0 * warpCurve(&x.e[2], nBottom, uu);
        float span = top - bottom;
        if (span < 1e-3) { return writeLayer(clearLayer()); }
        p.y = -1.0 + 2.0 * (p.y - bottom) / span;
    }

    // 5. Style and perspective: Newton on the forward map, only when one is set.
    float2 s = p;
    if (style >= 0 || hd != 0.0 || vd != 0.0) {
        const float h = 1e-3;
        for (int i = 0; i < 10; i++) {
            float2 f = warpForward(s, style, b, hd, vd, skew, stretch, boxAspect) - p;
            if (dot(f, f) < 1e-10) { break; }
            float2 fx = (warpForward(s + float2(h, 0.0), style, b, hd, vd, skew, stretch, boxAspect) - p - f) / h;
            float2 fy = (warpForward(s + float2(0.0, h), style, b, hd, vd, skew, stretch, boxAspect) - p - f) / h;
            float det = fx.x * fy.y - fy.x * fx.y;
            if (abs(det) < 1e-8) { break; }
            float2 step = float2(fy.y * f.x - fy.x * f.y, -fx.y * f.x + fx.x * f.y) / det;
            s -= clamp(step, float2(-0.5), float2(0.5));
        }
        float2 residual = warpForward(s, style, b, hd, vd, skew, stretch, boxAspect) - p;
        if (dot(residual, residual) > 1e-4) { return writeLayer(clearLayer()); }
    } else {
        // Skew and stretch alone: exact inverse.
        s.y = p.y / stretch;
        s.x = p.x - skew * s.y * stretch;
    }

    // 6. Box space → source uv (the source box is axis aligned at the same centre and size).
    float2 src = float2(s.x * halfSize.y / canvasAspect + centre.x, -s.y * halfSize.y + centre.y);

    // Footprint: source texels covered by one output pixel.
    float2 texSize = float2(child.get_width(), child.get_height());
    float2 dx = dfdx(src) * texSize, dy = dfdy(src) * texSize;
    float footprint = max(length(dx), length(dy));
    Premul c;
    if (footprint > 1.5) {
        // Minified: 4 rotated-grid taps across the footprint.
        float2 ax = dfdx(src), ay = dfdy(src);
        c = Premul{0.25 * (sampleLayer(child, samp, src + ax * 0.375 + ay * 0.125).c
                         + sampleLayer(child, samp, src - ax * 0.375 - ay * 0.125).c
                         + sampleLayer(child, samp, src + ax * 0.125 - ay * 0.375).c
                         + sampleLayer(child, samp, src - ax * 0.125 + ay * 0.375).c)};
    } else {
        c = sampleLayer(child, samp, src);
    }
    // Crisp: a magnified edge's alpha ramp spreads over several output pixels, in whatever direction the
    // warp stretched it. fwidth(alpha) is the ramp's change per output pixel; where it is under one, remap the
    // ramp to one pixel (an anti-aliased edge, as at 1:1). Edges that are already crisp (fwidth >= 1) and solid
    // areas (fwidth 0, alpha 0 or 1) are unchanged. The pixels are filtered premultiplied; only the coverage
    // moves, so the remap runs on straight colour and converts back.
    float crisp = clamp(x.e[4].w, 0.0, 1.0);
    float ramp = fwidth(c.c.a);
    if (crisp > 0.0 && ramp > 1e-4 && ramp < 1.0) {
        float sharp = clamp((c.c.a - 0.5) / ramp + 0.5, 0.0, 1.0);
        Straight st = toStraight(c);
        st.c.a = mix(st.c.a, sharp, crisp);
        c = toPremul(st);
    }
    return writeLayer(c);
}

// ── Gradient Map (native, no web original) ───────────────────────────────────────────────────
// Photoshop's Gradient Map: the child's luminance (Rec.709 luma of the gamma-encoded colour, as an image editor
// measures it) picks a colour from up to 8 stops. Interpolation runs in gamma sRGB (editor default), linear light
// or OKLab (even perceptual steps). Extras at buffer(1): g[0..7] = stop colour (linear P3 rgb, position in a),
// g[8] = (count, space: 0 srgb 1 linear 2 oklab, amount, reverse).
struct GradientMapExtra {
    float4 g[9];
};

float3 gmLinearToOklab(float3 c) {
    float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
    float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
    float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
    l = sign(l) * pow(abs(l), 1.0 / 3.0); m = sign(m) * pow(abs(m), 1.0 / 3.0); s = sign(s) * pow(abs(s), 1.0 / 3.0);
    return float3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                  1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                  0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s);
}

float3 gmOklabToLinear(float3 c) {
    float l = c.x + 0.3963377774 * c.y + 0.2158037573 * c.z;
    float m = c.x - 0.1055613458 * c.y - 0.0638541728 * c.z;
    float s = c.x - 0.0894841775 * c.y - 1.2914855480 * c.z;
    l = l * l * l; m = m * m * m; s = s * s * s;
    return float3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                 -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                 -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}

float3 gmToSpace(float3 lin, int space) {
    if (space == 1) { return lin; }
    if (space == 2) { return gmLinearToOklab(lin); }
    return linearToSrgb3(max(lin, float3(0.0)));
}

float3 gmFromSpace(float3 c, int space) {
    if (space == 1) { return c; }
    if (space == 2) { return gmOklabToLinear(c); }
    return linearSampleRGB(clamp(c, float3(0.0), float3(1.0)));
}

fragment float4 fragment_GradientMap(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant GradientMapExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float4 c = toStraight(sampleLayer(child, samp, in.uv)).c;
    int n = clamp(int(rint(x.g[8].x)), 1, 8);
    int space = clamp(int(rint(x.g[8].y)), 0, 2);
    float t = clamp(luma(linearToSrgb3(max(c.rgb, float3(0.0)))), 0.0, 1.0);
    if (x.g[8].w > 0.5) { t = 1.0 - t; }
    // Density noise (p1 = amount, speck size canvas px, seed, clump; p2.x = floor): noise added to the luminance
    // before the lookup, as when grain sits under a gradient map in an editor. Soft edges dither into specks of
    // the neighbouring stops. The noise follows a bell between the floor and 1, so flat ends stay clean, and a
    // floor above 0 keeps the faint outer glow smooth while the dense edge breaks up.
    float noiseAmount = max(u.p1.x, 0.0);
    if (noiseAmount > 0.0) {
        float ps = max(u.frame.x, 1e-3);
        float2 cp = in.uv * u.viewport / ps;
        float size = max(u.p1.y, 0.25);
        float seed = u.p1.z;
        float hard = (hash12(floor(cp / size) + float2(seed * 37.0, seed * 59.0)) - 0.5) * 3.4641;
        float clumps = grainPerlin(cp / (size * 4.0) + float2(seed * 0.31, seed * 0.17), 7.0) * 1.6;
        float n = mix(hard, clumps, clamp(u.p1.w, 0.0, 1.0));
        float floorT = clamp(u.p2.x, 0.0, 0.95);
        // A 1/255 dead band at each end: white in the P3 working space reads a hair under 1 after encoding.
        float b = clamp((t - floorT - 0.004) / (1.0 - floorT - 0.008), 0.0, 1.0);
        t = clamp(t + n * noiseAmount * sqrt(4.0 * b * (1.0 - b)), 0.0, 1.0);
    }
    // Transparent mode (p0.x): below the ramp point (p0.y) the output fades out instead of taking the low stops,
    // keeping the colour at the ramp point, so the mapped ink can be smudged and laid over any background.
    bool transparent = u.p0.x > 0.5;
    float ramp = max(u.p0.y, 1e-3);
    float outA = c.a;
    if (transparent) {
        outA *= smoothstep(0.0, ramp, t);
        t = max(t, ramp);
    }
    float3 mapped;
    if (t <= x.g[0].a) {
        mapped = x.g[0].rgb;
    } else if (t >= x.g[n - 1].a) {
        mapped = x.g[n - 1].rgb;
    } else {
        mapped = x.g[0].rgb;
        for (int i = 0; i < n - 1; i++) {
            float a = x.g[i].a, b = x.g[i + 1].a;
            if (t >= a && t <= b) {
                float f = (t - a) / max(b - a, 1e-5);
                mapped = gmFromSpace(mix(gmToSpace(x.g[i].rgb, space), gmToSpace(x.g[i + 1].rgb, space), f), space);
                break;
            }
        }
    }
    float amount = clamp(x.g[8].z, 0.0, 1.0);
    return writeLayer(toPremul(straightColor(mix(c.rgb, mapped, amount), outA)));
}

// ── Defocus (native, no web original) ────────────────────────────────────────────────────────
// A blur whose radius ramps across the canvas (a focus gradient), optionally stretched along one direction
// (a smear). 40 taps on a golden-angle disk scaled to the local radius and rotated per pixel; each tap reads the
// child's mip chain at a level that covers the tap spacing, so a large radius stays smooth at fixed cost.
// p0 = (radius at `from` px, radius at `to` px, from.x, from.y). p1 = (to.x, to.y, stretch, angle deg).
// p2 = (curve exponent, spot count, 0, 0). Spots at buffer(1): s[k] = (x, y uv, radius px, reach canvas heights):
// the radius there, falling off as a Gaussian of the distance; the local radius is the largest of ramp and spots.
struct DefocusExtra {
    float4 s[4];
};

fragment float4 fragment_Defocus(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant DefocusExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float ps = max(u.frame.x, 1e-3);
    float2 a = u.p0.zw, b = u.p1.xy;
    float2 ab = (b - a) * float2(u.aspect, 1.0);
    float2 ap = (in.uv - a) * float2(u.aspect, 1.0);
    float t = clamp(dot(ap, ab) / max(dot(ab, ab), 1e-8), 0.0, 1.0);
    t = pow(t, max(u.p2.x, 0.05));
    float radius = mix(u.p0.x, u.p0.y, t);
    int spots = clamp(int(rint(u.p2.y)), 0, 4);
    for (int k = 0; k < spots; k++) {
        float2 d = (in.uv - x.s[k].xy) * float2(u.aspect, 1.0);
        float reach = max(x.s[k].w, 1e-4);
        radius = max(radius, x.s[k].z * exp(-dot(d, d) / (reach * reach)));
    }
    radius *= ps;
    if (radius < 0.5) { return writeLayer(sampleLayerLevel(child, samp, in.uv, 0.0)); }
    float stretch = max(u.p1.z, 1.0);
    float rad = u.p1.w * 0.017453292519943295;
    float2 along = float2(cos(rad), -sin(rad)), across = float2(-along.y, along.x);
    // Enough taps that their spacing stays near the mip texel, a mip level that covers the gap between taps,
    // and a per-pixel rotation of the disk so leftover error is fine noise, not shifted copies of thin strokes.
    const int taps = 40;
    float spacing = radius * sqrt(stretch) * 1.77 / sqrt(float(taps));
    float lod = log2(max(spacing * 1.4, 1.0));
    float spin = 6.2831853 * fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float4 sum = float4(0.0);
    float wsum = 0.0;
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps));
        float th = float(k) * 2.39996323 + spin;
        float2 d = float2(cos(th), sin(th)) * r * radius;
        float2 px = along * d.x * stretch + across * d.y;
        float w = 1.0 - 0.5 * r * r;            // soft-edged disk
        sum += sampleLayerLevel(child, samp, in.uv + px / u.viewport, lod).c * w;
        wsum += w;
    }
    return writeLayer(Premul{sum / wsum});
}

// ── Smudge (native, no web original) ─────────────────────────────────────────────────────────
// Wet-ink smudges at up to 8 points. Each point smears the layer around it (blur and drag), stains the smear with
// a colour and lays it behind the letter; `keep` is how much of the letter's ink stays at the smudge centre, so a
// letter can stay readable inside its stain. Influence is a Gaussian of the distance (`reach`). Works on any layer with alpha.
// Extras at buffer(1): for point k, e[4k] = (x, y uv, reach canvas heights, blur px), e[4k+1] = (drag x px, drag y
// px, stretch, angle deg), e[4k+2] = (stain rgb linear, stain amount), e[4k+3] = (keep, spread, core, smear).
// Deep stain colours at e[32 + k] (rgb), trail in its w. p0.x = point count.
struct SmudgeExtra {
    float4 e[40];
};

// Premultiplied average of the child over a soft disk (40 golden-angle taps, rotated per pixel, mip level matched
// to the tap gap). Shared by Smudge; the same sampling as fragment_Defocus.
float4 smudgeDisk(layer2d child, sampler samp, float2 uv, float2 viewport, float radius,
                  float stretch, float angle, float2 pixel, int taps = 40) {
    if (radius < 0.5) {
        return sampleLayerLevel(child, samp, uv, 0.0).c;
    }
    float2 along = float2(cos(angle), -sin(angle)), across = float2(-along.y, along.x);
    float spacing = radius * sqrt(stretch) * 1.77 / sqrt(float(taps));
    float lod = log2(max(spacing * 1.4, 1.0));
    float spin = 6.2831853 * fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715))));
    float4 sum = float4(0.0);
    float wsum = 0.0;
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps));
        float th = float(k) * 2.39996323 + spin;
        float2 d = float2(cos(th), sin(th)) * r * radius;
        float2 px = along * d.x * stretch + across * d.y;
        // Gaussian-like weight (about 0.05 at the rim): a smudge fades out. A flat disk would draw a
        // small letter blurred far as a disc with a hard rim (a bokeh ball, not a smear).
        float w = exp(-3.0 * r * r);
        sum += sampleLayerLevel(child, samp, uv + px / viewport, lod).c * w;
        wsum += w;
    }
    return sum / wsum;
}

fragment float4 fragment_Smudge(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant SmudgeExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float ps = max(u.frame.x, 1e-3);
    int count = clamp(int(rint(u.p0.x)), 0, 8);
    Premul sharpS = sampleLayerLevel(child, samp, in.uv, 0.0);
    float4 sharp = sharpS.c;
    // Blend the points: drag and stain add up; blur radius, smear shape, keep, spread, smear and trail are averaged
    // with weights w², so a nearer point leads but neighbouring points merge without a seam (taking the strongest
    // point's values switched them along a hard line). One point gives exactly its own values.
    float strongest = 0.0, radius = 0.0, stretch = 0.0, angle = 0.0, keep = 0.0, trail = 0.0;
    float2 drag = float2(0.0);
    float3 stain = float3(0.0), deep = float3(0.0);
    float stainAmount = 0.0, spread = 0.0, coreMask = 0.0, smearAmount = 1.0;
    float blendW = 0.0;
    float2 axis = float2(0.0);
    float4 blend = float4(0.0);   // (keep, spread, smear, trail)
    for (int k = 0; k < count; k++) {
        float4 a = x.e[4 * k], b = x.e[4 * k + 1], c = x.e[4 * k + 2], d = x.e[4 * k + 3];
        float2 off = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = exp(-dot(off, off) / (reach * reach));
        drag += b.xy * w;
        stain += c.rgb * c.a * w;
        deep += x.e[32 + k].rgb * c.a * w;
        stainAmount += c.a * w;
        // Core: inside this radius fraction the stain recolours the ink fully; a soft band blends it outside.
        float core = clamp(d.z, 0.0, 0.95);
        coreMask = max(coreMask, c.a * smoothstep(exp(-1.0) * (1.0 - core), mix(exp(-1.0), 1.0, core), w));
        strongest = max(strongest, w);
        float wp = w * w;
        blendW += wp;
        radius += a.w * w * wp;
        stretch += max(b.z, 1.0) * wp;
        // The smear is symmetric along its axis (0° and 180° are the same smear), so average the doubled angle.
        float th = b.w * 0.034906585039886591;
        axis += float2(cos(th), sin(th)) * wp;
        blend += float4(d.x, d.y, d.w, clamp(x.e[32 + k].w, 0.0, 1.0)) * wp;
    }
    if (strongest < 1e-3) { return writeLayer(sharpS); }
    radius /= blendW;
    stretch = max(stretch / blendW, 1.0);
    angle = 0.5 * atan2(axis.y, axis.x);
    blend /= blendW;
    keep = blend.x; spread = blend.y; smearAmount = blend.z; trail = blend.w;
    // Drag: the ink that lands here came from behind the drag.
    float2 dragUV = drag * ps / max(u.viewport, float2(1.0));
    float4 smear;
    if (trail <= 0.0) {
        smear = smudgeDisk(child, samp, in.uv - dragUV, u.viewport, radius * ps, stretch, angle, in.position.xy);
    } else {
        // Trail: the ink is wiped along the whole drag, not moved, so the smear is a streak from the letter out to
        // the drag distance that thins toward its far end. trail 1 is a full streak; 0 is the moved copy above.
        // Steps are about a third of the blur radius apart (the Gaussian-weighted disk is narrower than its radius,
        // so wider steps show as separate copies), and the taps are shared out, so the cost stays near one disk.
        float dragPx = length(drag) * ps;
        int steps = clamp(int(ceil(dragPx / max(radius * ps * 0.3, 1.0))), 2, 8);
        int taps = max(40 / steps, 8);
        smear = float4(0.0);
        float wsum = 0.0;
        for (int i = 0; i < steps; i++) {
            float f = (float(i) + 0.5) / float(steps);
            float s = mix(1.0, f, trail);
            float w = 1.0 - 0.6 * f * trail;
            smear += smudgeDisk(child, samp, in.uv - dragUV * s, u.viewport, radius * ps, stretch, angle,
                                in.position.xy + float2(float(i) * 17.0, 0.0), taps) * w;
            wsum += w;
        }
        smear /= wsum;
    }
    // Stain: the smeared ink takes the stain colour (premultiplied, so empty paper stays empty). Spread wets the
    // paper around it, lifting thin smear toward full coverage.
    // Spread wets the paper: thin smear rises toward full coverage, and the opaque area grows past the point's
    // Gaussian falloff (which alone would leave the outer smear half transparent).
    float lifted = min(1.0, smear.a * (1.0 + spread * strongest));
    smear *= (smear.a > 1e-5 ? lifted / smear.a : 0.0) * min(1.0, strongest * (1.0 + spread));
    // A thin smear: on a density image (before a gradient map) a light smear reads as the ramp's light end.
    smear *= clamp(smearAmount, 0.0, 1.0);
    // The letter stays on top; at the centre of a smudge part of its ink is lifted into the smear (1 - keep).
    float4 letter = sharp * (1.0 - (1.0 - clamp(keep, 0.0, 1.0)) * strongest);
    // Stain by tone, like a local gradient map: dark ink takes the deep colour, light ink the bright stain colour,
    // so a stained letter keeps its shape (dark strokes, light counter) in the stain's colours.
    float m = clamp(coreMask, 0.0, 1.0);
    if (m > 0.0 && stainAmount > 1e-5) {
        float3 bright = stain / stainAmount, dark = deep / stainAmount;
        float top = max(luma(linearToSrgb3(bright)), 1e-3);
        float3 ls = letter.a > 1e-5 ? letter.rgb / letter.a : float3(0.0);
        float3 ss = smear.a > 1e-5 ? smear.rgb / smear.a : float3(0.0);
        float tl = clamp(luma(linearToSrgb3(max(ls, float3(0.0)))) / top, 0.0, 1.0);
        float ts = clamp(luma(linearToSrgb3(max(ss, float3(0.0)))) / top, 0.0, 1.0);
        letter.rgb = mix(letter.rgb, mix(dark, bright, tl) * letter.a, m);
        // The smear is wet ink spread thin, so it reads at least half way to the bright colour.
        smear.rgb = mix(smear.rgb, mix(dark, bright, max(ts, 0.5)) * smear.a, m);
    }
    float4 result = letter + smear * (1.0 - letter.a);
    return writeLayer(Premul{result});
}

// ── Distress (native, no web original) ───────────────────────────────────────────────────────
// Print wear on any layer with alpha, placed by points. One rule makes all of it: ink stays where a soft copy
// of the ink plus grain noise passes one half. Deep inside a stroke the soft copy is 1 and the ink holds; at the
// edge it is about 0.5, so the noise decides and the edge breaks into grains; just outside it is a little above 0,
// so a few grains land on the paper as specks. `depth` is the soft copy's radius (how far the wear reaches),
// `grain` the speck size, `bias` eats the ink (< 0) or spreads it (> 0), `holes` adds pinholes inside, and
// `throw` / `angle` add a soft copy shifted along one direction, so specks spray that way off the edge.
// Uniforms: p0 = (depth px, grain px, bias, holes), p1 = (throw px, angle deg, clump, base amount),
// p2 = (point count, seed, 0, 0). Points at buffer(1), 16 of 3 float4: e[3k] = (x, y uv, reach canvas heights,
// amount), e[3k+1] = (depth, grain, bias, holes), e[3k+2] = (throw, angle, clump, 0). Point values blend with
// the base by weight (amount × Gaussian of the distance), so neighbouring points merge without seams.
struct DistressExtra {
    float4 e[48];
};

// Integer hash of a lattice cell (PCG-style mix). hash12 XORs the float bits of x and y, which leaves diagonal
// lines in thresholded grain, so the wear uses this one.
float distressHash(float2 cell) {
    int2 c = int2(cell);
    uint h = uint(c.x) * 1664525u + uint(c.y) * 1013904223u + 374761393u;
    h = (h ^ (h >> 16)) * 0x7feb352du;
    h = (h ^ (h >> 15)) * 0x846ca68bu;
    h ^= h >> 16;
    return float(h) / 4294967295.0;
}

float distressValue(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 w = f * f * (3.0 - 2.0 * f);
    return mix(mix(distressHash(i), distressHash(i + float2(1, 0)), w.x),
               mix(distressHash(i + float2(0, 1)), distressHash(i + float2(1, 1)), w.x), w.y);
}

// Round grains about one unit across: two rotated value-noise lattices averaged (no grid shows when it is
// thresholded), with the contrast restored to about one lattice's spread.
float distressGrain(float2 p) {
    float n = 0.5 * (distressValue(float2x2(0.8, -0.6, 0.6, 0.8) * p)
                     + distressValue(float2x2(0.28, 0.96, -0.96, 0.28) * p + 17.0));
    return clamp(0.5 + (n - 0.5) * 1.7, 0.0, 1.0);
}

// Grain of a size that can change across the canvas (point values blend per pixel). Dividing the coordinates by
// a varying size would stretch the noise outward from each point, so the grain is read on the two nearest fixed
// power-of-two scales and crossfaded, with the contrast the crossfade loses put back.
float distressGrainAt(float2 cp, float size, float2 offset) {
    float lg = log2(max(size, 0.25));
    float l0 = floor(lg), f = lg - l0;
    float s0 = exp2(l0);
    float a = distressGrain(cp / s0 + offset), b = distressGrain(cp / (s0 * 2.0) + offset + 33.7);
    float n = mix(a, b, f);
    return clamp(0.5 + (n - 0.5) / sqrt(f * f + (1.0 - f) * (1.0 - f)), 0.0, 1.0);
}

// Soft copy of the child: 16 golden-angle taps over a disk from a mip level a little wider than the tap gap.
// The disk is not rotated per pixel: the grain threshold would turn that rotation noise (diagonal in
// interleaved gradient noise) into streaks. Returns premultiplied rgb and alpha.
float4 distressSoft(layer2d child, sampler samp, float2 uv, float2 viewport, float radius,
                    float2 pixel) {
    if (radius < 0.75) {
        return sampleLayerLevel(child, samp, uv, 0.0).c;
    }
    const int taps = 16;
    float lod = log2(max(radius * 0.6, 1.0));
    float spin = 0.0;
    float4 sum = float4(0.0);
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps)) * radius;
        float th = float(k) * 2.39996323 + spin;
        sum += sampleLayerLevel(child, samp, uv + float2(cos(th), sin(th)) * r / viewport, lod).c;
    }
    return sum / float(taps);
}

fragment float4 fragment_Distress(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant DistressExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    Premul sharpP = sampleLayerLevel(child, samp, in.uv, 0.0);
    float4 sharp = toStraight(sharpP).c;
    float ps = max(u.frame.x, 1e-3);
    float2 cp = in.uv * u.viewport / ps;
    float base = max(u.p1.w, 0.0);
    float4 pA = u.p0 * base;
    float4 pB = float4(u.p1.xyz, 0.0) * base;
    float total = base;
    int count = clamp(int(rint(u.p2.x)), 0, 16);
    for (int k = 0; k < count; k++) {
        float4 a = x.e[3 * k];
        float2 d = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = max(a.w, 0.0) * exp(-dot(d, d) / (reach * reach));
        pA += x.e[3 * k + 1] * w;
        pB += float4(x.e[3 * k + 2].xyz, 0.0) * w;
        total += w;
    }
    float amount = clamp(total, 0.0, 1.0);
    if (amount < 1e-3) { return writeLayer(sharpP); }
    pA /= total; pB /= total;
    float depth = max(pA.x, 0.5), grain = max(pA.y, 0.5), bias = clamp(pA.z, -1.0, 1.0), holes = clamp(pA.w, 0.0, 1.0);
    float throwPx = max(pB.x, 0.0), angle = pB.y * 0.017453292519943295, clump = clamp(pB.z, 0.0, 1.0);

    float4 soft = distressSoft(child, samp, in.uv, u.viewport, depth * ps, in.position.xy);
    float field = soft.a;
    float4 thrown = float4(0.0);
    if (throwPx > 0.5) {
        float2 dir = float2(cos(angle), -sin(angle));
        thrown = distressSoft(child, samp, in.uv - dir * throwPx * ps / u.viewport, u.viewport, depth * ps,
                              in.position.xy + 31.0);
        field = max(field, thrown.a * 0.8);
    }
    // Grain: round grains `grain` px across, mixed with clumps four grains across, so the wear forms islands as
    // dry ink does.
    float seed = u.p2.y;
    float2 seedOffset = float2(seed * 37.17, seed * 11.31);
    float n = mix(distressGrainAt(cp, grain, seedOffset), distressGrainAt(cp, grain * 4.0, seedOffset + 91.7), clump);
    // Amount fades the wear in by moving toward the sharp edge and scaling the noise, not by mixing coverage:
    // a coverage mix would leave half-transparent film at the edge of a point's reach.
    float level = mix(sharp.a, field, amount) + ((n - 0.5) * 1.25 + bias * 0.3) * amount;
    // About one render pixel of anti-aliasing: a fixed band would leave grey film where the field changes slowly.
    float aa = clamp(fwidth(level) * 0.75, 0.005, 0.08);
    float coverage = smoothstep(0.5 - aa, 0.5 + aa, level);
    if (holes > 0.0) {
        float hole = distressGrainAt(cp, grain * 1.6, seedOffset * 0.37 + float2(13.0, 7.0));
        float pin = (1.0 - smoothstep(holes * 0.22, holes * 0.22 + 0.06, hole)) * smoothstep(0.55, 0.85, field);
        coverage *= 1.0 - 0.9 * pin * amount;
    }
    // Specks off the edge take the colour of the ink that threw them.
    float4 src = soft.a > 1e-4 ? soft : thrown;
    float3 rgb = sharp.a > 0.5 ? sharp.rgb : (src.a > 1e-4 ? src.rgb / src.a : sharp.rgb);
    return writeLayer(toPremul(straightColor(rgb, clamp(coverage, 0.0, 1.0))));
}

// ── FocusPeak (native, no web original) ──────────────────────────────────────────────────────
// Focus peaking for gradient-map designs, on a density image (light = ink). The peak is where a blurred copy is
// denser than the image itself: a thin band just outside sharp edges, the inside of holes and gaps, and wide
// areas where the image is already soft (smudges), since there blur and image differ by little but stay mid-grey.
// The output density is max(image, level × peak): the band takes a middle density, which a GradientMap after it
// colours (the orange of the poster). `gain` sets how quickly the band reaches full strength, `curve` how it fades.
// `mode` both also peaks inside the edge (|blur - image|). Points scale the amount and radius locally.
// `dx`, `dy` shift the band (canvas px; dy < 0 up): the blur is read that far back, so the band is wider on the
// side it leans to and thinner opposite (the poster's band is wider on top of the letters than under them).
// Uniforms: p0 = (amount, radius px, level, gain), p1 = (curve, mode, point count, 0), p2 = (dx, dy, 0, 0).
// Points at buffer(1), 8 of 2 float4: e[2k] = (x, y uv, reach canvas heights, amount), e[2k+1] = (radius px, 0, 0, 0).
// Each point's amount adds to the base by its Gaussian weight; its radius blends in by the same weight.
struct FocusPeakExtra {
    float4 e[16];
};

fragment float4 fragment_FocusPeak(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant FocusPeakExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    Premul cP = sampleLayerLevel(child, samp, in.uv, 0.0);
    float4 c = toStraight(cP).c;
    float ps = max(u.frame.x, 1e-3);
    float amount = max(u.p0.x, 0.0);
    float radiusSum = u.p0.y * max(amount, 1e-3), weight = max(amount, 1e-3);
    int count = clamp(int(rint(u.p1.z)), 0, 8);
    for (int k = 0; k < count; k++) {
        float4 a = x.e[2 * k];
        float2 d = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = exp(-dot(d, d) / (reach * reach));
        amount += a.w * w;
        radiusSum += x.e[2 * k + 1].x * a.w * w;
        weight += a.w * w;
    }
    float density = clamp(luma(linearToSrgb3(max(c.rgb, float3(0.0)))) * c.a, 0.0, 1.0);
    if (amount < 1e-3) { return writeLayer(cP); }
    float radius = max(radiusSum / weight, 0.5) * ps;
    // Blur: 24 golden-angle taps over a soft disk, rotated per pixel, mip level matched to the tap gap.
    const int taps = 24;
    float spacing = radius * 1.77 / sqrt(float(taps));
    float lod = log2(max(spacing * 1.4, 1.0));
    float spin = 6.2831853 * fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float sum = 0.0, wsum = 0.0;
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps));
        float th = float(k) * 2.39996323 + spin;
        float2 shift = u.p2.xy * ps;
        float4 s = toStraight(sampleLayerLevel(child, samp, in.uv + (float2(cos(th), sin(th)) * r * radius - shift) / u.viewport, lod)).c;
        float w = 1.0 - 0.5 * r * r;
        sum += clamp(luma(linearToSrgb3(max(s.rgb, float3(0.0)))) * s.a, 0.0, 1.0) * w;
        wsum += w;
    }
    float blurred = sum / wsum;
    float edge = u.p1.y > 0.5 ? abs(blurred - density) : max(blurred - density, 0.0);
    float peak = pow(clamp(edge * max(u.p0.w, 0.0), 0.0, 1.0), max(u.p1.x, 0.05)) * min(amount, 1.0);
    float out = max(density, clamp(u.p0.z, 0.0, 1.0) * peak);
    return writeLayer(Premul{float4(linearSampleRGB(float3(out)), 1.0)});
}

// ── Bleed (native, no web original) ──────────────────────────────────────────────────────────
// Ink that bleeds into the gradient map's orange at points, on a density image (light = ink). Measured on the
// GRADIENT MAPS poster, a blurred area does not ramp to dark: thin, spread ink holds one middle density (an orange
// plateau about 50 px long under the M, about 100 px across the G cloud) and fades to paper only at its rim; only
// a blurred trace of the stroke cores stays dark. So the blurred density B (a Gaussian-weighted disk of `radius`,
// stretched along `angle`, its taps spread along the drag `dx`, `dy` so the bleed runs that way like a drip) goes
// through a saturating curve, level × (1 − e^(−gain·B)) / (1 − e^(−gain)): a little ink already reaches most of
// `level`, and full ink reaches it exactly. `core` keeps that much of a less-blurred copy (a third of the radius)
// as dark ink on top; `coreFade` fades that core out downstream along the drag, so a drip keeps dark ink where it
// starts and is all orange where it runs (the MAPS strokes). `coreBlur` 0 uses the sharp image as the core instead,
// so wear and grain stay crisp inside the orange (worn letters); 1 is the blurred core (motion smears).
// The result replaces the image by the point's weight.
// Up to 16 points.
// Uniforms: p0.x = point count. Points at buffer(1), 16 of 4 float4: e[4k] = (x, y uv, reach canvas heights, amount),
// e[4k+1] = (radius px, stretch, angle deg, level), e[4k+2] = (gain, core, drag x px, drag y px), e[4k+3] = (coreFade, coreBlur, 0, 0). Values blend by
// weight (amount × Gaussian of the distance), so neighbouring points merge without a seam.
struct BleedExtra {
    float4 e[64];
};

float bleedDensity(float4 s) {
    return clamp(luma(linearToSrgb3(max(s.rgb, float3(0.0)))) * s.a, 0.0, 1.0);
}

fragment float4 fragment_Bleed(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant BleedExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    Premul cP = sampleLayerLevel(child, samp, in.uv, 0.0);
    float4 c = toStraight(cP).c;
    float ps = max(u.frame.x, 1e-3);
    int count = clamp(int(rint(u.p0.x)), 0, 16);
    float total = 0.0;
    float4 pA = float4(0.0), pB = float4(0.0);
    float2 axis = float2(0.0);
    float fade = 0.0, coreBlur = 0.0;
    for (int k = 0; k < count; k++) {
        float4 a = x.e[4 * k];
        float2 d = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = max(a.w, 0.0) * exp(-dot(d, d) / (reach * reach));
        float4 b = x.e[4 * k + 1];
        pA += float4(b.x, b.y, 0.0, b.w) * w;
        // The stretch is symmetric along its axis: average the doubled angle.
        float th = b.z * 0.034906585039886591;
        axis += float2(cos(th), sin(th)) * w;
        float4 c = x.e[4 * k + 2];
        pB += c * w;
        coreBlur += clamp(x.e[4 * k + 3].y, 0.0, 1.0) * w;
        // Core fade: 0 upstream of the point, 1 a reach downstream along its drag.
        float dragLen = length(c.zw);
        if (dragLen > 1e-3) {
            float along = dot(d, float2(c.z, c.w) / dragLen) / reach;
            fade += clamp(x.e[4 * k + 3].x, 0.0, 1.0) * clamp(0.5 + 0.5 * along, 0.0, 1.0) * w;
        }
        total += w;
    }
    float amount = clamp(total, 0.0, 1.0);
    if (amount < 1e-3) { return writeLayer(cP); }
    pA /= total; pB /= total;
    float radius = max(pA.x, 0.5) * ps, stretch = max(pA.y, 1.0), plateau = clamp(pA.w, 0.0, 1.0);
    float angle = 0.5 * atan2(axis.y, axis.x);
    float gain = max(pB.x, 0.01), core = clamp(pB.y, 0.0, 1.0) * (1.0 - clamp(fade / total, 0.0, 1.0));
    float2 drag = pB.zw * ps;   // render px; uv y runs down, so dy > 0 bleeds downward

    float2 along = float2(cos(angle), -sin(angle)), across = float2(-along.y, along.x);
    float spin = 6.2831853 * fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    // Wide blur: 32 taps over the stretched disk; tap k also sits a golden-ratio fraction s along the drag (the
    // ink here came from up to one drag behind), weighted down along it so the bleed thins toward its far end.
    const int taps = 32;
    float spacing = radius * sqrt(stretch) * 1.77 / sqrt(float(taps));
    float lod = log2(max(spacing * 1.4, 1.0));
    float wide = 0.0, wsum = 0.0;
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps));
        float th = float(k) * 2.39996323 + spin;
        float2 d = float2(cos(th), sin(th)) * r * radius;
        float s = fract(float(k) * 0.6180339887 + spin * 0.159155);
        float2 px = along * d.x * stretch + across * d.y - drag * s;
        float w = exp(-3.0 * r * r) * (1.0 - 0.5 * s * step(0.5, length(drag)));
        wide += bleedDensity(toStraight(sampleLayerLevel(child, samp, in.uv + px / u.viewport, lod)).c) * w;
        wsum += w;
    }
    wide /= wsum;
    // Core: a third of the radius, 12 taps, so the strokes inside the bleed stay readable as soft dark ink.
    float coreD = 0.0, csum = 0.0;
    if (core > 0.0 && coreBlur > 1e-3) {
        float cr = radius / 3.0;
        float clod = log2(max(cr * sqrt(stretch) * 1.77 / sqrt(12.0) * 1.4, 1.0));
        for (int k = 0; k < 12; k++) {
            float r = sqrt((float(k) + 0.5) / 12.0);
            float th = float(k) * 2.39996323 + spin;
            float2 d = float2(cos(th), sin(th)) * r * cr;
            float w = exp(-3.0 * r * r);
            coreD += bleedDensity(toStraight(sampleLayerLevel(child, samp,
                                                              in.uv + (along * d.x * stretch + across * d.y) / u.viewport,
                                                              clod)).c) * w;
            csum += w;
        }
        coreD /= csum;
    }
    float bleed = plateau * (1.0 - exp(-gain * wide)) / (1.0 - exp(-gain));
    float density = bleedDensity(c);
    float coreInk = mix(density, coreD, coreBlur / total);
    float out = max(bleed, core * coreInk);
    return writeLayer(Premul{float4(linearSampleRGB(float3(mix(density, out, amount))), 1.0)});
}

// ── Gradient-map workflow: Blur → InkNoise → SmudgeStroke → GradientMap (native, no web originals) ─────────
// Reverse-engineered from the GRADIENT MAPS poster. Measured on its density image (the poster read back through
// its own gradient map): the letters carry fine noise everywhere (1–2 px, about 0.15 in density), also where they
// are blurred, while the smudged areas (G cloud, drips) are smooth (high-pass 0.004–0.013 against 0.04–0.11). So
// the image was blurred, then noise was added to the ink, then smudged with a brush, then gradient-mapped. These
// three passes work on a density image (grey, light = ink) and write one.

float gmwDensity(float4 s) {
    return clamp(luma(linearToSrgb3(max(s.rgb, float3(0.0)))) * s.a, 0.0, 1.0);
}

// Blur: a Gaussian whose sigma, motion stretch and angle change across the canvas. Base values everywhere; up to
// 16 points raise the sigma locally (max of the base and sigma × weight, the weight a Gaussian of the distance)
// and pull the stretch and axis toward their own by the same weight. 48 golden-angle taps over 2.5 sigma, rotated
// per pixel, from a mip level that covers the tap gap. Sigma is in canvas px.
// Uniforms: p0 = (sigma, stretch, angle deg, point count). Points at buffer(1), 16 of 2 float4:
// e[2k] = (x, y uv, reach canvas heights, sigma px), e[2k+1] = (stretch, angle deg, 0, 0).
struct BlurExtra {
    float4 e[32];
};

fragment float4 fragment_Blur(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant BlurExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float ps = max(u.frame.x, 1e-3);
    float sigma = max(u.p0.x, 0.0);
    float baseW = 1.0;
    float stretchSum = max(u.p0.y, 1.0);
    float th0 = u.p0.z * 0.034906585039886591;
    float2 axis = float2(cos(th0), sin(th0));
    int count = clamp(int(rint(u.p0.w)), 0, 16);
    float wsumP = baseW;
    for (int k = 0; k < count; k++) {
        float4 a = x.e[2 * k], b = x.e[2 * k + 1];
        float2 d = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = exp(-dot(d, d) / (reach * reach));
        sigma = max(sigma, a.w * w);
        // A point leads the shape where it is strong, scaled by its sigma so a large blur outweighs a small one.
        float pw = w * w * max(a.w, 0.5) / max(u.p0.x, 0.5);
        stretchSum += max(b.x, 1.0) * pw;
        float th = b.y * 0.034906585039886591;
        axis += float2(cos(th), sin(th)) * pw;
        wsumP += pw;
    }
    float4 c = toStraight(sampleLayerLevel(child, samp, in.uv, 0.0)).c;
    if (sigma * ps < 0.35) { return writeLayer(Premul{float4(linearSampleRGB(float3(gmwDensity(c))), 1.0)}); }
    float stretch = max(stretchSum / wsumP, 1.0);
    float angle = 0.5 * atan2(axis.y, axis.x);
    float2 along = float2(cos(angle), -sin(angle)), across = float2(-along.y, along.x);
    float s = sigma * ps;
    const int taps = 48;
    float R = 2.5 * s;
    float spacing = R * sqrt(stretch) * 1.77 / sqrt(float(taps));
    float lod = log2(max(spacing, 1.0));
    float spin = 6.2831853 * fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715))));
    float sum = 0.0, wsum = 0.0;
    for (int k = 0; k < taps; k++) {
        float r = sqrt((float(k) + 0.5) / float(taps)) * R;
        float th = float(k) * 2.39996323 + spin;
        float2 dd = float2(cos(th), sin(th)) * r;
        float w = exp(-0.5 * r * r / (s * s));
        sum += gmwDensity(toStraight(sampleLayerLevel(child, samp, in.uv + (along * dd.x * stretch + across * dd.y) / u.viewport, lod)).c) * w;
        wsum += w;
    }
    return writeLayer(Premul{float4(linearSampleRGB(float3(sum / wsum)), 1.0)});
}

// InkNoise: monochrome noise added to the ink density before the map, as an image editor's Add Noise on the ink
// layer. Where the ink is half blurred or thinned, the noise crosses the map's orange-to-dark step and the ink
// breaks into dark and orange specks; dense ink gets a few orange specks, and thin blur tails a few dark ones.
// Bare paper stays clean: the noise fades in over `floor` density. `fade` thins the ink (multiplies the density)
// before the noise, so a point can wear an area down to specks. Noise is Gaussian per cell (`size` canvas px),
// bilinear between cells with its variance restored, mixed with clumps four cells across. Measured on the
// poster, the worn areas carry round dots 2–4 px across and clean edges carry none, so the base amount is
// usually 0 and points add the noise where the ink breaks up.
// Uniforms: p0 = (amount, size px, clump, floor), p1 = (seed, point count, 0, 0). Points at buffer(1), 16 of 2
// float4: e[2k] = (x, y uv, reach canvas heights, amount), e[2k+1] = (fade, size px, 0, 0). A point's amount,
// fade and size pull the base toward their own by its Gaussian weight.
struct InkNoiseExtra {
    float4 e[32];
};

float inkGauss(float2 cell, float seed) {
    float u1 = max(distressHash(cell + float2(seed * 13.0, seed * 7.0)), 1e-6);
    float u2 = distressHash(cell + float2(seed * 13.0 + 91.0, seed * 7.0 + 37.0));
    return sqrt(-2.0 * log(u1)) * cos(6.2831853 * u2);
}

float inkNoiseField(float2 p, float seed) {
    float2 i = floor(p), f = fract(p);
    float2 w = f * f * (3.0 - 2.0 * f);
    float n = mix(mix(inkGauss(i, seed), inkGauss(i + float2(1, 0), seed), w.x),
                  mix(inkGauss(i + float2(0, 1), seed), inkGauss(i + float2(1, 1), seed), w.x), w.y);
    // Smoothstep interpolation keeps between 1 and about 0.53 of the variance; divide by the local spread.
    float k = sqrt((w.x * w.x + (1.0 - w.x) * (1.0 - w.x)) * (w.y * w.y + (1.0 - w.y) * (1.0 - w.y)));
    return n / max(k, 0.3);
}

// Noise of a size that changes across the canvas: read on the two nearest power-of-two scales and crossfaded
// (dividing the coordinates by a varying size would stretch the noise outward from each point).
float inkNoiseAt(float2 cp, float size, float seed) {
    float lg = log2(max(size, 0.5));
    float l0 = floor(lg), f = lg - l0;
    float s0 = exp2(l0);
    float n = mix(inkNoiseField(cp / s0, seed), inkNoiseField(cp / (s0 * 2.0) + 33.7, seed + 1.0), f);
    return n / sqrt(f * f + (1.0 - f) * (1.0 - f));
}

fragment float4 fragment_InkNoise(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant InkNoiseExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float d = gmwDensity(toStraight(sampleLayerLevel(child, samp, in.uv, 0.0)).c);
    float ps = max(u.frame.x, 1e-3);
    float2 cp = in.uv * u.viewport / ps;
    float amount = u.p0.x, fade = 1.0, size = max(u.p0.y, 0.5);
    int count = clamp(int(rint(u.p1.y)), 0, 16);
    for (int k = 0; k < count; k++) {
        float4 a = x.e[2 * k];
        float2 dd = (in.uv - a.xy) * float2(u.aspect, 1.0);
        float reach = max(a.z, 1e-4);
        float w = exp(-dot(dd, dd) / (reach * reach));
        amount = mix(amount, a.w, w);
        fade = mix(fade, x.e[2 * k + 1].x, w);
        size = mix(size, max(x.e[2 * k + 1].y, 0.5), w);
    }
    float seed = u.p1.x;
    float n = mix(inkNoiseAt(cp, size, seed), inkNoiseAt(cp + 17.0, size * 4.0, seed + 3.0), clamp(u.p0.z, 0.0, 1.0));
    d *= clamp(fade, 0.0, 2.0);
    float env = smoothstep(0.0, max(u.p0.w, 1e-3), d);
    float out = clamp(d + n * max(amount, 0.0) * env, 0.0, 1.0);
    return writeLayer(toPremul(straightColor(linearSampleRGB(float3(out)), 1.0)));
}

// SmudgeStroke: the smudge tool. A brush moves in a straight stroke from start to end; at each step the ink it
// carries mixes with the ink under it, so ink is dragged along the stroke and fades with distance (`carry` px is
// the e-fold distance: low drags ink a short way, high a long way). A pixel under the brush takes the carried ink:
// the exponentially weighted average of the image behind it along the stroke at the same side offset, which
// smooths noise along the stroke. `strength` (0..1) is how much the carried ink replaces the pixel; `soften` (px)
// reads the image from a mip level that wide, so the smear is smooth across the stroke too. The brush is round:
// full inside `hardness` of its `radius`, falling to 0 at the radius, and it acts from the start to the end.
// Strokes apply in order and each reads the image before any stroke. Uniforms: p0.x = stroke count.
// Strokes at buffer(1), 8 of 3 float4: e[3k] = (start x, y, end x, y uv), e[3k+1] = (radius px, carry px,
// strength, soften px), e[3k+2] = (hardness, 0, 0, 0).
struct SmudgeStrokeExtra {
    float4 e[24];
};

fragment float4 fragment_SmudgeStroke(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant SmudgeStrokeExtra& x [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float ps = max(u.frame.x, 1e-3);
    float2 canvas = u.viewport / ps;
    float2 p = in.uv * canvas;
    float out = gmwDensity(toStraight(sampleLayerLevel(child, samp, in.uv, 0.0)).c);
    int count = clamp(int(rint(u.p0.x)), 0, 8);
    for (int k = 0; k < count; k++) {
        float4 a = x.e[3 * k], b = x.e[3 * k + 1];
        float2 A = a.xy * canvas, B = a.zw * canvas;
        float L = max(length(B - A), 1e-3);
        float2 dir = (B - A) / L, nrm = float2(-dir.y, dir.x);
        float t = dot(p - A, dir), o = dot(p - A, nrm);
        float radius = max(b.x, 1.0), carry = max(b.y, 1.0);
        float hard = clamp(x.e[3 * k + 2].x, 0.0, 0.99);
        // Round brush swept from A to B: distance from the pixel to the segment.
        float dist = length(p - (A + dir * clamp(t, 0.0, L)));
        float cover = 1.0 - smoothstep(radius * hard, radius, dist);
        if (cover <= 0.0) { continue; }
        // Carried ink: exponential average of the image behind the brush along the stroke, from the stroke start.
        float tc = clamp(t, 0.0, L);
        float window = min(tc, carry * 4.0);
        const int steps = 24;
        float stepLen = window / float(steps);
        float lod = log2(max(max(b.w, stepLen * 0.7) * ps, 1.0));
        float sum = 0.0, wsum = 0.0;
        for (int i = 0; i <= steps; i++) {
            float back = stepLen * float(i);
            float w = exp(-back / carry);
            float2 q = A + dir * (tc - back) + nrm * o;
            sum += gmwDensity(toStraight(sampleLayerLevel(child, samp, q / canvas, lod)).c) * w;
            wsum += w;
        }
        // Ink picked up at the stroke start keeps riding with the brush: its weight is the tail past the window.
        float tail = exp(-window / carry) * carry / max(stepLen, 1e-3);
        if (tc > window + 1e-3) { tail = 0.0; }
        sum += gmwDensity(toStraight(sampleLayerLevel(child, samp, (A + nrm * o) / canvas, lod)).c) * tail;
        wsum += tail;
        out = mix(out, sum / wsum, cover * clamp(b.z, 0.0, 1.0));
    }
    return writeLayer(Premul{float4(linearSampleRGB(float3(out)), 1.0)});
}

// ── Canvas compositor (I-REN-10) ───────────────────────────────────────────────────────────────────
// One quad of `CanvasCompositor.draw`: a cached frame texture, or a placeholder colour, placed in target pixels.
// `CompositeQuadUniforms` has the layout of the Swift struct of the same name (`ShaderInterfaceTests`).
struct CompositeQuadUniforms {
    float4 outer;         // x0, y0, x1, y1: the geometry in target pixels (the rect grown by the outline)
    float4 inner;         // x0, y0, x1, y1: the picture rect in target pixels
    float4 color;         // placeholder colour, straight linear
    float4 outlineColor;  // straight linear; alpha 0 when there is no outline
    float4 params;        // x, y: target size in pixels; z: opacity; w: mode (0 sampled, 1 exact copy, 2 placeholder)
};

struct CompositeQuadOut {
    float4 position [[position]];
};

vertex CompositeQuadOut vertexCompositeQuad(uint vid [[vertex_id]], constant CompositeQuadUniforms& q [[buffer(0)]]) {
    // A triangle strip: (0,0) (1,0) (0,1) (1,1).
    float2 corner = float2(float(vid & 1u), float(vid >> 1u));
    float2 pixel = mix(q.outer.xy, q.outer.zw, corner);
    CompositeQuadOut out;
    out.position = float4(pixel.x / q.params.x * 2.0 - 1.0, 1.0 - pixel.y / q.params.y * 2.0, 0.0, 1.0);
    return out;
}

fragment float4 fragmentCompositeQuad(
    CompositeQuadOut in [[stage_in]],
    constant CompositeQuadUniforms& q [[buffer(0)]],
    layer2d frame [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 p = in.position.xy;
    bool inside = all(p >= q.inner.xy) && all(p < q.inner.zw);
    if (!inside) {
        return writeLayer(toPremul(straightColor(q.outlineColor.rgb, q.outlineColor.a)));
    }
    uint mode = uint(q.params.w);
    Premul c;
    if (mode == 2u) {
        c = toPremul(straightColor(q.color.rgb, q.color.a));
    } else if (mode == 1u) {
        // 1:1 at a whole-pixel origin: the texel under this pixel, unfiltered, so the stored byte comes back unchanged.
        c = readLayer(frame, int2(floor(p - q.inner.xy)));
    } else {
        // The mapping is linear, so the gradient is constant: one texel per pixel at a 1:1 draw, two for a half-size draw.
        float2 size = q.inner.zw - q.inner.xy;
        c = sampleLayer(frame, samp, (p - q.inner.xy) / size, gradient2d(float2(1.0 / size.x, 0.0), float2(0.0, 1.0 / size.y)));
    }
    return writeLayer(scaleLayer(c, q.params.z));
}

// ── Analogue video ─────────────────────────────────────────────────────────────────────────────────
// Ported from VHS Productions (https://github.com/dmitrykurash/vhs-productions): the look of its WebGL 2 signal and
// tube passes, rebuilt for Metal. The hashes `analogH11`, `analogH21`, `analogH22` and `crtHash` are Dave Hoskins'
// "Hash without Sine" (MIT), as the source uses them. The source's licence:
//
//   MIT License
//
//   Copyright (c) 2026 Dmitry Kurash
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.
//
// Uniform layouts: `AnalogVideo.swift`. Pixel props are canvas pixels times `u.frame.x` (I-REN-4). Noise seeds come
// from the frame number, so a frame depends only on time.

/// The frame number at `time`. The bias keeps an exact frame time (k / fps, rounded to float) from landing on frame k - 1.
float analogFrame(float time, float fps) {
    return floor(time * fps + 1e-3);
}

/// `[[buffer(1)]]` of `fragment_AnalogSignal` (I-SHADER-3).
struct AnalogSignalExtra {
    float4 timing;   // (fps, glitchHold frames, lines, seed)
    float4 settle;   // (degaussSettle frames, 0, 0, 0)
};

// Hashes of the source (no sine, so the pattern does not drift with the GPU).
float analogH11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

float analogH21(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

float2 analogH22(float2 p) {
    float3 q = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    q += dot(q, q.yzx + 33.33);
    return fract((q.xx + q.yz) * q.zy);
}

float analogLum(float3 c) {
    return dot(c, float3(0.299, 0.587, 0.114));
}

/// The picture at `p` as encoded straight colour (xyz) and its alpha (w). Outside the picture it is transparent.
/// `wrap` is the horizontal hold: the picture repeats, with the black of the blanking between the copies.
float4 analogSrc(layer2d child, sampler samp, float2 p, bool wrap) {
    float blank = 1.0;
    if (wrap) {
        float e = abs(fract(p.x) - 0.5);
        blank = 1.0 - smoothstep(0.455, 0.47, e);
        p.x = fract(p.x);
    }
    if (p.x < 0.0 || p.x > 1.0 || p.y < 0.0 || p.y > 1.0) return float4(0.0);
    // An explicit level: these reads run in branches, where implicit derivatives are undefined and change from run to run.
    Straight s = toStraight(sampleLayerLevel(child, samp, p, 0.0));
    return float4(linearToSrgb3(clamp(s.c.rgb, float3(0.0), float3(1.0))) * blank, s.c.a);
}

/// Bandwidth: the line cannot change faster than `soft` px, and colour lags brightness by `chroma` px (red early,
/// blue late). Seven taps, weighted by alpha so a transparent neighbour does not darken the colour.
float3 analogBandwidth(layer2d child, sampler samp, float2 p, float soft, float chroma, float2 cres, bool wrap) {
    float s = max(soft, 0.35);
    float cs = chroma / s;
    float3 acc = float3(0.0);
    float3 wsum = float3(0.0);
    for (int i = -3; i <= 3; i++) {
        float fi = float(i);
        float4 c = analogSrc(child, samp, p + float2(fi * s / cres.x, 0.0), wrap);
        float3 w = exp(-0.5 * float3((fi + cs) * (fi + cs), fi * fi, (fi - cs) * (fi - cs)) / 1.4) * c.a;
        acc += c.rgb * w;
        wsum += w;
    }
    return acc / max(wsum, float3(1e-5));
}

/// One slice row of the digital fault: slices slide sideways, some smear from one column, in some the colours part.
void analogGlitchSlice(thread float2& p, thread float& split, thread float& inv, thread float& stripe,
                       float glitch, float gs, float i, float rows, float prob, float shift) {
    float b = floor(p.y * rows + analogH11(gs * 1.3 + i) * 5.0);
    float r = analogH21(float2(b, gs + i * 11.0));
    if (r < glitch * prob) {
        p.x += (analogH21(float2(b, gs * 1.7 + 3.0)) - 0.5) * shift * glitch;
        float kind = analogH21(float2(b, gs * 2.3 + 5.0));
        if (kind < 0.22) p.x = min(p.x, 0.15 + 0.7 * analogH21(float2(b, gs + 7.0)));
        else if (kind < 0.5) split += (analogH21(float2(b, gs + 9.0)) - 0.5) * 0.09 * glitch;
        else if (kind > 0.9) inv = 1.0;
        else if (kind > 0.78) stripe = 1.0;
    }
}

/// An empty channel: short dashes of noise, every line its own. 0..1.
float analogStatic(float2 uv, float2 cres, float line, float t) {
    float sd = line * 1.37 + t * 23.9;
    float sx = uv.x * cres.x / 3.4 + analogH11(sd * 0.71) * 53.0;
    float si = floor(sx);
    float sf = fract(sx);
    float v = mix(analogH21(float2(si, sd)), analogH21(float2(si + 1.0, sd)), sf * sf * (3.0 - 2.0 * sf));
    v = smoothstep(0.2, 0.86, v);
    v *= v;
    // Now and then a spark: a dash far brighter than the rest.
    v += 0.5 * step(0.988, analogH21(float2(floor(uv.x * cres.x / 17.0 + analogH11(sd) * 9.0), sd * 1.9)));
    // The level is not even down the picture, and the unevenness drifts.
    v *= 0.8 + 0.2 * sin(uv.y * 8.0 + t * 2.1) + 0.1 * sin(uv.y * 31.0 - t * 4.7);
    return clamp(v, 0.0, 1.0);
}

/// Where the tape bends the line: the geometry half of the tape look. xy = new p, z = torn band, w = head switch.
float4 analogTapeGeometry(float2 p, float line, float tape, float track, float ts) {
    float tb = analogH21(float2(line, ts * 1.7)) - 0.5;
    // No vertical is straight, and the top lines lean like a flag.
    p.x += tape * (tb * 0.0022 + 0.0035 * sin(p.y * 23.0 + ts * 0.9) + 0.002 * sin(p.y * 61.0 - ts * 1.3));
    p.x += tape * 0.045 * exp(-p.y * 26.0) * (0.6 + 0.4 * sin(ts * 2.1));
    // The bottom lines were recorded while the heads changed over: they are sheared.
    float heads = smoothstep(0.962, 0.972, p.y);
    p.x += tape * heads * (0.035 + 0.05 * analogH11(ts * 3.3) + 0.012 * tb);
    // Where the heads lose the track, a band of lines tears sideways and climbs the picture.
    float by = fract(0.83 - ts * 0.061);
    float bh = 0.02 + 0.1 * track;
    float tband = (1.0 - smoothstep(bh * 0.35, bh, abs(p.y - by))) * step(0.02, track);
    p.x += tband * track * (0.05 * (analogH21(float2(line, ts)) - 0.5) + 0.06 * sin((p.y - by) / bh * 3.0));
    return float4(p, tband, heads);
}

/// The colour half of the tape look, laid over `col` by `tape`.
float3 analogTapeColour(layer2d child, sampler samp, float2 uv, float2 p, float3 col, float line, float tape, float track,
                        float ts, float2 cres, float tband, float heads) {
    // Colour is recorded far more coarsely than brightness and lands late: red on one side of an edge, blue on the other.
    float wpx = 5.5 / cres.x;
    float3 cl = analogSrc(child, samp, p - float2(wpx * 1.6, 0.0), false).rgb;
    float3 cr = analogSrc(child, samp, p + float2(wpx * 1.6, 0.0), false).rgb;
    float3 cw = (analogSrc(child, samp, p - float2(wpx * 3.5, 0.0), false).rgb + cl + cr
                 + analogSrc(child, samp, p + float2(wpx * 3.5, 0.0), false).rgb) * 0.25;
    float y0 = analogLum(col);
    float3 mixed = float3(cl.r, cw.g, cr.b);
    float3 chroma = mixed - analogLum(mixed);
    float3 taped = float3(y0 + 0.35 * (y0 - analogLum(cw))) + chroma * 1.25;
    // Highlights smear to the right.
    taped += max(analogLum(analogSrc(child, samp, p - float2(0.012, 0.0), false).rgb) - 0.75, 0.0) * 0.5;
    // Slow blotches of false colour, wide along the lines.
    float fc = sin(uv.y * 37.0 + ts * 0.7 + sin(uv.x * 2.3 + ts)) * sin(uv.y * 5.0 - ts * 0.3);
    taped += 0.035 * fc * float3(1.0, -0.4, -0.9);
    // Streaks along the lines, drop-outs, and the torn band full of snow.
    float st = analogH21(float2(floor(uv.x * cres.x / 14.0), line + ts * 7.0)) - 0.5;
    taped += st * (0.05 + 0.5 * tband * track + 0.3 * heads);
    float dropLine = step(0.9965 - 0.004 * track, analogH21(float2(line, ts * 5.1)));
    float dropAt = analogH21(float2(line, ts * 9.7));
    taped += dropLine * smoothstep(0.0, 0.01, uv.x - dropAt) * (1.0 - smoothstep(0.02, 0.16, uv.x - dropAt)) * 0.8;
    // Coarse speckle of false colour along the lines, and blotches where the oxide is worn.
    float2 cn = float2(floor(uv.x * cres.x / 26.0), floor(line / 2.0));
    taped += (float3(analogH21(cn + ts * 3.1), analogH21(cn + ts * 4.7), analogH21(cn + ts * 6.3)) - 0.5) * float3(0.055, 0.025, 0.07);
    float2 sq = float2(uv.x * 5.0, uv.y * 21.0) + ts * 0.37;
    float2 si = floor(sq);
    float2 sf = fract(sq);
    sf = sf * sf * (3.0 - 2.0 * sf);
    float blot = mix(mix(analogH21(si), analogH21(si + float2(1.0, 0.0)), sf.x),
                     mix(analogH21(si + float2(0.0, 1.0)), analogH21(si + float2(1.0, 1.0)), sf.x), sf.y);
    taped += smoothstep(0.74, 0.92, blot) * (analogH21(float2(floor(uv.x * cres.x / 5.0), line + ts)) - 0.35) * 0.2 * (0.3 + track);
    // The hue of the whole picture wanders.
    float hw = 0.07 * sin(ts * 0.53 + uv.y * 3.0);
    taped = mix(taped, taped.gbr, max(hw, 0.0));
    taped = mix(taped, taped.brg, max(-hw, 0.0));
    // The blacks of a tape are never black, and they are cold; the level pumps.
    taped = taped * (0.93 + 0.07 * sin(ts * 1.9)) + float3(0.03, 0.032, 0.055);
    return mix(col, taped, tape);
}

fragment float4 fragment_AnalogSignal(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    constant AnalogSignalExtra& extra [[buffer(1)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float fps = extra.timing.x;
    float lines = extra.timing.z;
    float seed = extra.timing.w;
    // Every noise seed comes from the frame number, so a frame depends only on time. The seed prop shifts them all.
    float frame = analogFrame(u.time, fps);
    float t = frame + seed * 131.0;
    float2 cres = u.viewport / max(u.frame.x, 1e-3);
    float2 uv = in.uv;

    float smear = u.p0.x, colorLag = u.p0.y, tear = u.p0.w;
    float rollSpeed = u.p1.x, hook = u.p1.z, hookAt = u.p1.w;
    float stat = u.p2.x, snow = u.p2.y, ghost = u.p2.z, sway = u.p2.w;
    float slip = u.p3.x, glitch = u.p3.z, raster = u.p3.w;
    bool wrap = abs(slip) > 0.0001;

    // The degaussing coil thumps about every two seconds, and settles within `degaussSettle` frames.
    float settle = extra.settle.x;
    float period = max(60.0, settle + 30.0);
    float k = clamp(1.0 - fmod(frame, period) / settle, 0.0, 1.0);
    float thump = u.p3.y > 0.0 ? k * k : 0.0;
    float degauss = u.p3.y * thump;
    float jitter = u.p0.z + 2.0 * thump;
    snow += 0.1 * thump;

    float2 p = uv;
    float line = floor(p.y * lines);

    // Vertical hold. A frame is two fields a sixtieth of a second apart, and a rolling picture has moved by the second.
    float roll = fract(rollSpeed * u.time);
    float roll2 = u.p1.y > 0.5 ? fract(rollSpeed * (u.time + 0.5 / fps)) : roll;
    if (hook != 0.0) {
        // The picture is held part-way through a roll, so the bend under its top edge shows.
        roll = fract(roll + 1.0 - hookAt);
        roll2 = fract(roll2 + 1.0 - hookAt);
    }
    float lineRoll = fmod(line, 2.0) < 0.5 ? roll : roll2;
    float rolled = p.y + lineRoll;
    float bar = smoothstep(0.0, 0.012, abs(fract(rolled) - 0.5) - 0.465);
    p.y = fract(rolled);

    // Each line starts a little early or late; in a tear whole bands of lines let go.
    float n = analogH21(float2(line, t)) - 0.5;
    float band = 0.0;
    for (int i = 0; i < 3; i++) {
        float c = analogH11(t * 1.31 + float(i) * 7.7);
        float w = 0.02 + 0.07 * analogH11(t * 0.77 + float(i) * 3.1);
        band += (1.0 - smoothstep(0.0, w, abs(p.y - c))) * (analogH11(t + float(i) * 5.3) - 0.35);
    }
    p.x += (jitter * n + sway * sin(p.y * 9.0 + t * 0.9)) / cres.x;
    p.x += tear * band * 0.22 + tear * n * 0.012;
    p.x += slip * (1.0 + 2.6 * (p.y - 0.5));
    // After the bar between two pictures the lines start late, and catch up within a few dozen of them.
    p.x += hook * exp(-p.y * 11.0);

    // A digital fault: slices slide, blocks jump, and in some slices the colours part or turn over.
    float gSplit = 0.0, gInv = 0.0, gStripe = 0.0;
    float gs = floor(frame / extra.timing.y) + 0.5 + seed * 7.3;
    if (glitch > 0.0) {
        analogGlitchSlice(p, gSplit, gInv, gStripe, glitch, gs, 0.0, 9.0, 0.5, 0.42);
        analogGlitchSlice(p, gSplit, gInv, gStripe, glitch, gs, 1.0, 37.0, 0.28, 0.16);
        float2 g = floor(p * float2(11.0, 8.0));
        if (analogH21(g + gs * 3.3) < glitch * 0.16) p += (analogH22(g + gs) - 0.5) * float2(0.34, 0.2);
    }
    if (degauss > 0.0) {
        float2 c0 = p - 0.5;
        p += degauss * 0.03 * float2(sin(c0.y * 9.0 + t * 2.3), cos(c0.x * 7.0 + t * 1.9)) * (0.35 + length(c0));
    }

    float3 col = analogBandwidth(child, samp, p, smear, colorLag, cres, wrap);
    if (ghost > 0.0) col += ghost * analogSrc(child, samp, p - float2(0.021, 0.0), wrap).rgb;

    // Snow, and the noise that fills a tear.
    float sn = analogH21(floor(uv * cres * float2(0.5, 1.0)) + t * 13.7);
    col += snow * (sn - 0.42) * (0.6 + 0.8 * abs(band) * tear);
    col += tear * abs(band) * (analogH21(float2(floor(uv.x * 90.0), line + t)) - 0.3) * 0.5;
    col *= 1.0 - bar * step(0.001, abs(lineRoll));

    // The centre tap gives the alpha, at the place the line was bent to.
    float alpha = analogSrc(child, samp, p, wrap).a;
    if (stat > 0.0) {
        // No picture and no sync, only the noise of the receiver with its gain right up.
        col = mix(col, float3(0.93, 0.97, 1.03) * analogStatic(uv, cres, line, t) * 0.74, stat);
        alpha = mix(alpha, 1.0, stat);
    }
    if (glitch > 0.0) {
        if (abs(gSplit) > 0.0005) {
            col.r = analogSrc(child, samp, p + float2(gSplit, 0.0), wrap).r;
            col.b = analogSrc(child, samp, p - float2(gSplit, 0.0), wrap).b;
        }
        // A slice that carries no picture, only the noise of the fault.
        col = mix(col, float3(0.1 + 0.3 * analogH21(float2(floor(uv.x * cres.x / 9.0), line + gs))) * float3(0.8, 0.9, 1.0), gInv * 0.8);
        // A slice that has lost every other pair of lines.
        col *= 1.0 - gStripe * step(0.5, fract(uv.y * cres.y / 6.0));
    }
    if (degauss > 0.0) {
        // The beams land on the wrong phosphors: patches of false colour that drift and die away.
        float ph = sin(uv.x * 4.1 + t * 0.9) + sin(uv.y * 5.3 - t * 1.3) + sin((uv.x + uv.y) * 3.1 + t * 0.5);
        float3 tint = 0.5 + 0.5 * cos(6.2832 * (ph * 0.33 + float3(0.0, 0.33, 0.67)));
        col *= mix(float3(1.0), tint * 1.7, clamp(degauss, 0.0, 1.0));
    }
    col += raster * float3(0.9, 0.95, 1.0);
    float3 rgb = linearSampleRGB(clamp(col, float3(0.0), float3(1.0)));
    return writeLayer(toPremul(straightColor(rgb, alpha)));
}

fragment float4 fragment_VHSTape(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float tape = u.p0.x, track = u.p0.y, hold = u.p0.z, fps = u.p0.w;
    float lines = u.p1.x, seed = u.p1.y;
    float frame = analogFrame(u.time, fps);
    float t = frame + seed * 131.0;
    // The pattern of faults is held for `hold` frames before a new one.
    float ts = floor(frame / hold) + seed * 7.0;
    float2 cres = u.viewport / max(u.frame.x, 1e-3);
    float2 uv = in.uv;
    float line = floor(uv.y * lines);

    // Lumen uv is y-down like the source: the flag lean is at the top (small y), the head switch at the bottom.
    float2 p = uv;
    float tband = 0.0;
    float heads = 0.0;
    if (tape > 0.0) {
        float4 geo = analogTapeGeometry(p, line, tape, track, ts);
        p = geo.xy;
        tband = geo.z;
        heads = geo.w;
    }

    float3 col = analogBandwidth(child, samp, p, u.p1.z, u.p1.w, cres, false);
    // The clean signal still has a little snow.
    float sn = analogH21(floor(uv * cres * float2(0.5, 1.0)) + t * 13.7);
    col += 0.03 * (sn - 0.42) * 0.6;
    if (tape > 0.0) col = analogTapeColour(child, samp, uv, p, col, line, tape, track, ts, cres, tband, heads);

    float alpha = analogSrc(child, samp, p, false).a;
    float3 rgb = linearSampleRGB(clamp(col, float3(0.0), float3(1.0)));
    return writeLayer(toPremul(straightColor(rgb, alpha)));
}

// Fixed tube look from the source's TUBE defaults (look.ts): the settings the components do not expose.
constant float crtRow = 1.05;          // height of one cell, in triads
constant float2 crtFill = float2(0.7, 0.78);   // part of a stripe and of a row that is phosphor
constant float crtCore = 0.8;          // how much hotter the middle of a cell is
constant float2 crtSkirt = float2(0.2, 0.13);  // glow round a cell: strength, reach in triads
constant float3 crtBlack = float3(0.0004, 0.0005, 0.0009);  // a tube that is on is never quite dark
constant float3 crtPR = float3(1.0, 0.13, 0.03);
constant float3 crtPG = float3(0.16, 1.0, 0.12);
constant float3 crtPB = float3(0.05, 0.08, 1.0);
constant float3 crtWhite = float3(0.95, 1.0, 1.12);

/// The picture the beam draws: straight linear colour plus the black of a lit raster. The layer is already linear.
float3 crtSig(layer2d child, sampler samp, float2 uv, float lod) {
    return toStraight(sampleLayerLevel(child, samp, uv, lod)).c.rgb + crtBlack;
}

/// What one phosphor triad shows for a beam colour.
float3 crtGlow(float3 c) {
    return (c.r * crtPR + c.g * crtPG + c.b * crtPB) * crtWhite;
}

/// The source's h21 hash, for the crystals and the grain of a mono tube.
float crtHash(float2 p) {
    float3 q = fract(float3(p.xyx) * 0.1031);
    q += dot(q, q.yzx + 33.33);
    return fract((q.x + q.y) * q.z);
}

/// One phosphor cell, a capsule that is a lamp. q is the place in it (triads from its middle), v how hard the beam
/// drives it. A cell driven harder is fatter and hotter in the middle; each cell throws a skirt of light round it.
float crtCell(float2 q, float v, float aa, thread float& skirt) {
    float e = sqrt(clamp(v, 0.0, 1.0));
    float2 he = float2(crtFill.x / 6.0, crtRow * crtFill.y * 0.5) * mix(0.7, 1.06, e);
    float r = min(he.x, he.y);
    float2 d = abs(q) - he + r;
    float sd = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
    float cov = smoothstep(aa, -aa, sd);
    float2 w = q / he;
    float core = mix(1.0, exp(-1.5 * dot(w, w)) * 1.75, crtCore);
    skirt = exp(-max(sd, 0.0) / crtSkirt.y);
    return cov * core;
}

/// Bayer 4x4 thresholds of the ordered dither, as in the source.
constant float ditherBayer[16] = {0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0, 3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0};

fragment float4 fragment_CRT(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    float2 uv = in.uv;
    int maskType = int(u.p0.x + 0.5);
    float lines = max(u.p0.y, 2.0);
    float scanDepth = u.p0.z;
    float triads = max(u.p0.w, 1.0);
    float halo = u.p1.x;
    float cornerDim = u.p1.y;
    float gain = u.p1.z;
    float maskAmount = u.p1.w;
    float2 beam = u.p2.xy;
    float scanNear = u.p2.z;

    float aspect = u.viewport.x / u.viewport.y;     // width over height of the picture
    float2 sigRes = float2(child.get_width(), child.get_height());
    float2 dx = dfdx(uv), dy = dfdy(uv);
    float fw = max(length(dx), length(dy));          // picture units per render pixel
    float lod = log2(max(fw * sigRes.x, 1.0));
    float2 cuv = clamp(uv, 0.002, 0.998);

    // The beam: the two nearest scan lines, each a gaussian whose width grows with brightness. Far away the
    // lines blur into the plain picture.
    float y = uv.y * lines;
    float ly = fw * lines;                           // lines per render pixel
    float yi = floor(y - 0.5);
    float3 beamSum = float3(0.0);
    #pragma unroll
    for (int k = 0; k < 2; k++) {
        float yc = yi + 0.5 + float(k);
        float d = y - yc;
        float3 s = crtSig(child, samp, float2(cuv.x, clamp(yc / lines, 0.002, 0.998)), lod);
        float3 bw = mix(float3(beam.x), float3(beam.y), sqrt(clamp(s, 0.0, 1.0)));
        beamSum += s * exp(-0.5 * d * d / (bw * bw)) / (bw * 2.5066);
    }
    float3 even = crtSig(child, samp, cuv, lod);
    float3 col = mix(even, beamSum, scanDepth * (1.0 - smoothstep(0.3, 0.75, ly)));

    float3 em;
    if (maskType == 3) {
        // A one-phosphor tube: the beam's brightness in the phosphor colour, a white-hot core, and a halo.
        float3 soft = crtSig(child, samp, cuv, lod + 3.5);
        float l = dot(col, float3(0.3, 0.59, 0.11));
        float grainy = 1.0 + 0.22 * (crtHash(floor(uv * sigRes * 1.7)) - 0.5) * (1.0 - smoothstep(0.2, 0.8, fw * sigRes.x * 1.7));
        em = u.color.rgb * l * grainy + float3(0.55, 0.6, 0.5) * l * l * 0.5;
        em += u.color.rgb * dot(soft, float3(0.3, 0.59, 0.11)) * halo;
    } else {
        float lodc = max(log2(sigRes.x / triads) - 0.4, 0.0);
        float3 e = col;
        if (maskType == 1 || maskType == 2) {
            // From far away the tube is a picture with lines in it. From close by it is cells, and each cell is
            // lit as a whole by what the beam gives it. The cells are across the picture width.
            float ref = u.viewport.x / 1920.0;
            float2 m = float2(uv.x, uv.y / aspect) * triads;
            float mp = fw * triads;                          // triads per render pixel
            float nearCell = smoothstep(0.25, 0.12, mp * ref);   // 0 under 4 px to a triad, 1 over 8
            float stripe = m.x * 3.0;
            float ci = floor(stripe);
            float3 lit = float3(0.0);
            float3 sk = float3(0.0);
            #pragma unroll
            for (int j = -1; j <= 1; j++) {
                float cj = ci + float(j);
                float ch = fmod(cj, 3.0);
                float tri = floor(cj / 3.0);
                float off = maskType == 1 ? 0.5 * fmod(tri, 2.0) : 0.0;   // slot cells stagger every other triad
                float yr = m.y / crtRow + off;
                float r0 = floor(yr);
                float side = fract(yr) > 0.5 ? 1.0 : -1.0;
                float3 sel = float3(ch < 0.5 ? 1.0 : 0.0, abs(ch - 1.0) < 0.5 ? 1.0 : 0.0, ch > 1.5 ? 1.0 : 0.0);
                float cx = (cj + 0.5) / 3.0;
                #pragma unroll
                for (int k = 0; k < 2; k++) {
                    float r = r0 + (k == 0 ? 0.0 : side);
                    float2 q = float2((stripe - cj - 0.5) / 3.0, (yr - r - 0.5) * crtRow);
                    if (maskType == 2) q.y = 0.0;
                    // What the beam gives this cell: the picture at its middle, averaged over its size.
                    float2 cc = float2(cx / triads, (r + 0.5 - off) * crtRow / triads * aspect);
                    float2 at = clamp(maskType == 2 ? float2(cc.x, uv.y) : cc, 0.002, 0.998);
                    float own = dot(crtSig(child, samp, at, lodc), sel);
                    if (scanNear > 0.0) {
                        // A coarse picture on a fine tube: each scan line is a band a cell or two high, dark between.
                        float bwn = mix(beam.x, beam.y, sqrt(clamp(own, 0.0, 1.0)));
                        float d0 = y - yi - 0.5, d1 = d0 - 1.0;
                        own *= mix(1.0, (exp(-0.5 * d0 * d0 / (bwn * bwn)) + exp(-0.5 * d1 * d1 / (bwn * bwn))) / (bwn * 2.5066), scanNear);
                    }
                    float v = mix(dot(col, sel), own, nearCell);
                    float skirt;
                    float c = crtCell(q, v, max(mp * 0.9, 0.01), skirt);
                    if (j == 0 && k == 0) lit += sel * v * c;
                    sk += sel * v * skirt;
                }
            }
            float avg = crtFill.x * (maskType == 2 ? 1.0 : crtFill.y) * mix(1.0, 0.86, crtCore) / 3.0;
            // The crystals of the phosphor show only when one cell is tens of pixels wide.
            float crystal = 1.0 + 0.2 * (crtHash(floor(m * float2(39.0, 13.0))) - 0.5) * smoothstep(0.07, 0.025, mp);
            float3 cells = (lit * crystal + sk * crtSkirt.x) / avg;
            // When a triad is smaller than a pixel the eye sees its average.
            float away = smoothstep(0.1, 0.42, mp);
            cells = mix(cells, col * (1.0 + 0.45 * crtSkirt.x / avg), away);
            e = mix(col, cells, maskAmount);
        }
        float3 soft = crtSig(child, samp, cuv, lodc + 3.2);
        em = crtGlow(e) + crtGlow(soft) * halo;
    }

    // Brightness falls off toward the corners of a tube.
    float2 cq = (uv - 0.5) * 2.0;
    em *= 1.0 - cornerDim * dot(cq * cq, cq * cq) * 0.5;

    float shutter = u.p3.x;
    if (shutter > 0.0) {
        // A short exposure: the lines the beam has just written blaze, those above are dying away.
        float frame = analogFrame(u.time, max(u.p2.w, 1.0));
        float shutterAt = fract(u.p3.w + frame * u.p3.y);
        float behind = fract(shutterAt - uv.y);
        em *= mix(1.0, exp(-behind * u.p3.z) * 3.4 + 0.085, shutter);
    }
    em *= gain;

    float alpha = toStraight(sampleLayerLevel(child, samp, uv, 0.0)).c.a;
    return writeLayer(toPremul(straightColor(em, alpha)));
}

fragment float4 fragment_Dither(
    FSIn in [[stage_in]],
    constant ShaderUniforms& u [[buffer(0)]],
    layer2d child [[texture(0)]],
    sampler samp [[sampler(0)]]
) {
    // Cells are in canvas pixels times the render scale, so the pattern does not change with the render size.
    float cell = max(u.p0.x * u.frame.x, 1.0);
    float levels = max(u.p0.y, 2.0);
    float2 cellIndex = floor(in.uv * u.viewport / cell);
    float4 c = toStraight(sampleLayerLevel(child, samp, (cellIndex + 0.5) * cell / u.viewport, 0.0)).c;
    // The pattern works on encoded values, as the source does.
    float3 enc = linearToSrgb3(clamp(c.rgb, float3(0.0), float3(1.0)));
    int2 bi = int2(cellIndex) & 3;
    float th = (ditherBayer[bi.x + bi.y * 4] + 0.5) / 16.0;
    float n = max(levels - 1.0, 1.0);
    float3 outEnc;
    if (u.p0.z > 0.5) {
        float l = pow(clamp(luma(enc), 0.0, 1.0), 0.8);
        outEnc = linearToSrgb3(clamp(u.color.rgb, float3(0.0), float3(1.0))) * (floor(l * n + th) / n);
    } else {
        outEnc = floor(enc * n + th) / n;
    }
    return writeLayer(toPremul(straightColor(linearSampleRGB(outEnc), c.a)));
}
// ── end Analogue video ─────────────────────────────────────────────────────────────────────────────
