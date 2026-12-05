import CoreGraphics
import Foundation
import LumenComponents
import LumenEdit
import LumenStore
import Metal
import Synchronization

/// The frames of the first page of a launch, started before the window exists (I-APP-RUN-3).
///
/// `LaunchPipeline.begin()` knows the page snapshot and the libraries at about 150 ms, and the window has a canvas at about 380 ms.
/// With the canvas size of the last launch it plans the pictures as the canvas will (`FrameCachePolicy.plan`), and the pool renders
/// them in that time. The canvas takes the pool and the inbox (`take()`) and goes on from there: a frame that its plan sizes the same is
/// not rendered again (I-APP-PAGE-4). A launch in a focused view starts nothing. `LaunchPipeline` starts the frames after its launch
/// wait ended (I-APP-RUN-3): the first picture of the window does not wait for them.
final class FramePrewarm: Sendable {
    static let shared = FramePrewarm()

    /// One job that was started.
    struct Job: Sendable {
        var ref: SceneRef
        var digest: SceneDigest
        var width: Int
        var height: Int
    }

    /// What `take()` gives to the canvas.
    struct Started: Sendable {
        var pageKey: String
        var pool: FrameRenderPool
        var inbox: FrameInbox
        var jobs: [Job]
    }

    /// The hand-off between the launch (`start`) and the canvas (`take`). `start` runs after the launch wait ended, so a canvas may
    /// ask first: then `claimed` is true and `start` renders nothing (two pools would render the page twice).
    private struct Slot {
        var started: Started?
        var claimed = false
    }

    private let slot = Mutex(Slot())

    private init() {}

    /// Plans and starts the pictures of `page` for a canvas of `viewSize` points at `scale`. Returns at once.
    /// - Requires: called off the main thread is not needed: it reads no store and no file, and it makes no Metal object.
    func start(page: PageSnapshot, scenes: [SceneRef: PageSceneSource], viewSize: CGSize, scale: Double, device: MTLDevice) {
        // The same grid as the window will show (I-APP-UI-4), so a picture has the size that the canvas asks for.
        let page = PageModel.laidOut(page, viewSize: viewSize)
        guard let viewport = PageModel.fittedViewport(of: page, viewSize: viewSize) else { return }
        let requests = PageModel.cacheRequests(frames: page.frames, viewport: viewport, viewSize: viewSize, backingScale: scale, focusedScene: nil)
        let plan = FrameCachePolicy.plan(requests, budgetBytes: FrameCache.budget(for: device), bytesPerPixel: 4, maxOversample: 2)
        let byScene = Dictionary(page.frames.map { ($0.ref.scene, $0) }, uniquingKeysWith: { first, _ in first })
        let jobs = plan.order.compactMap { scene -> FrameJob? in
            guard let frame = byScene[scene], let size = plan.sizes[scene], let source = scenes[frame.ref] else { return nil }
            return FrameJob(ref: frame.ref, digest: frame.sceneDigest, json: source.json, assetDirectory: source.assetDirectory,
                            width: size.width, height: size.height, time: nil)
        }
        guard !jobs.isEmpty else { return }
        let pool = FrameRenderPool(workers: FrameRenderPool.defaultWorkers)
        let inbox = FrameInbox()
        let started = Started(pageKey: page.category.id, pool: pool, inbox: inbox, jobs: jobs.map { Job(ref: $0.ref, digest: $0.digest, width: $0.width, height: $0.height) })
        // The check, the slot and the first submit happen under one lock, so a canvas that claims the slot sees the whole hand-off.
        let taken = slot.withLock { slot -> Bool in
            guard !slot.claimed else { return false }
            slot.started = started
            pool.submit(jobs) { inbox.receive($0) }
            return true
        }
        guard taken else { return }
        LaunchProfile.mark("frames started")
        FrameRenderPool.warmCompositor(device: device)
        LaunchProfile.mark("compositor warm")
    }

    /// The frames that a launch started, one time. nil when it started none (yet) or a canvas took them already. A call before
    /// `start` claims the slot: the launch then starts nothing.
    func take() -> Started? {
        slot.withLock { state in
            defer {
                state.started = nil
                state.claimed = true
            }
            return state.started
        }
    }
}
