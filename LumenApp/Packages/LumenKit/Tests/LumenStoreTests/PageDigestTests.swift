import LumenComponents
import Testing

@testable import LumenStore

// Contract tests for `PageDigest.of`: the scene ids in order and the width and height of each frame. Written from the `///` contract only.

private func frame(_ id: String, _ x: Double, _ y: Double, width: Double = 1920, height: Double = 1080) -> PageFrame {
    PageFrame(sceneID: id, rect: FrameRect(x: x, y: y, width: width, height: height))
}

private let basePage = [frame("a", 0, 0), frame("b", 2000, 0), frame("c", 4000, 0)]

@Suite("PageDigest.of: contract")
struct PageDigestTests {
    @Test("the digest is 16 lowercase hex characters, also for an empty page")
    func digestShape() {
        for frames in [basePage, [], [basePage[0]]] {
            let value = PageDigest.of(frames).value
            #expect(value.count == 16)
            #expect(value.allSatisfy { "0123456789abcdef".contains($0) })
        }
    }

    @Test("equal sizes in the same order give an equal digest, whatever the position")
    func equalFramesEqualDigest() {
        #expect(PageDigest.of(basePage) == PageDigest.of(basePage.map { $0 }))
        let elsewhere = basePage.map { frame($0.sceneID, $0.rect.x + 7, $0.rect.y - 3) }
        #expect(PageDigest.of(elsewhere) == PageDigest.of(basePage))
    }

    @Test("the digest changes when a frame changes its width or its height")
    func changesOnResize() {
        var wider = basePage
        wider[0].rect.width = 1921
        #expect(PageDigest.of(wider) != PageDigest.of(basePage))
        var higher = basePage
        higher[2].rect.height += 0.5
        #expect(PageDigest.of(higher) != PageDigest.of(basePage))
    }

    @Test("the digest changes when a frame is added or removed")
    func changesOnAddAndRemove() {
        let added = basePage + [frame("d", 6000, 0)]
        let removed = Array(basePage.dropLast())
        #expect(PageDigest.of(added) != PageDigest.of(basePage))
        #expect(PageDigest.of(removed) != PageDigest.of(basePage))
        #expect(PageDigest.of(added) != PageDigest.of(removed))
        #expect(PageDigest.of([]) != PageDigest.of(basePage))
    }

    @Test("the digest changes when the order changes, even with the same sizes")
    func changesOnReorder() {
        let reordered = [basePage[1], basePage[0], basePage[2]]
        #expect(PageDigest.of(reordered) != PageDigest.of(basePage))
        let swappedIDs = [frame("b", 0, 0), frame("a", 2000, 0), frame("c", 4000, 0)]
        #expect(PageDigest.of(swappedIDs) != PageDigest.of(basePage))
    }
}
