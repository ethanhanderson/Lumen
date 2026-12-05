import Foundation
import LumenComponents
import LumenEngine
import Metal
import Synchronization

/// One scene to load at one canvas size. It names files, not library objects, so a launch can build it
/// from the stored view before the libraries are read and before any view exists.
struct WarmupRequest: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        /// A library scene: its id, its scene JSON (`LibraryScene.encoded`), and its asset folder.
        case library(sceneID: String, json: Data, assetDirectory: URL?)
        /// An open document as scene JSON, with the folder its bare file names resolve in.
        case document(json: Data, assetDirectory: URL?)
    }

    /// The canvas scene key (`library:<id>` or `file:<generation>:<document id>`).
    var key: String
    var source: Source
    /// Parameter edits to apply after the load. A renderer is reused only for the same edit ids.
    var edits: [LiveParameterEdit]
    /// Canvas size in pixels. The warm frames are drawn at this size.
    var size: LumenEngine.RenderSize

    /// A load is shared by requests with the same scene and the same edits. The size is not part of it.
    fileprivate var loadID: String {
        key + "#" + edits.map { String($0.id) }.joined(separator: ",")
    }
}

extension WarmupRequest {
    /// The warm-up of the focused scene of a launch: the scene `sceneID` of page `page` (`<library>/<category>`), with the key that
    /// the canvas uses for a library scene (`library:<library>/<category>/<scene>`).
    static func focusedScene(page: String, sceneID: String, json: Data, assetDirectory: URL?, width: Int, height: Int) -> WarmupRequest {
        let composite = "\(page)/\(sceneID)"
        return WarmupRequest(
            key: "library:\(composite)",
            source: .library(sceneID: composite, json: json, assetDirectory: assetDirectory),
            edits: [],
            size: LumenEngine.RenderSize(width: width, height: height))
    }
}

/// A renderer that moves between the load queue, the store, and one canvas render thread.
/// `ShaderRenderer` is not `Sendable`; exactly one thread uses it at a time, and never the main thread.
final class WarmRenderer: @unchecked Sendable { // I-APP-RUN-1
    let renderer: ShaderRenderer
    init(_ renderer: ShaderRenderer) { self.renderer = renderer }
}

/// The result of a warm-up, handed to the canvas that claimed it.
enum WarmupOutcome: Sendable {
    /// Where a ready renderer comes from. A parked renderer keeps its clock when the generation matches.
    enum Origin: Sendable, Equatable {
        case loaded
        case parked(generation: Int)
    }

    case ready(WarmRenderer, origin: Origin, appliedEdits: Int)
    case failed(String)
}

/// Lets a canvas drop a claim it no longer wants (the view went away or another scene was selected).
struct WarmupClaim: Sendable, Equatable {
    var id: Int
}

/// Owns every renderer between "a load was asked for" and "a canvas draws it", and the renderers of the
/// last scenes that left the screen. It needs no view: `LaunchPipeline` starts the load of the launch
/// scene in `main()` (I-APP-RUN-4).
///
/// State is guarded by one `Mutex`. Loads run one at a time on a `.userInitiated` queue, the newest
/// request first, so a later click is not kept waiting by an earlier one. `deliver` closures run with the
/// `Mutex` free, so a receiver can call back into the store (to park a renderer it does not want).
final class SceneWarmup: Sendable {
    static let shared = SceneWarmup()

    /// Renderers kept with no canvas: parked ones and finished loads that nobody claimed yet.
    /// Each holds render targets at canvas size.
    static let parkedLimit = 2

    private typealias Deliver = @Sendable (WarmupOutcome) -> Void

    private struct Load {
        var request: WarmupRequest
        var device: MTLDevice
        /// Started by `start`: it runs with no claim.
        var prewarm: Bool
        var running = false
        var claims: [(id: Int, deliver: Deliver)] = []
    }

    private struct Kept {
        var key: String
        var generation: Int?
        var editIDs: [Int]
        var renderer: WarmRenderer
    }

    private struct State {
        /// Loads that wait or run, by `WarmupRequest.loadID`.
        var loads: [String: Load] = [:]
        /// Ids of loads that wait. The last one runs next.
        var waiting: [String] = []
        /// Renderers with no canvas, oldest first. `generation` nil: a finished load that nobody claimed.
        var kept: [Kept] = []
        var nextClaim = 0
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "org.ncbf.lumen.scene-warmup", qos: .userInitiated)

