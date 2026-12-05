import CoreGraphics
import Darwin
import Foundation
import LumenComponents
import LumenEdit
import LumenEngine
import LumenStore
import Metal
import QuartzCore
import Synchronization

/// One moving frame to draw again and again, with everything a worker needs: no store read, no main thread.
struct MotionTarget: Sendable {
    var ref: SceneRef
    var digest: SceneDigest
    var json: Data
    var assetDirectory: URL?
    /// The texture size in pixels: the size that the cache plans for the frame (I-APP-PAGE-3).
    var width: Int
    var height: Int
    var loopDuration: Double?
}

/// The log of the motion loop. It prints only with `LUMEN_MOTION_LOG` set (any value), to stderr.
enum MotionLog {
    static let isEnabled = ProcessInfo.processInfo.environment["LUMEN_MOTION_LOG"] != nil

    static func line(_ text: @autoclosure () -> String) {
        guard isEnabled else { return }
        FileHandle.standardError.write(Data(String(format: "[motion %.3f] %@\n", CACurrentMediaTime(), text()).utf8))
    }

    /// The memory footprint of the process in MB (`phys_footprint`, as `footprint` reports it).
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}

/// The newest picture of each moving frame. A newer picture replaces an older one that nobody took: no queue grows.
/// The texture crosses from a worker to the render thread by the `sending` parameter, as in `FrameResult`.
final class MotionFrames: Sendable {
    struct Slot {
        var texture: any MTLTexture
        var digest: SceneDigest
    }

    private let slots = Mutex<[SceneRef: Slot]>([:])

    func put(_ ref: SceneRef, digest: SceneDigest, texture: sending any MTLTexture) {
        slots.withLock { $0[ref] = Slot(texture: texture, digest: digest) }
    }

    /// The pictures that arrived since the last call. Any thread; the render thread calls it.
    func take() -> [SceneRef: Slot] {
        var taken: [SceneRef: Slot] = [:]
        slots.withLock { swap(&$0, &taken) }
        return taken
    }

    func clear() {
        slots.withLock { $0 = [:] }
    }
}

/// Draws the dynamic frames of the shown page again and again, so the page view plays their animation (I-APP-PAGE-5).
///
/// Rules:
/// - Never runs on the main thread, and no call blocks the main thread (I-APP-RUN-1). A ticker thread and a few worker threads do the work.
/// - Each moving frame keeps its own renderer while the motion runs (`update`); `stop()` drops them all (I-APP-RUN-4).
///   An edit of a frame (a new digest) calls `ShaderRenderer.updateScene`, not a new renderer.
/// - ONE clock for the page: it starts at 0 with the first `update` after a `stop`. A scene with a `loopDuration` wraps.
/// - Back-pressure: a frame gets its next job only after its last job ended (a result or an error). A slow frame never queues work.
/// - ONE rate for all frames (`FrameMotionPolicy.rate`, from the measured cost of each frame): under load all frames slow down together.
/// - A result of an older run (after `stop`) is dropped.
/// - A frame that failed at one digest gets no job until its digest changes.
final class FrameMotion: Sendable {
    /// A renderer with the compositor that makes its textures. One job uses it at a time (the back-pressure rule).
    private final class Kit {
        let renderer: ShaderRenderer
        let compositor: CanvasCompositor
        var digest: SceneDigest

        init(_ target: MotionTarget) throws {
            renderer = try ShaderRenderer()
            compositor = try CanvasCompositor()
            renderer.waitsForMedia = true
            try EngineAdapter.load(json: target.json, assetDirectory: target.assetDirectory, on: renderer)
            digest = target.digest
        }

        /// An edited scene: the engine keeps the clock and every pass that the edit did not touch.
        func update(_ target: MotionTarget) throws {
            try EngineAdapter.update(json: target.json, assetDirectory: target.assetDirectory, to: renderer)
            digest = target.digest
        }
    }

    private struct Job {
        var target: MotionTarget
        /// The scene time to draw, from the page clock.
        var time: Double
    }

    private struct State {
        var targets: [SceneRef: MotionTarget] = [:]
        var kits: [SceneRef: Kit] = [:]
        /// Frames whose job waits or runs.
        var busy: Set<SceneRef> = []
        var queue: [Job] = []
        var failed: [SceneRef: SceneDigest] = [:]
        /// Grows with each start and stop: a thread of an older run ends, and its results are dropped.
        var run = 0
        var isRunning = false
        var startedAt: CFTimeInterval = 0
        var rate = FrameMotionPolicy.rates[0]
        var workers = 1
        /// The smoothed cost of one render of each frame, in ms (a render that loaded or updated a scene does not count).
        var costs: [SceneRef: Double] = [:]
        /// Pictures made since the last log line.
        var made: [SceneRef: Int] = [:]
        var jobs: DispatchSemaphore?
    }

