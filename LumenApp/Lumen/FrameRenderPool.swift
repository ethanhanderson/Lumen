import CoreGraphics
import Foundation
import LumenComponents
import LumenEdit
import LumenEngine
import LumenStore
import Metal
import Synchronization

/// One scene to draw into one frame texture.
struct FrameJob: Sendable {
    var ref: SceneRef
    /// The scene digest this picture is valid for. It comes back in the result.
    var digest: SceneDigest
    /// The scene JSON (`SceneCanonical.data`), read before the job is made: a worker reads no store.
    var json: Data
    var assetDirectory: URL?
    /// The texture size in pixels (`FrameCachePolicy.Plan.sizes`).
    var width: Int
    var height: Int
    /// The scene time to draw. nil: the default time of the scene (`meta.defaultTime`), for a still and for a timed, live or video scene.
    var time: Double?
    /// The cache generation that asked for this job (`FrameCache.removeAll` grows it). A result of an older generation is dropped,
    /// also when a worker delivers it after `cancelAll`.
    var generation = 0
}

/// The end of one job.
///
/// It is not `Sendable`: `MTLTexture` is not `Sendable` in this SDK, and the engine adds no escape hatch for it (I-REN-6).
/// The texture crosses from a worker to the canvas render thread by the `sending` parameter of `deliver`: the worker makes
/// the texture, passes it, and uses it no more. The type needs no unsafe Sendable marker. A scratch file with `-swift-version 6`
/// type-checked this shape (worker closure, `sending` result, texture from a non-`Sendable` maker).
enum FrameResult {
    /// The texture is `bgra8Unorm_srgb` at `job.width x job.height`, with its mip chain filled when it has one.
    /// `isProvisional` is true when the renderer had media warnings or had not all media for the frame (`lastFrameReady` false):
    /// the picture may lack a photo, so the cache asks again later.
    case rendered(FrameJob, any MTLTexture, isProvisional: Bool)
    case failed(FrameJob, String)
}

/// A small pool of renderers that draw the frames of a page one after another into textures (I-APP-PAGE-3).
///
/// Rules:
/// - Never runs on the main thread, and no call of this type blocks the main thread (I-APP-RUN-1). Workers are
///   background threads; `submit`, `cancelAll` and `releaseRenderers` only touch the `Mutex` and return at once.
/// - Uses the shared `MetalContext` device. Each worker makes its own `CanvasCompositor` for `makeFrameTexture` and
///   `generateMipmaps`; a worker never shares a renderer or a compositor with another thread.
/// - Renders with `waitsForMedia = true` into a texture from `CanvasCompositor.makeFrameTexture` (mipmapped), then calls
///   `generateMipmaps`.
/// - A renderer is reused for the next job on the same worker with `setScene`. The pool keeps no renderer between
///   fills: `releaseRenderers()` drops them (I-APP-RUN-4). One kept renderer costs 280 to 440 MB.
/// - `deliver` runs on a worker thread, with the `Mutex` free. It never waits for the main thread.
final class FrameRenderPool: Sendable {
    /// A renderer with the compositor that makes its textures. One worker uses it at a time.
    private final class Kit {
        let renderer: ShaderRenderer
        let compositor: CanvasCompositor

        init() throws {
            renderer = try ShaderRenderer()
            compositor = try CanvasCompositor()
            renderer.waitsForMedia = true
        }
    }

    private struct Pending {
        var job: FrameJob
        var ticket: Int
        var deliver: @Sendable (sending FrameResult) -> Void
    }

    private struct State {
        /// Jobs that wait, in the order to render them.
        var pending: [Pending] = []
        /// Refs whose job runs now, with the ticket of that job.
        var running: [SceneRef: Int] = [:]
        /// The newest ticket of each ref. A result with an older ticket is dropped.
        var latest: [SceneRef: Int] = [:]
        /// Results with a ticket at or below this are dropped (`cancelAll`).
        var cancelledThrough = 0
        var nextTicket = 0
        /// Threads that run now.
        var activeWorkers = 0
        /// Kits of workers that ended and keep their renderer for the next fill.
        var spare: [Kit] = []
        /// Grows with `releaseRenderers()`: a worker that ends later drops its kit if this changed since it took it.
        var epoch = 0
    }

    /// The number of renderers that run at the same time.
    let workers: Int
    private let state = Mutex(State())

    /// - Requires: `workers` is in `1...8`.
    init(workers: Int) {
        precondition((1...8).contains(workers), "a pool needs 1 to 8 workers")
        self.workers = workers
    }

    /// The pool size of the app: half the cores, at most 4 (a kept renderer costs 280 to 440 MB).
    static var defaultWorkers: Int {
        min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
    }