    private init() {}

    /// Start loading `request` off the calling thread: make the renderer, set the scene, apply the edits,
    /// and draw the warm frames (`ShaderRenderer.warmupMoments`) with `waitsForMedia` on.
    /// - Requires: `request.size.width >= 2 && request.size.height >= 2`.
    /// - Ensures: returns at once. At most one load waits or runs for a `key` and edit-id list; a second
    ///   `start` for the same pair does nothing, and neither does a `start` for a renderer that is kept.
    ///   The result stays in the
    ///   store until a `claim` takes it or `parkedLimit` evicts it.
    func start(_ request: WarmupRequest, device: MTLDevice) {
        precondition(request.size.width >= 2 && request.size.height >= 2, "a warm-up needs a canvas size")
        let id = request.loadID
        let added = state.withLock { state -> Bool in
            let editIDs = request.edits.map(\.id)
            if state.loads[id] != nil {
                // A canvas asked first. Its cancel must not stop a load that `start` wants too.
                state.loads[id]?.prewarm = true
                return false
            }
            guard !state.kept.contains(where: { $0.key == request.key && $0.editIDs == editIDs }) else { return false }
            state.loads[id] = Load(request: request, device: device, prewarm: true)
            state.waiting.append(id)
            return true
        }
        if added { queue.async { self.runNext() } }
    }

    /// Take the renderer for `request`, in this order: a kept renderer with the same key and edit ids, a
    /// load that waits or runs, or a new load.
    /// - Requires: `request.size.width >= 2 && request.size.height >= 2`.
    /// - Ensures: `deliver` runs at most once. With a kept renderer it runs on the calling thread before
    ///   `claim` returns; otherwise it runs on the load queue when the load ends. It never waits for the
    ///   main thread. A `cancel` stops a delivery that has not started; a delivery that races with `cancel`
    ///   can still arrive, so the receiver checks that it still wants the scene and parks the renderer if not.
    ///   A request whose size differs from a ready renderer's size still gets that renderer.
    func claim(
        _ request: WarmupRequest, device: MTLDevice,
        deliver: @escaping @Sendable (WarmupOutcome) -> Void
    ) -> WarmupClaim {
        precondition(request.size.width >= 2 && request.size.height >= 2, "a warm-up needs a canvas size")
        let id = request.loadID
        let editIDs = request.edits.map(\.id)
        let (claim, kept, isNew) = state.withLock { state -> (WarmupClaim, Kept?, Bool) in
            state.nextClaim += 1
            let claim = WarmupClaim(id: state.nextClaim)
            if let index = state.kept.firstIndex(where: { $0.key == request.key && $0.editIDs == editIDs }) {
                return (claim, state.kept.remove(at: index), false)
            }
            if state.loads[id] != nil {
                state.loads[id]?.claims.append((claim.id, deliver))
                // A claimed load goes ahead of the loads that wait.
                if let index = state.waiting.firstIndex(of: id) {
                    state.waiting.append(state.waiting.remove(at: index))
                }
                return (claim, nil, false)
            }
            var load = Load(request: request, device: device, prewarm: false)
            load.claims.append((claim.id, deliver))
            state.loads[id] = load
            state.waiting.append(id)
            return (claim, nil, true)
        }
        if let kept {
            let origin: WarmupOutcome.Origin = kept.generation.map { .parked(generation: $0) } ?? .loaded
            deliver(.ready(kept.renderer, origin: origin, appliedEdits: editIDs.count))
        } else if isNew {
            queue.async { self.runNext() }
        }
        return claim
    }

    /// Drop a claim. A load that already runs goes on, and its renderer is kept.
    /// - Ensures: a load that waits with no other claim, and that `start` did not ask for, does not run.
    func cancel(_ claim: WarmupClaim) {
        state.withLock { state in
            for (id, load) in state.loads {
                guard let index = load.claims.firstIndex(where: { $0.id == claim.id }) else { continue }
                state.loads[id]?.claims.remove(at: index)
                if load.claims.count == 1, !load.running, !load.prewarm {
                    state.loads[id] = nil
                    state.waiting.removeAll { $0 == id }
                }
                return
            }
        }
    }

