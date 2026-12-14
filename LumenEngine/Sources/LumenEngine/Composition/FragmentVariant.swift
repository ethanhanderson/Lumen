import Foundation

/// The feature mask of a draw: function constant 1 (`kFragmentVariant` in `Shaders.metal`, I-REN-14).
///
/// A set bit says the feature may be in use. A clear bit removes the feature's code from the pipeline, so a large
/// fragment that uses few of its features needs fewer registers and runs faster. A bit is clear only when the shader's
/// own runtime test for the feature is false for every pixel of the draw, so the variant gives the pixels of the full
/// shader. Fragments without variants get 0; they do not read the constant.
enum FragmentVariant {
    /// Every feature in: the full shader (also what the shader assumes when no value is set).
    static let all: UInt32 = 0xFFFF_FFFF

    /// The bits of `fragment_LensDistortion`. Each mirrors one test in the shader; keep the two in step.
    enum Lens {
        /// `LensExtra.e[0].x` (edgePull) != 0: `lensEdgePull` returns `uv` unchanged at 0.
        static let edgePull: UInt32 = 1 << 0
        /// `LensExtra.e[1].y` (edgeChroma) > 0: `edgeChroma = max(e[1].y, 0)`.
        static let edgeChroma: UInt32 = 1 << 1
        /// `LensExtra.e[1].x` (edgeTiltShift) > 0 or `e[1].w` (edgeTiltShiftBottom) > 0: the tilt radius is
        /// `max(tiltAmount, 0)`, and `tiltAmount` is one of the two.
        static let tiltShift: UInt32 = 1 << 2
        /// `color.y` (lensCircle) > 0.
        static let circle: UInt32 = 1 << 3
        /// `p3.y` (noise) > 0.
        static let noise: UInt32 = 1 << 4
        /// `color.z` (grainMixer) > 0.
        static let grainMixer: UInt32 = 1 << 5
        /// `color.w` (grainOverlay) > 0.
        static let grainOverlay: UInt32 = 1 << 6
        /// `p3.x` (swirl) != 0: the swirl angle is `p3.x` times finite factors, and a 0 angle turns the tap by nothing.
        static let swirl: UInt32 = 1 << 7
        /// `p0.w` (bias) != 0: at 0 the fan curve `pow(t, 1 + 2|bias|)` is `t`.
        static let bias: UInt32 = 1 << 8
    }

    /// The value of function constant 1 for `call`: its mask, or `all` (the full shader) when `enabled` is false. 0 for a
    /// fragment without variants either way.
    static func constant(for call: DrawCall, enabled: Bool) -> UInt32 {
        guard call.entry == "fragment_LensDistortion" else { return 0 }
        return enabled ? mask(for: call) : all
    }

    /// The mask for `call`.
    /// - Ensures: 0 for a fragment without variants; for `fragment_LensDistortion`, a bit is clear only when the
    ///   shader test it names is false for these uniforms. A missing `LensExtra` block keeps its three bits set.
    static func mask(for call: DrawCall) -> UInt32 {
        guard call.entry == "fragment_LensDistortion" else { return 0 }
        return uniformBits(call.uniforms) | extendedBits(call.extended)
    }

    /// The bits that `ShaderUniforms` switch on.
    private static func uniformBits(_ u: NodeUniforms) -> UInt32 {
        var mask: UInt32 = 0
        if u.color.y > 0 { mask |= Lens.circle }
        if u.p3.y > 0 { mask |= Lens.noise }
        if u.color.z > 0 { mask |= Lens.grainMixer }
        if u.color.w > 0 { mask |= Lens.grainOverlay }
        if u.p3.x != 0 { mask |= Lens.swirl }
        if u.p0.w != 0 { mask |= Lens.bias }
        return mask
    }

    /// The bits that the `LensExtra` block switches on; all three when the block is missing.
    private static func extendedBits(_ extended: [SIMD4<Float>]) -> UInt32 {
        guard extended.count >= 2 else { return Lens.edgePull | Lens.edgeChroma | Lens.tiltShift }
        let pull = extended[0], tilt = extended[1]
        var mask: UInt32 = 0
        if pull.x != 0 { mask |= Lens.edgePull }
        if tilt.y > 0 { mask |= Lens.edgeChroma }
        if tilt.x > 0 || tilt.w > 0 { mask |= Lens.tiltShift }
        return mask
    }
}
