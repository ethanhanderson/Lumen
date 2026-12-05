import Foundation
import LumenComponents
import LumenEdit
import LumenEngine
import LumenStore
import Metal
import QuartzCore

/// The pictures of the frames of the shown page (I-APP-PAGE-3, I-APP-PAGE-4).
///
/// The canvas render thread owns it: every call runs on that thread. It is not `Sendable`, because `MTLTexture` is not.
/// A result from `FrameRenderPool` arrives on a worker thread and is passed to the render thread, which gives it to this
/// cache (see `FrameResult`).
///
/// Rules:
/// - I-APP-PAGE-3: the sum of the texture sizes stays inside `budgetBytes` (`FrameCachePolicy.plan` decides the sizes: the focused
///   frame gets its on-screen pixel size, capped at native times `maxOversample`; `Plan.overBudget` says when it cannot). The page
///   canvas plans with `isFocused == false` for every frame: the focused scene draws in the live editor, not here.
/// - I-APP-PAGE-4: a frame whose scene digest and texture size did not change is never rendered again. Only `invalidate`,
///   a new digest, or a plan with a larger size makes a job. A texture larger than planned by no more than twice on both sides stays.
/// - The cache never calls `ShaderRenderer` and never runs on the main thread (I-APP-RUN-1).
final class FrameCache {
    private struct Entry {
        var texture: any MTLTexture
        var digest: SceneDigest
        var width: Int
        var height: Int
    }

    /// What was asked of the pool for one frame and has not come back yet.
    private struct Requested {
        var digest: SceneDigest
        var width: Int
        var height: Int
    }

    /// A picture that may lack a photo (media warnings, or not all media of the frame was ready). It is asked for again.
    private struct Retry {
        /// Asks that were made after the first render.
        var used: Int
        /// When to ask again, in `CACurrentMediaTime()` seconds. nil: an ask runs now, or the retries are used up.
        var due: CFTimeInterval?
    }

    /// A provisional picture is asked for again after this many seconds, at most `maxRetries` times.
    static let retryDelay: CFTimeInterval = 1
    static let maxRetries = 2

    private let compositor: CanvasCompositor
    private let pool: FrameRenderPool
    private let budgetBytes: Int
    private var entries: [SceneRef: Entry] = [:]
    private var requested: [SceneRef: Requested] = [:]
    /// Frames whose render failed, with the digest that failed: no new job until the digest changes or the page is shown again.
    private var failed: [SceneRef: SceneDigest] = [:]
    private var provisional: [SceneRef: Retry] = [:]
    /// The digest each frame should show, and the planned size, from the last `update`.
    private var wanted: [SceneRef: SceneDigest] = [:]
    private var planned: [SceneRef: FrameCachePolicy.PixelSize] = [:]
    private var lastPlanOrder: [SceneRef] = []
    /// True after the first `update` of this generation: before it the cache knows no plan, so it is not complete.
    private var hasPlanned = false
    /// Frames that have no scene in memory (yet): they get no job and do not keep the page from being complete.
    private var missing: Set<SceneRef> = []
    /// Grows with `removeAll()`. A job carries the generation that made it; a result of another generation is dropped.
    private var generation = 0
    /// Where a finished render goes: the inbox of the canvas, which wakes the render thread.
    private let deliver: @Sendable (sending FrameResult) -> Void

    init(compositor: CanvasCompositor, pool: FrameRenderPool, budgetBytes: Int, deliver: @escaping @Sendable (sending FrameResult) -> Void) {
        self.compositor = compositor
        self.pool = pool
        self.budgetBytes = budgetBytes
        self.deliver = deliver
    }

