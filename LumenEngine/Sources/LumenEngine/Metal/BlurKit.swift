import Foundation

/// CPU half of gpu/kit/blur.ts: weights and compute resolutions. Weights are made in Double, as
/// in the library (JS numbers), then stored as Float like the WGSL `array<f32>` buffer.
enum BlurKit {
    static let halfKernel = 24 // DEFAULT_HALF_KERNEL
    static let defaultComputeWidth = 1024 // DEFAULT_COMPUTE_WIDTH
    static let defaultComputeHeight = 640 // DEFAULT_COMPUTE_HEIGHT
    /// withBloomCompute passes `{jitter: 1}` to createVariableGaussianBlurCompute.
    static let bloomJitter: Float = 1

    /// buildFixedWeights: sigma = halfKernel / 3, the whole kernel, normalized.
    static func fixedWeights(halfKernel: Int = halfKernel) -> [Float] {
        let sigma = Double(halfKernel) / 3
        var weights: [Double] = []
        var sum = 0.0
        for i in -halfKernel...halfKernel {
            let w = exp(-Double(i * i) / (2 * sigma * sigma))
            weights.append(w)
            sum += w
        }
        return weights.map { Float($0 / sum) }
    }

    /// buildTruncatedWeights: active half = clamp(ceil(3σ), 1, halfKernel), zeros outside it.
    static func truncatedWeights(halfKernel: Int = halfKernel, sigma: Double) -> (weights: [Float], activeHalf: Int) {
        let size = halfKernel * 2 + 1
        let activeHalf = max(1, min(halfKernel, Int((sigma * 3).rounded(.up))))
        var weights = [Double](repeating: 0, count: size)
        var total = 0.0
        for i in -halfKernel...halfKernel where abs(i) <= activeHalf {
            let w = exp(-Double(i * i) / (2 * sigma * sigma))
            weights[i + halfKernel] = w
            total += w
        }
        return (weights.map { Float($0 / total) }, activeHalf)
    }

    /// buildFixedBlurPassPlan: while 3σ fits in `halfKernel` unit-spaced taps, stride is 1. Past that, the same taps spread
    /// out (stride = 3σ / halfKernel) and the weights describe the Gaussian at tap spacing (σ / stride).
    static func fixedPassPlan(halfKernel: Int = halfKernel, sigma: Double) -> (weights: [Float], activeHalf: Int, stride: Double) {
        let stride = max(1, sigma * 3 / Double(halfKernel))
        let plan = truncatedWeights(halfKernel: halfKernel, sigma: sigma / stride)
        return (plan.weights, plan.activeHalf, stride)
    }

    /// aspectAwareComputeRes: the long edge is max(1024, 640); the other edge follows the aspect.
    static func aspectAwareComputeRes(width: Int, height: Int) -> (width: Int, height: Int) {
        let longEdge = Double(max(defaultComputeWidth, defaultComputeHeight))
        let aspect = height > 0 ? Double(width) / Double(height) : 1
        let w = aspect >= 1 ? longEdge : jsRound(longEdge * aspect)
        let h = aspect >= 1 ? jsRound(longEdge / aspect) : longEdge
        return (max(8, Int(w)), max(8, Int(h)))
    }

    /// createGaussianBlurCompute sigmas: sigmaH = max(radius × 0.5, 0.001), sigmaV = sigmaH / scaleY.
    static func truncatedSigmas(radius: Double, inputHeight: Int, computeHeight: Int = defaultComputeHeight) -> (h: Double, v: Double) {
        let scaleY = Double(inputHeight) / Double(computeHeight)
        let sigmaH = max(radius * 0.5, 0.001)
        let sigmaV = max(sigmaH / scaleY, 0.001)
        return (sigmaH, sigmaV)
    }

    /// JavaScript `Math.round`: halves round toward +∞.
    private static func jsRound(_ value: Double) -> Double {
        (value + 0.5).rounded(.down)
    }
}
