import Foundation
import Testing

@testable import LumenComponents

// Contract tests for `FrameCachePolicy.plan` (I-APP-PAGE-3). The order by `distanceFromCenter` has one test below.

private typealias Policy = FrameCachePolicy

private func request(_ id: String, native: (Int, Int), screen: (Double, Double), focused: Bool = false, distance: Double = 0) -> Policy.Request {
    Policy.Request(sceneID: id, nativeWidth: native.0, nativeHeight: native.1,
                   screenWidth: screen.0, screenHeight: screen.1, isFocused: focused, distanceFromCenter: distance)
}

private let ample = 1 << 40

/// The bytes a plan costs, by the contract: x 4/3 for a frame that is not focused.
private func cost(_ plan: Policy.Plan, _ requests: [Policy.Request], bytesPerPixel: Int) -> Double {
    var total = 0.0
    for request in requests {
        guard let size = plan.sizes[request.sceneID] else { continue }
        let bytes = Double(size.width * size.height * bytesPerPixel)
        total += request.isFocused ? bytes : bytes * 4 / 3
    }
    return total
}

@Suite("FrameCachePolicy: contracts")
struct FrameCachePolicyTests {
    @Test("I-APP-PAGE-3: the focused frame gets exactly its on-screen size, capped at native x maxOversample",
          arguments: [(960.0, 540.0, 2.0, 960, 540), (1920.0, 1080.0, 2.0, 1920, 1080),
                      (6000.0, 3375.0, 2.0, 3840, 2160), (4000.0, 2250.0, 1.0, 1920, 1080)])
    func focusedFrameGetsScreenSize(screenWidth: Double, screenHeight: Double, oversample: Double, expectedWidth: Int, expectedHeight: Int) {
        let requests = [request("f", native: (1920, 1080), screen: (screenWidth, screenHeight), focused: true)]
        let plan = Policy.plan(requests, budgetBytes: ample, bytesPerPixel: 4, maxOversample: oversample)
        #expect(plan.sizes["f"] == Policy.PixelSize(width: expectedWidth, height: expectedHeight))
    }

    @Test("an on-screen frame gets native divided by the largest power of two that keeps it as large as on screen",
          arguments: [(384.0, 216.0, 480, 270), (1152.0, 648.0, 1920, 1080), (960.0, 540.0, 960, 540),
                      (192.0, 108.0, 240, 135), (3840.0, 2160.0, 1920, 1080)])
    func onScreenFrameGetsPowerOfTwoSize(screenWidth: Double, screenHeight: Double, expectedWidth: Int, expectedHeight: Int) {
        let requests = [request("a", native: (1920, 1080), screen: (screenWidth, screenHeight))]
        let plan = Policy.plan(requests, budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["a"] == Policy.PixelSize(width: expectedWidth, height: expectedHeight))
    }