    /// Plans the textures and starts the renders that are missing.
    /// - Ensures: applies `FrameCachePolicy.plan(requests, budgetBytes:, bytesPerPixel: 4, maxOversample:)`, and asks
    ///   `FrameCachePolicy.stale(_:cached:digests:)` (the pure form of I-APP-PAGE-4) which frames need a render. It submits one job,
    ///   in plan order, for each id that `stale` returns: no texture, another scene digest than `frames` says, or a texture
    ///   smaller than planned (a larger texture within twice the plan is kept), and for each provisional picture whose retry is due.
    ///   It drops each texture that `FrameCachePolicy.evictable` names and the plan leaves out.
    /// - Ensures: a frame that is current (same digest, same planned size) gets no job. A frame whose `scenes` returns nil gets none.
    /// - Parameter scenes: gives the scene JSON and asset folder of a frame, read from memory on the calling thread.
    func update(
        _ requests: [FrameCachePolicy.Request],
        frames: [PageFrameInfo],
        now: CFTimeInterval = CACurrentMediaTime(),
        scenes: (SceneRef) -> (json: Data, assetDirectory: URL?)?
    ) {
        let plan = FrameCachePolicy.plan(requests, budgetBytes: budgetBytes, bytesPerPixel: 4, maxOversample: 2)
        let byScene = Dictionary(frames.map { ($0.ref.scene, $0) }, uniquingKeysWith: { first, _ in first })
        wanted = Dictionary(frames.map { ($0.ref, $0.sceneDigest) }, uniquingKeysWith: { first, _ in first })
        planned = [:]
        for (scene, size) in plan.sizes {
            if let frame = byScene[scene] { planned[frame.ref] = size }
        }
        lastPlanOrder = plan.order.compactMap { byScene[$0]?.ref }
        hasPlanned = true
        missing = []
        dropEntriesOutsidePlan(plan, frames: frames)
        let digests = Dictionary(frames.map { ($0.ref.scene, $0.sceneDigest.value) }, uniquingKeysWith: { first, _ in first })
        let stale = FrameCachePolicy.stale(plan, cached: cachedFrames(), digests: digests)
        let retries = plan.order.filter { scene in
            guard let ref = byScene[scene]?.ref, !stale.contains(scene), let due = provisional[ref]?.due else { return false }
            return due <= now
        }
        let jobs = (stale + retries).compactMap { scene -> FrameJob? in
            guard let frame = byScene[scene], let size = plan.sizes[scene] else { return nil }
            return job(for: frame, size: size, scenes: scenes)
        }
        trimToBudget()
        if !jobs.isEmpty { pool.submit(jobs, deliver: deliver) }
    }