    /// Forget the renderers that no canvas draws and that hold scene `key` (the store changed the scene: they show an old version).
    /// - Ensures: no kept renderer of `key` stays, and no load of `key` that waits with no claim stays. A load that runs
    ///   already goes on and keeps the old version (rare: an edit that lands in the same 100 ms as the load).
    func discard(key: String) {
        state.withLock { state in
            state.kept.removeAll { $0.key == key }
            for (id, load) in state.loads where load.request.key == key && !load.running && load.claims.isEmpty {
                state.loads[id] = nil
                state.waiting.removeAll { $0 == id }
            }
        }
    }

    /// Keep the renderer of a scene that left the screen, so the scene draws at once if it comes back.
    /// - Ensures: at most `parkedLimit` renderers are kept; the oldest goes first; one entry per key.
    func park(_ renderer: WarmRenderer, key: String, generation: Int, editIDs: [Int]) {
        state.withLock { state in
            Self.keep(Kept(key: key, generation: generation, editIDs: editIDs, renderer: renderer), in: &state)
        }
    }

    private static func keep(_ entry: Kept, in state: inout State) {
        state.kept.removeAll { $0.key == entry.key }
        state.kept.append(entry)
        while state.kept.count > parkedLimit {
            state.kept.removeFirst()
        }
    }

    /// Load queue. Runs the newest load that waits, then hands its result to the first claim, or keeps it.
    private func runNext() {
        let next = state.withLock { state -> (id: String, load: Load)? in
            guard let id = state.waiting.popLast(), let load = state.loads[id] else { return nil }
            state.loads[id]?.running = true
            return (id, load)
        }
        guard let next else { return }
        let outcome = Self.load(next.load.request, device: next.load.device)
        let (receiver, again) = state.withLock { state -> (Deliver?, Bool) in
            guard var load = state.loads[next.id] else { return (nil, false) }
            let receiver = load.claims.isEmpty ? nil : load.claims.removeFirst().deliver
            if receiver == nil, case .ready(let renderer, _, _) = outcome {
                Self.keep(Kept(key: load.request.key, generation: nil, editIDs: load.request.edits.map(\.id),
                               renderer: renderer), in: &state)
            }
            // Two canvases can want one scene at the same time. Each needs its own renderer: load again.
            if load.claims.isEmpty {
                state.loads[next.id] = nil
                return (receiver, false)
            }
            load.running = false
            load.prewarm = false
            state.loads[next.id] = load
            state.waiting.append(next.id)
            return (receiver, true)
        }
        receiver?(outcome)
        if again { queue.async { self.runNext() } }
    }

    /// Build a renderer for one scene: load, apply edits, then draw one frame at the canvas size. That frame
    /// compiles the pipelines, decodes the photos, and allocates the render targets, so the first live frame
    /// is a normal frame.
    private static func load(_ request: WarmupRequest, device: MTLDevice) -> WarmupOutcome {
        do {
            LaunchProfile.mark("prepare begin")
            let renderer = try EngineAdapter.makeRenderer(device: device)
            switch request.source {
            case .library(_, let json, let assetDirectory):
                try EngineAdapter.load(json: json, assetDirectory: assetDirectory, on: renderer)
            case .document(let json, let assetDirectory):
                try EngineAdapter.apply(json: json, assetDirectory: assetDirectory, to: renderer)
            }
            for edit in request.edits {
                try EngineAdapter.setParameter(edit.name, value: edit.value, nodeID: edit.nodeID, on: renderer)
            }
            renderer.waitsForMedia = true
            try warm(renderer, size: request.size, device: device)
            LaunchProfile.mark("warm frame drawn")
            // The moments where something new comes in (the middle of each photo cross fade): draw them once
            // too, so the first fade does not pay for its textures, pipelines and photos while the scene plays.
            for moment in renderer.warmupMoments.dropFirst() {
                renderer.setTime(moment)
                try warm(renderer, size: request.size, device: device)
            }
            renderer.resetFrameReuse()
            renderer.waitsForMedia = false
            renderer.setTime(0)
            return .ready(WarmRenderer(renderer), origin: .loaded, appliedEdits: request.edits.count)
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// One frame in the drawable format at the canvas size, so the pixels are what the canvas would show.
    /// The engine waits for the GPU on a texture target, so the result can be read at once.
    private static func warm(_ renderer: ShaderRenderer, size: LumenEngine.RenderSize, device: MTLDevice) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: size.width, height: size.height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard let target = device.makeTexture(descriptor: descriptor) else { return }
        target.label = "Lumen.warm"
        try renderer.render(to: .texture(target))
    }
}