    @Test("an off-screen frame gets native / 8 when the budget allows, else nothing")
    func offScreenFrameGetsSmallestSizeOrNothing() {
        let requests = [request("off", native: (1920, 1080), screen: (0, 0))]
        let roomy = Policy.plan(requests, budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(roomy.sizes["off"] == Policy.PixelSize(width: 240, height: 135))
        let none = Policy.plan(requests, budgetBytes: 0, bytesPerPixel: 4, maxOversample: 2)
        #expect(none.sizes["off"] == nil)
    }

    @Test("I-APP-PAGE-3: a tight budget (39 frames of 2160x2160, 64 MiB) is respected; off-screen textures go first")
    func tightBudgetDropsOffScreenFirst() {
        let budget = 64 * 1024 * 1024
        var requests = [request("s0", native: (2160, 2160), screen: (2160, 2160), focused: true)]
        for index in 1...8 { requests.append(request("s\(index)", native: (2160, 2160), screen: (1300, 1300))) }
        for index in 9..<39 { requests.append(request("s\(index)", native: (2160, 2160), screen: (0, 0))) }
        let plan = Policy.plan(requests, budgetBytes: budget, bytesPerPixel: 4, maxOversample: 2)
        #expect(cost(plan, requests, bytesPerPixel: 4) <= Double(budget))
        #expect(plan.sizes["s0"] == Policy.PixelSize(width: 2160, height: 2160))
        let onScreen = (1...8).map { "s\($0)" }
        #expect(onScreen.allSatisfy { plan.sizes[$0] != nil })
        let fell = onScreen.contains { plan.sizes[$0] != Policy.PixelSize(width: 2160, height: 2160) }
        #expect(fell)
        if fell { for index in 9..<39 { #expect(plan.sizes["s\(index)"] == nil) } }
    }

    @Test("I-APP-PAGE-3: when only some off-screen frames fit, the ones that keep a texture come first in order")
    func partialBudgetKeepsEarlierOffScreenFrames() {
        let budget = 12 * 1024 * 1024
        var requests = [request("s0", native: (2160, 2160), screen: (1080, 1080), focused: true),
                        request("s1", native: (2160, 2160), screen: (432, 432))]
        for index in 2..<39 { requests.append(request("s\(index)", native: (2160, 2160), screen: (0, 0))) }
        let plan = Policy.plan(requests, budgetBytes: budget, bytesPerPixel: 4, maxOversample: 2)
        #expect(cost(plan, requests, bytesPerPixel: 4) <= Double(budget))
        #expect(plan.sizes["s0"] == Policy.PixelSize(width: 1080, height: 1080))
        #expect(plan.sizes["s1"] == Policy.PixelSize(width: 540, height: 540))
        let offScreenInOrder = plan.order.filter { $0 != "s0" && $0 != "s1" }
        let kept = offScreenInOrder.filter { plan.sizes[$0] != nil }
        #expect(kept.count >= 1 && kept.count < 37)
        #expect(Array(offScreenInOrder.prefix(kept.count)) == kept)
        #expect(kept.allSatisfy { plan.sizes[$0] == Policy.PixelSize(width: 270, height: 270) })
    }

    @Test("order: the focused frame first, frames on screen before frames off screen, every scene once")
    func orderStartsWithFocusedFrame() {
        let requests = [
            request("off1", native: (1920, 1080), screen: (0, 0)),
            request("on1", native: (1920, 1080), screen: (500, 281)),
            request("focus", native: (1920, 1080), screen: (1440, 810), focused: true),
            request("off2", native: (1920, 1080), screen: (0, 0)),
            request("on2", native: (1920, 1080), screen: (500, 281))
        ]
        let plan = Policy.plan(requests, budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.order.first == "focus")
        #expect(Set(plan.order) == Set(requests.map(\.sceneID)) && plan.order.count == requests.count)
        let lastOn = max(plan.order.firstIndex(of: "on1") ?? -1, plan.order.firstIndex(of: "on2") ?? -1)
        let firstOff = min(plan.order.firstIndex(of: "off1") ?? .max, plan.order.firstIndex(of: "off2") ?? .max)
        #expect(lastOn < firstOff)
    }

    @Test("(a) the focused frame keeps its aspect when a side would pass native x maxOversample")
    func focusedFrameKeepsAspectWhenCapped() {
        let plan = Policy.plan([request("f", native: (1920, 1080), screen: (8000, 1000), focused: true)], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        // factor = min(3840 / 8000, 2160 / 1000) = 0.48
        #expect(plan.sizes["f"] == Policy.PixelSize(width: 3840, height: 480))
    }

    @Test("(b) a frame on screen zoomed past native gets native, never more")
    func onScreenFramePastNativeGetsNative() {
        let plan = Policy.plan([request("a", native: (1920, 1080), screen: (7680, 4320))], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["a"] == Policy.PixelSize(width: 1920, height: 1080))
    }

    @Test("(b), (e) a fractional on-screen size picks d from the larger ratio and rounds up")
    func fractionalSizeRoundsUp() {
        // s = max(250.2 / 1001, 140.7 / 563) = 0.24995 -> d = 4 (1/4 >= s) -> 1001 / 4 = 250.25, 563 / 4 = 140.75
        let plan = Policy.plan([request("a", native: (1001, 563), screen: (250.2, 140.7))], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["a"] == Policy.PixelSize(width: 251, height: 141))
    }

    @Test("(b) the larger of the two ratios decides d")
    func largerRatioDecides() {
        // width ratio 0.1, height ratio 0.5 -> s = 0.5 -> d = 2
        let plan = Policy.plan([request("a", native: (2000, 1000), screen: (200, 500))], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["a"] == Policy.PixelSize(width: 1000, height: 500))
    }

    @Test("(e) every size is at least 1 x 1")
    func sizesAreAtLeastOnePixel() {
        let plan = Policy.plan([
            request("tiny", native: (3, 3), screen: (0.01, 0.01)),
            request("off", native: (5, 5), screen: (0, 0), distance: 1)
        ], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["tiny"] == Policy.PixelSize(width: 1, height: 1))
        #expect(plan.sizes["off"] == Policy.PixelSize(width: 1, height: 1))
    }

    @Test("(d) a plan that fits has overBudget false; one that cannot fit is returned as it is with overBudget true")
    func overBudgetFlag() {
        let fits = Policy.plan([request("a", native: (1920, 1080), screen: (960, 540))], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(!fits.overBudget)
        // The focused frame alone costs 1920 * 1080 * 4 bytes; the budget is smaller, and the focused frame never shrinks.
        let focused = Policy.plan([request("f", native: (1920, 1080), screen: (1920, 1080), focused: true)], budgetBytes: 1000, bytesPerPixel: 4, maxOversample: 2)
        #expect(focused.overBudget)
        #expect(focused.sizes["f"] == Policy.PixelSize(width: 1920, height: 1080))
        // A frame on screen steps down to d == 64 and still does not fit: 1920 / 64 = 30, 1080 / 64 = 16.875 -> 17.
        let stepped = Policy.plan([request("a", native: (1920, 1080), screen: (1920, 1080))], budgetBytes: 1000, bytesPerPixel: 4, maxOversample: 2)
        #expect(stepped.overBudget)
        #expect(stepped.sizes["a"] == Policy.PixelSize(width: 30, height: 17))
    }

    @Test("(d) on-screen frames step to the next larger d, the largest texture first")
    func largestTextureStepsFirst() {
        let requests = [
            request("big", native: (2000, 2000), screen: (2000, 2000), distance: 0),
            request("small", native: (1000, 1000), screen: (1000, 1000), distance: 1)
        ]
        // Native cost: (4_000_000 + 1_000_000) * 4 * 4/3 = 26_666_667. One step of "big" (1000 x 1000) gives
        // (1_000_000 + 1_000_000) * 4 * 4/3 = 10_666_667, which fits 11_000_000.
        let plan = Policy.plan(requests, budgetBytes: 11_000_000, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["big"] == Policy.PixelSize(width: 1000, height: 1000))
        #expect(plan.sizes["small"] == Policy.PixelSize(width: 1000, height: 1000))
        #expect(!plan.overBudget)
    }

    @Test("order: equal distances keep the order of the requests")
    func tiesKeepInputOrder() {
        let plan = Policy.plan([
            request("b", native: (1920, 1080), screen: (480, 270), distance: 10),
            request("a", native: (1920, 1080), screen: (480, 270), distance: 10),
            request("z", native: (1920, 1080), screen: (0, 0), distance: 5),
            request("y", native: (1920, 1080), screen: (0, 0), distance: 5)
        ], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.order == ["b", "a", "z", "y"])
    }

    // MARK: stale (I-APP-PAGE-4)

    private func stalePlan() -> Policy.Plan {
        Policy.Plan(sizes: ["a": Policy.PixelSize(width: 100, height: 50), "b": Policy.PixelSize(width: 10, height: 10)], order: ["a", "b"])
    }

    @Test("stale: a frame with no cached texture is listed, in plan order")
    func staleMissing() {
        let digests = ["a": "d1", "b": "d2"]
        let cached = ["b": Policy.CachedFrame(width: 10, height: 10, digest: "d2")]
        #expect(Policy.stale(stalePlan(), cached: cached, digests: digests) == ["a"])
    }

    @Test("stale: a frame with another digest is listed")
    func staleOtherDigest() {
        let digests = ["a": "d1", "b": "d2"]
        let cached = ["a": Policy.CachedFrame(width: 100, height: 50, digest: "old"), "b": Policy.CachedFrame(width: 10, height: 10, digest: "d2")]
        #expect(Policy.stale(stalePlan(), cached: cached, digests: digests) == ["a"])
    }

    @Test("stale: a texture smaller than planned in width or in height is listed")
    func staleSmaller() {
        let digests = ["a": "d1", "b": "d2"]
        let cached = ["a": Policy.CachedFrame(width: 99, height: 50, digest: "d1"), "b": Policy.CachedFrame(width: 10, height: 9, digest: "d2")]
        #expect(Policy.stale(stalePlan(), cached: cached, digests: digests) == ["a", "b"])
    }

    @Test("stale: a current texture, also one up to twice as large, is not listed; a frame outside the plan is not listed")
    func staleCurrentOrLarger() {
        let digests = ["a": "d1", "b": "d2", "other": "d3"]
        let cached = ["a": Policy.CachedFrame(width: 100, height: 50, digest: "d1"), "b": Policy.CachedFrame(width: 20, height: 20, digest: "d2")]
        #expect(Policy.stale(stalePlan(), cached: cached, digests: digests).isEmpty)
    }

    @Test("stale and evictable: a texture more than twice as wide or as high as planned is listed by both")
    func oversizedIsStaleAndEvictable() {
        let digests = ["a": "d1", "b": "d2"]
        let cached = ["a": Policy.CachedFrame(width: 201, height: 50, digest: "d1"), "b": Policy.CachedFrame(width: 10, height: 21, digest: "d2")]
        #expect(Policy.stale(stalePlan(), cached: cached, digests: digests) == ["a", "b"])
        #expect(Policy.evictable(stalePlan(), cached: cached) == ["a", "b"])
        let exactlyTwice = ["a": Policy.CachedFrame(width: 200, height: 100, digest: "d1"), "b": Policy.CachedFrame(width: 20, height: 20, digest: "d2")]
        #expect(Policy.evictable(stalePlan(), cached: exactlyTwice).isEmpty)
    }

    @Test("evictable: scenes outside the plan are listed, sorted")
    func evictableOutsideThePlan() {
        let cached = ["z": Policy.CachedFrame(width: 1, height: 1, digest: "x"), "a": Policy.CachedFrame(width: 100, height: 50, digest: "x"),
                      "m": Policy.CachedFrame(width: 5, height: 5, digest: "x"), "b": Policy.CachedFrame(width: 10, height: 10, digest: "x")]
        #expect(Policy.evictable(stalePlan(), cached: cached) == ["m", "z"])
        #expect(Policy.evictable(stalePlan(), cached: [:]).isEmpty)
    }

    @Test("plan: a non-finite screen size or distance never traps")
    func nonFiniteInputs() {
        let requests = [
            request("inf", native: (1920, 1080), screen: (.infinity, .infinity), distance: .infinity),
            request("nan", native: (1920, 1080), screen: (.nan, 100), distance: .nan),
            request("focused", native: (1920, 1080), screen: (.infinity, 200), focused: true, distance: -.infinity),
            request("ok", native: (1920, 1080), screen: (960, 540), distance: 3)
        ]
        let plan = Policy.plan(requests, budgetBytes: ample, bytesPerPixel: 4, maxOversample: 2)
        #expect(plan.sizes["inf"] == Policy.PixelSize(width: 240, height: 135), "off screen: native / 8")
        #expect(plan.sizes["nan"] == Policy.PixelSize(width: 240, height: 135))
        #expect(plan.sizes["focused"] == Policy.PixelSize(width: 1920, height: 1080), "focused with no usable screen size: native")
        #expect(plan.order.first == "focused" && plan.order[1] == "ok")
        #expect(Set(plan.order) == ["inf", "nan", "focused", "ok"])
    }
}

@Test("I-APP-PAGE-3: frames on screen render from the view centre outward, then frames off screen")
func orderGoesFromTheCentreOutward() {
    let plan = Policy.plan([
        request("far", native: (1920, 1080), screen: (480, 270), distance: 900),
        request("off", native: (1920, 1080), screen: (0, 0), distance: 100),
        request("near", native: (1920, 1080), screen: (480, 270), distance: 50),
        request("focus", native: (1920, 1080), screen: (1920, 1080), focused: true, distance: 400)
    ], budgetBytes: ample, bytesPerPixel: 4, maxOversample: 1)
    #expect(plan.order == ["focus", "near", "far", "off"])
}