    private func cachedFrames() -> [String: FrameCachePolicy.CachedFrame] {
        Dictionary(entries.map { ref, entry in
            (ref.scene, FrameCachePolicy.CachedFrame(width: entry.width, height: entry.height, digest: entry.digest.value))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The job for one frame, or nil when it needs none: it was asked for already, it failed at this digest, or it has no scene.
    private func job(for frame: PageFrameInfo, size: FrameCachePolicy.PixelSize, scenes: (SceneRef) -> (json: Data, assetDirectory: URL?)?) -> FrameJob? {
        let ref = frame.ref
        if let ask = requested[ref], ask.digest == frame.sceneDigest, ask.width >= size.width, ask.height >= size.height { return nil }
        if failed[ref] == frame.sceneDigest { return nil }
        guard let source = scenes(ref) else {
            missing.insert(ref)
            return nil
        }
        requested[ref] = Requested(digest: frame.sceneDigest, width: size.width, height: size.height)
        if var retry = provisional[ref], retry.due != nil {
            retry.used += 1
            retry.due = nil
            provisional[ref] = retry
        }
        return FrameJob(ref: ref, digest: frame.sceneDigest, json: source.json, assetDirectory: source.assetDirectory,
                        width: size.width, height: size.height, time: nil, generation: generation)
    }

    /// Drops each texture of a frame that left the page, and each that `FrameCachePolicy.evictable` names for a scene that the plan
    /// leaves out. A texture that is too large for its plan stays until the render at the planned size replaces it: no placeholder shows
    /// in between (`trimToBudget` keeps the sum inside the budget).
    private func dropEntriesOutsidePlan(_ plan: FrameCachePolicy.Plan, frames: [PageFrameInfo]) {
        let onPage = Set(frames.map(\.ref))
        let byScene = Dictionary(entries.keys.map { ($0.scene, $0) }, uniquingKeysWith: { first, _ in first })
        for scene in FrameCachePolicy.evictable(plan, cached: cachedFrames()) where plan.sizes[scene] == nil {
            if let ref = byScene[scene] { entries[ref] = nil }
        }
        for ref in Array(entries.keys) where !onPage.contains(ref) { entries[ref] = nil }
        for ref in Array(requested.keys) where !onPage.contains(ref) { requested[ref] = nil }
        for ref in Array(failed.keys) where !onPage.contains(ref) { failed[ref] = nil }
        for ref in Array(provisional.keys) where entries[ref] == nil { provisional[ref] = nil }
    }

    /// A texture that is larger than planned stays (no render), but the whole cache stays inside the budget (I-APP-PAGE-3):
    /// the largest oversize textures go first, the textures of the frames last in plan order first.
    private func trimToBudget() {
        var total = entries.values.reduce(0) { $0 + $1.width * $1.height * 4 }
        guard total > budgetBytes else { return }
        for ref in lastPlanOrder.reversed() where total > budgetBytes {
            guard let entry = entries[ref], let size = planned[ref], entry.width > size.width || entry.height > size.height else { continue }
            entries[ref] = nil
            total -= entry.width * entry.height * 4
        }
    }

    /// Tells the cache about jobs that a launch started before the cache existed (`FramePrewarm`): their results come to `accept`
    /// and the cache does not ask for them again.
    func seed(_ jobs: [FramePrewarm.Job]) {
        for job in jobs { requested[job.ref] = Requested(digest: job.digest, width: job.width, height: job.height) }
    }

    /// Takes a finished render from the pool.
    /// - Ensures: a result of an older generation (the page changed) is dropped. The texture replaces the entry of `job.ref` when the
    ///   plan wants it: `job.digest` is the digest the cache wants and the size is not more than twice the planned size; else it is
    ///   dropped. A result that comes before the first `update` is kept: `update` drops what the plan leaves out and renders what is stale.
    /// - Ensures: a provisional picture is kept, and `nextRetry` says when to ask again (at most `maxRetries` times).
    func accept(_ result: sending FrameResult) {
        switch result {
        case .rendered(let job, let texture, let isProvisional):
            guard job.generation == generation else { return }
            guard isWanted(job) else {
                if requested[job.ref]?.digest == job.digest { requested[job.ref] = nil }
                return
            }
            requested[job.ref] = nil
            failed[job.ref] = nil
            entries[job.ref] = Entry(texture: texture, digest: job.digest, width: job.width, height: job.height)
            noteProvisional(job.ref, isProvisional: isProvisional)
            LaunchProfile.note("frame rendered \(job.ref) \(job.width)x\(job.height)\(isProvisional ? " provisional" : "")")
        case .failed(let job, let message):
            guard job.generation == generation else { return }
            NSLog("Lumen: the frame %@ did not render: %@", "\(job.ref)", message)
            requested[job.ref] = nil
            failed[job.ref] = job.digest
        }
    }

    /// True when the current plan wants this render: the digest is the wanted one, and the size is not above twice the planned size.
    private func isWanted(_ job: FrameJob) -> Bool {
        guard !wanted.isEmpty else { return true }
        guard wanted[job.ref] == job.digest, let size = planned[job.ref] else { return false }
        return job.width <= 2 * size.width && job.height <= 2 * size.height
    }

    private func noteProvisional(_ ref: SceneRef, isProvisional: Bool) {
        guard isProvisional else {
            provisional[ref] = nil
            return
        }
        let used = provisional[ref]?.used ?? 0
        provisional[ref] = Retry(used: used, due: used < Self.maxRetries ? CACurrentMediaTime() + Self.retryDelay : nil)
    }

    /// When the next provisional picture is asked for again, or nil when none waits.
    var nextRetry: CFTimeInterval? {
        provisional.values.compactMap(\.due).min()
    }

    /// The texture size that the last plan gave to a frame, or nil when it has none. The motion loop draws at this size (I-APP-PAGE-5).
    func plannedSize(for ref: SceneRef) -> FrameCachePolicy.PixelSize? {
        planned[ref]
    }

    /// The picture of a frame, or nil when it has none yet (the canvas draws a placeholder).
    func texture(for ref: SceneRef) -> (any MTLTexture)? {
        entries[ref]?.texture
    }

    /// Marks one frame stale: its texture is kept to draw until the new render arrives, and the next `update` makes a job for it.
    func invalidate(_ ref: SceneRef) {
        failed[ref] = nil
        provisional[ref] = nil
        requested[ref] = nil
        guard var entry = entries[ref] else { return }
        entry.digest = SceneDigest(value: "stale")
        entries[ref] = entry
    }

    /// Drops every texture and cancels every job (the page changed or the canvas left the window). A result of a job that was
    /// made before is dropped by its generation, also when a worker delivers it after this call.
    func removeAll() {
        generation += 1
        pool.cancelAll()
        entries = [:]
        requested = [:]
        failed = [:]
        provisional = [:]
        wanted = [:]
        planned = [:]
        lastPlanOrder = []
        hasPlanned = false
        missing = []
    }

    /// True when every planned frame has a current texture, or has failed at the digest it should show, or has no scene.
    /// A provisional picture counts: it shows, and its retry runs in the background.
    var isComplete: Bool {
        guard hasPlanned else { return false }
        return lastPlanOrder.allSatisfy(isSettled)
    }

    /// How many planned frames are settled (see `isComplete`) and how many are planned. The dock shows it while a page fills.
    var fillProgress: (done: Int, total: Int) {
        (lastPlanOrder.count(where: isSettled), lastPlanOrder.count)
    }

    private func isSettled(_ ref: SceneRef) -> Bool {
        if missing.contains(ref) || (failed[ref] != nil && failed[ref] == wanted[ref]) { return true }
        guard let entry = entries[ref], let size = planned[ref] else { return false }
        return entry.digest == wanted[ref] && entry.width >= size.width && entry.height >= size.height
    }

    /// The memory the cache may use for textures.
    /// - Ensures: a quarter of `device.recommendedMaxWorkingSetSize`, at most 1 GiB.
    static func budget(for device: MTLDevice) -> Int {
        min(Int(device.recommendedMaxWorkingSetSize / 4), 1 << 30)
    }
}
