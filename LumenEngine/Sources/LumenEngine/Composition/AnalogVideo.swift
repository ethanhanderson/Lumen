import Foundation

/// Props to uniforms for the analogue video passes, ported from VHS Productions
/// (https://github.com/dmitrykurash/vhs-productions, MIT, Copyright (c) 2026 Dmitry Kurash).
/// The source's 49 shader filters are settings of one machine (a signal, a tape, a tube); here they are four components.
/// Pixel props are canvas pixels; the fragments multiply them by `pixelScale` (I-REN-4). An `fps` of 0 (or below) holds a pass
/// on frame 0: the picture no longer changes with time, and `seed` picks the frame of noise it shows.
/// The layouts below are the contract with `fragment_AnalogSignal`, `fragment_VHSTape`, `fragment_CRT` and `fragment_Dither`.
enum AnalogVideo {
    /// Requires: `kind` is `.analogSignal`, `.vhsTape`, `.crt` or `.dither`.
    /// Ensures: `uniforms` and `extended` hold the layout that the kind's fragment reads.
    static func pack(_ kind: DrawKind, props: Props, uniforms: inout NodeUniforms, extended: inout [SIMD4<Float>]) {
        switch kind {
        case .analogSignal: packSignal(props, &uniforms, &extended)
        case .vhsTape: packTape(props, &uniforms)
        case .crt: packTube(props, &uniforms)
        case .dither: packDither(props, &uniforms)
        default: preconditionFailure("AnalogVideo.pack: \(kind) is not an analogue video pass")
        }
    }

    /// AnalogSignal (A01–A12, A16, A17). Defaults are the source's clean signal (`SIGNAL` in look.ts).
    /// p0 = (smear px, colorLag px, jitter px, tear). p1 = (rollSpeed rolls/s, splitFields, hook widths, hookAt).
    /// p2 = (static, snow, ghost, sway px). p3 = (slip widths, degauss, glitch, raster).
    /// extended[0] = (fps, glitchHold frames, lines, seed). extended[1] = (degaussSettle frames, 0, 0, 0).
    private static func packSignal(_ props: Props, _ uniforms: inout NodeUniforms, _ extended: inout [SIMD4<Float>]) {
        uniforms.p0 = SIMD4(props.number("smear", 1.3), props.number("colorLag", 1.1), props.number("jitter", 0.5), props.number("tear", 0))
        uniforms.p1 = SIMD4(props.number("roll", 0), props.bool("splitFields", true) ? 1 : 0, props.number("hook", 0), props.number("hookAt", 0.3))
        uniforms.p2 = SIMD4(props.number("static", 0), props.number("snow", 0.03), props.number("ghost", 0.03), props.number("sway", 0.6))
        uniforms.p3 = SIMD4(props.number("slip", 0), props.number("degauss", 0), props.number("glitch", 0), props.number("raster", 0))
        extended = [
            SIMD4(max(props.number("fps", 30), 0), max(props.number("glitchHold", 2), 1), max(props.number("lines", 480), 2), props.number("seed", 0)),
            SIMD4(max(props.number("degaussSettle", 12), 1), 0, 0, 0),
        ]
    }

    /// VHSTape (A13). p0 = (wear, tracking, hold frames, fps). p1 = (lines, seed, smear px, colorLag px).
    private static func packTape(_ props: Props, _ uniforms: inout NodeUniforms) {
        uniforms.p0 = SIMD4(props.number("wear", 0.9), props.number("tracking", 0.35), max(props.number("hold", 2), 1), max(props.number("fps", 30), 0))
        uniforms.p1 = SIMD4(max(props.number("lines", 480), 2), props.number("seed", 0), props.number("smear", 1.3), props.number("colorLag", 1.1))
    }

    /// CRT (E01–E06), the tube seen flat and face on. The `tube` prop (not `mask`: every node has a `mask` prop) gives the
    /// mask type: 0 none, 1 slot, 2 grille, 3 mono.
    /// p0 = (mask, lines, scanDepth, triads). p1 = (halo, cornerDim, gain, maskAmount).
    /// p2 = (beamDark lines, beamBright lines, scanNear, fps). p3 = (shutter, shutterSpeed pictures/frame, shutterFall, shutterFrom).
    /// color = phosphor of the mono tube (linear P3).
    private static func packTube(_ props: Props, _ uniforms: inout NodeUniforms) {
        let masks: [String: Float] = ["none": 0, "slot": 1, "grille": 2, "mono": 3]
        uniforms.p0 = SIMD4(masks[props.string("tube", "slot")] ?? 1, max(props.number("lines", 480), 2), props.number("scanDepth", 0.8), max(props.number("triads", 320), 1))
        uniforms.p1 = SIMD4(props.number("halo", 0.05), props.number("cornerDim", 0.35), props.number("gain", 1), props.number("maskAmount", 1))
        uniforms.p2 = SIMD4(max(props.number("beamDark", 0.24), 0.05), max(props.number("beamBright", 0.42), 0.05), props.number("scanNear", 0), max(props.number("fps", 30), 0))
        uniforms.p3 = SIMD4(props.number("shutter", 0), props.number("shutterSpeed", 0.2), max(props.number("shutterFall", 7), 0.1), props.number("shutterFrom", 0.34))
        uniforms.color = props.color("phosphor", "#70ff95")
    }

    /// Dither (A15). p0 = (size px, levels, mono, 0). color = tint (linear P3).
    private static func packDither(_ props: Props, _ uniforms: inout NodeUniforms) {
        uniforms.p0 = SIMD4(max(props.number("size", 5), 1), max(props.number("levels", 2), 2), props.bool("mono", false) ? 1 : 0, 0)
        uniforms.color = props.color("tint", "#ffffff")
    }
}