    /// Queues `jobs` and returns at once.
    /// - Ensures: the jobs render in the given order on `workers` renderers.
    /// - Ensures: a job for a `ref` that has an older job (waiting or running) replaces it: the older result is never delivered.
    /// - Ensures: `deliver` runs one time for each job that was not replaced or cancelled, on a worker thread. It gets
    ///   `.failed` when the scene does not load or the device cannot make the texture; the pool goes on with the next job.
    func submit(_ jobs: [FrameJob], deliver: @escaping @Sendable (sending FrameResult) -> Void) {
        guard !jobs.isEmpty else { return }
        MotionLog.line("pool submit \(jobs.count) jobs")
        let starts = state.withLock { state -> Int in
            for job in jobs {
                state.nextTicket += 1
                state.latest[job.ref] = state.nextTicket
                state.pending.removeAll { $0.job.ref == job.ref }
                state.pending.append(Pending(job: job, ticket: state.nextTicket, deliver: deliver))
            }
            let wanted = min(workers, state.pending.count + state.running.count) - state.activeWorkers
            state.activeWorkers += max(wanted, 0)
            return max(wanted, 0)
        }
        for _ in 0..<starts { startWorker() }
    }

    /// Drops every waiting job and every result that is not delivered yet.
    /// - Ensures: after it returns, `deliver` does not run for a job that was submitted before. A running job ends, unseen.
    func cancelAll() {
        state.withLock { state in
            state.pending = []
            state.cancelledThrough = state.nextTicket
        }
    }

    /// Drops the renderers of all workers.
    /// - Ensures: the owner calls it when the queue has been empty for 2 s. A job that is submitted later makes new renderers.
    func releaseRenderers() {
        state.withLock { state in
            state.epoch += 1
            state.spare = []
        }
    }

    /// True while a job waits or runs.
    var isBusy: Bool {
        state.withLock { !$0.pending.isEmpty || !$0.running.isEmpty }
    }

    /// Builds what the first draw of a canvas needs (its render thread and the compositor pipeline), so a launch pays for it while the
    /// window is made. Draws one quad into a small texture. Call off the main thread.
    static func warmCompositor(device: MTLDevice) {
        _ = CanvasRenderThread.shared
        guard let compositor = try? CanvasCompositor(device: device),
              let target = try? compositor.makeFrameTexture(width: 16, height: 16, mipmapped: false) else { return }
        try? compositor.draw([CompositeQuad(texture: nil, rect: CGRect(x: 0, y: 0, width: 8, height: 8))], background: SIMD4(0, 0, 0, 1), to: .texture(target))
    }

    // MARK: Workers

    private func startWorker() {
        // The scene walk recurses deeply: a worker needs the big stack that the canvas render thread has.
        let thread = Thread { [self] in work() }
        thread.name = "org.ncbf.lumen.frame-worker"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 32 * 1024 * 1024
        thread.start()
    }

    private func work() {
        let (taken, epoch) = state.withLock { state -> (Kit?, Int) in (state.spare.popLast(), state.epoch) }
        var kit = taken
        while let next = nextJob() {
            let result = render(next.job, kit: &kit)
            let delivers = state.withLock { state -> Bool in
                state.running[next.job.ref] = nil
                return state.latest[next.job.ref] == next.ticket && next.ticket > state.cancelledThrough
            }
            if delivers { next.deliver(result) }
        }
        // `nextJob` returned nil and counted this worker out in one step.
        guard let kit else { return }
        state.withLock { state in
            if state.epoch == epoch, state.spare.count < workers { state.spare.append(kit) }
        }
    }

    /// The next waiting job, or nil when none waits; in that case the worker is no longer counted.
    private func nextJob() -> Pending? {
        state.withLock { state -> Pending? in
            guard !state.pending.isEmpty else {
                state.activeWorkers -= 1
                return nil
            }
            let next = state.pending.removeFirst()
            state.running[next.job.ref] = next.ticket
            return next
        }
    }

    private func render(_ job: FrameJob, kit: inout Kit?) -> FrameResult {
        do {
            let current = try kit ?? Kit()
            kit = current
            let texture = try Self.draw(job, with: current)
            let isProvisional = !current.renderer.mediaWarnings.isEmpty || !current.renderer.lastFrameReady
            // The picture is in its own texture: the renderer frees its pass textures and step cache now (I-APP-RUN-4).
            current.renderer.releaseIdle()
            return .rendered(job, texture, isProvisional: isProvisional)
        } catch {
            // A renderer that failed may hold a half-loaded scene: the next job starts with a new one.
            kit = nil
            return .failed(job, String(describing: error))
        }
    }

    /// One scene into one texture: the scene, the clock, one frame, the mip chain.
    private static func draw(_ job: FrameJob, with kit: Kit) throws -> any MTLTexture {
        let document = try LumenEngine.SceneDocument.decode(json: job.json)
        kit.renderer.assetDirectory = job.assetDirectory
        try kit.renderer.setScene(document)
        kit.renderer.setTime(job.time ?? document.defaultTime)
        let texture = try kit.compositor.makeFrameTexture(width: job.width, height: job.height, mipmapped: job.width > 1 || job.height > 1)
        try kit.renderer.render(to: .texture(texture))
        try kit.compositor.generateMipmaps(for: texture)
        return texture
    }
}