    /// Render time that one worker may spend in one second (the rest is for the GPU, the compositor and the rest of the app).
    private static let budgetMsPerWorker = 700.0

    /// The pictures for the render thread.
    let frames = MotionFrames()
    private let state = Mutex(State())
    private let wake: @Sendable () -> Void

    /// - Parameter wake: runs on a worker thread after a picture arrived; it wakes the render thread.
    init(wake: @escaping @Sendable () -> Void) {
        self.wake = wake
    }

    var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    /// Starts the motion if it is idle, and sets the frames to draw. A frame that is not in `targets` loses its renderer.
    /// - Ensures: returns at once; the changes of a target (digest, size) reach the next job of that frame.
    func update(_ targets: [MotionTarget]) {
        guard !targets.isEmpty else {
            stop("no moving frame")
            return
        }
        let started = state.withLock { state -> (run: Int, workers: Int, jobs: DispatchSemaphore)? in
            let wanted = Dictionary(targets.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
            state.targets = wanted
            state.kits = state.kits.filter { wanted[$0.key] != nil }
            state.failed = state.failed.filter { wanted[$0.key]?.digest == $0.value }
            guard !state.isRunning else { return nil }
            let jobs = DispatchSemaphore(value: 0)
            state.isRunning = true
            state.run += 1
            state.startedAt = CACurrentMediaTime()
            state.rate = FrameMotionPolicy.rates[0]
            state.workers = max(1, min(FrameRenderPool.defaultWorkers, targets.count))
            state.jobs = jobs
            return (state.run, state.workers, jobs)
        }
        guard let started else { return }
        MotionLog.line("start frames=\(targets.count) workers=\(started.workers)")
        for _ in 0..<started.workers {
            spawn("org.ncbf.lumen.motion-worker", stack: 32 * 1024 * 1024) { [self] in work(run: started.run, jobs: started.jobs) }
        }
        spawn("org.ncbf.lumen.motion-ticker", stack: 1024 * 1024) { [self] in tick(run: started.run) }
    }

    /// Stops the motion and releases every renderer. `reason` goes to the log.
    func stop(_ reason: String) {
        let ended = state.withLock { state -> (workers: Int, jobs: DispatchSemaphore?)? in
            guard state.isRunning else { return nil }
            let ended = (state.workers, state.jobs)
            state.isRunning = false
            state.run += 1
            state.targets = [:]
            state.kits = [:]
            state.busy = []
            state.queue = []
            state.failed = [:]
            state.costs = [:]
            state.made = [:]
            state.jobs = nil
            return ended
        }
        guard let ended else { return }
        frames.clear()
        // Wake every worker so it sees the new run and ends.
        for _ in 0..<ended.workers { ended.jobs?.signal() }
        MotionLog.line("stop (\(reason)) footprint=\(MotionLog.footprintMB())MB")
    }

    // MARK: Threads

    private func spawn(_ name: String, stack: Int, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.qualityOfService = .userInitiated
        // The scene walk recurses deeply: a worker needs the big stack that the frame pool workers have.
        thread.stackSize = stack
        thread.start()
    }

    /// The ticker: at the page rate it gives each idle frame a job. It ends when the run ends.
    private func tick(run: Int) {
        var next = CACurrentMediaTime()
        var lastReport = next
        while let interval = scheduleRound(run: run) {
            let now = CACurrentMediaTime()
            next = max(next + interval, now)
            if next > now { Thread.sleep(forTimeInterval: next - now) }
            if CACurrentMediaTime() - lastReport >= 1 {
                report(run: run, seconds: CACurrentMediaTime() - lastReport)
                lastReport = CACurrentMediaTime()
            }
        }
    }

    /// One round of jobs. Returns the seconds to the next round, or nil when the run ended.
    private func scheduleRound(run: Int) -> Double? {
        state.withLock { state in
            guard state.isRunning, state.run == run else { return nil }
            let elapsed = CACurrentMediaTime() - state.startedAt
            for target in state.targets.values where !state.busy.contains(target.ref) && state.failed[target.ref] != target.digest {
                var time = elapsed
                if let loop = target.loopDuration, loop > 0 { time = elapsed.truncatingRemainder(dividingBy: loop) }
                state.busy.insert(target.ref)
                state.queue.append(Job(target: target, time: time))
                state.jobs?.signal()
            }
            return 1 / Double(state.rate)
        }
    }

    /// Once a second: picks the one rate from the measured costs, and logs the rate that the frames reached.
    private func report(run: Int, seconds: Double) {
        let line = state.withLock { state -> String? in
            guard state.isRunning, state.run == run else { return nil }
            let measured = state.targets.keys.map { FrameMotionPolicy.Frame(id: $0.scene, lastRenderMs: state.costs[$0]) }
            state.rate = FrameMotionPolicy.rate(for: measured, workers: state.workers, budgetMsPerWorker: Self.budgetMsPerWorker)
            guard MotionLog.isEnabled else {
                state.made = [:]
                return nil
            }
            let each = state.targets.keys.sorted { $0.scene < $1.scene }.map { ref in
                String(format: "%@ %.1f fps %.1f ms", ref.scene, Double(state.made[ref] ?? 0) / seconds, state.costs[ref] ?? 0)
            }
            state.made = [:]
            return "rate=\(state.rate) workers=\(state.workers) [\(each.joined(separator: " | "))]"
        }
        if let line { MotionLog.line("\(line) footprint=\(MotionLog.footprintMB())MB") }
    }

    // MARK: Workers

    private func work(run: Int, jobs: DispatchSemaphore) {
        while true {
            jobs.wait()
            switch nextJob(run: run) {
            case .ended: return
            case .none: continue
            case .job(let job): process(job, run: run)
            }
        }
    }

    private enum Next {
        case job(Job)
        case none
        case ended
    }

    private func nextJob(run: Int) -> Next {
        state.withLock { state in
            guard state.isRunning, state.run == run else { return .ended }
            return state.queue.isEmpty ? .none : .job(state.queue.removeFirst())
        }
    }

    /// One job: the kit of the frame (made, or updated for an edit), one picture, the bookkeeping, the hand-over.
    private func process(_ job: Job, run: Int) {
        let begin = CACurrentMediaTime()
        var kit = state.withLock { $0.run == run ? $0.kits[job.target.ref] : nil }
        let warm = kit?.digest != job.target.digest
        var picture: (any MTLTexture)?
        do {
            let current = try Self.ready(kit, for: job.target)
            kit = current
            picture = try Self.draw(job, with: current)
        } catch {
            NSLog("Lumen: the moving frame %@ did not render: %@", "\(job.target.ref)", String(describing: error))
            kit = nil
        }
        let milliseconds = (CACurrentMediaTime() - begin) * 1000
        let delivers = finish(job, run: run, kit: kit, succeeded: picture != nil, warm: warm, milliseconds: milliseconds)
        if delivers, let picture {
            frames.put(job.target.ref, digest: job.target.digest, texture: picture)
            wake()
        }
    }

    /// The bookkeeping of one job, under the lock. Returns true when the picture is still wanted.
    private func finish(_ job: Job, run: Int, kit: Kit?, succeeded: Bool, warm: Bool, milliseconds: Double) -> Bool {
        state.withLock { state in
            guard state.isRunning, state.run == run else { return false }
            let ref = job.target.ref
            state.busy.remove(ref)
            guard succeeded, let kit else {
                state.kits[ref] = nil
                state.failed[ref] = job.target.digest
                return false
            }
            guard state.targets[ref] != nil else { return false }
            state.kits[ref] = kit
            state.made[ref, default: 0] += 1
            if !warm { state.costs[ref] = state.costs[ref].map { $0 * 0.7 + milliseconds * 0.3 } ?? milliseconds }
            return true
        }
    }

    /// The kit for a target: the kept one, updated when the scene was edited; else a new one.
    private static func ready(_ kit: Kit?, for target: MotionTarget) throws -> Kit {
        guard let kit else { return try Kit(target) }
        guard kit.digest != target.digest else { return kit }
        do {
            try kit.update(target)
            return kit
        } catch {
            return try Kit(target)
        }
    }

    /// One frame into one texture: the page clock, one frame, the mip chain. The renderer keeps its passes for the next frame.
    private static func draw(_ job: Job, with kit: Kit) throws -> any MTLTexture {
        kit.renderer.setTime(job.time)
        let texture = try kit.compositor.makeFrameTexture(width: job.target.width, height: job.target.height, mipmapped: job.target.width > 1 || job.target.height > 1)
        try kit.renderer.render(to: .texture(texture))
        try kit.compositor.generateMipmaps(for: texture)
        return texture
    }
}
