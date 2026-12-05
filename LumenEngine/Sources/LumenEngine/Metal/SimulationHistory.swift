import Metal

/// The state textures of one feedback simulation (gpu/scaffolds/feedbackSim.ts).
struct SimulationSpec: Equatable {
    var width: Int
    var height: Int
    var levels: Int // 1 = feedback pair, 2 = wave (read t-1, write slot still holds t-2)
    var extraSlots: [String]
}

/// One frame's view of a history. `write` is a kernel target. A fragment never samples it.
struct HistoryBinding {
    var read: MTLTexture
    var write: MTLTexture
    var display: MTLTexture
    var extraRead: [String: MTLTexture]
    var extraWrite: [String: MTLTexture]
}

/// Ping-pong state that lives across frames (gpu/compute.ts createPingPongPair).
///
/// Both history levels use one texture pair. With `levels: 2` (kit/waves.ts) the kernel reads
/// t-1 from `read` and t-2 from `write`: the write slot still holds t-2 until the kernel
/// overwrites it. Extra slots (TimeTrail `prevLive`) swap in lockstep with the state pair.
/// Textures are rgba16Float, shader read + write, private. They are cleared one time, when they
/// are made, and never again.
final class SimulationHistory {
    /// Desktop sizes from the library shaders.
    static let catalog: [String: SimulationSpec] = [
        "CursorRipples": SimulationSpec(width: 128, height: 128, levels: 2, extraSlots: []),
        "DataMosh": SimulationSpec(width: 768, height: 768, levels: 1, extraSlots: []),
        "TimeTrail": SimulationSpec(width: 640, height: 640, levels: 1, extraSlots: ["prevLive"]),
        "ReactionDiffusion": SimulationSpec(width: 512, height: 512, levels: 1, extraSlots: []),
        "Surface3D": SimulationSpec(width: 256, height: 256, levels: 2, extraSlots: [])
    ]

    private struct Slot {
        var state: MTLTexture
        var extra: [String: MTLTexture]
    }

    private struct Entry {
        var spec: SimulationSpec
        var a: Slot
        var b: Slot
        var display: MTLTexture
        var flipped = false
    }

    private var entries: [String: Entry] = [:]
    /// New textures that still hold undefined memory. PassExecutor zeroes them, then calls `markCleared`.
    private(set) var pendingClears: [MTLTexture] = []

    var keys: [String] { Array(entries.keys) }

    func reset() {
        entries.removeAll()
        pendingClears.removeAll()
    }

    func markCleared() {
        pendingClears.removeAll()
    }

    func binding(key: String, spec: SimulationSpec, device: MTLDevice) throws -> HistoryBinding {
        if entries[key]?.spec != spec {
            entries[key] = try makeEntry(key: key, spec: spec, device: device)
        }
        guard let entry = entries[key] else {
            throw LumenEngineError.commandBuffer("Simulation history \(key) was not created.")
        }
        let read = entry.flipped ? entry.b : entry.a
        let write = entry.flipped ? entry.a : entry.b
        return HistoryBinding(
            read: read.state,
            write: write.state,
            display: entry.display,
            extraRead: read.extra,
            extraWrite: write.extra
        )
    }

    func swap(key: String) {
        entries[key]?.flipped.toggle()
    }

    private func makeEntry(key: String, spec: SimulationSpec, device: MTLDevice) throws -> Entry {
        func texture(_ label: String) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: max(spec.width, 1),
                height: max(spec.height, 1),
                mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let made = device.makeTexture(descriptor: descriptor) else {
                throw LumenEngineError.commandBuffer("Simulation texture \(label) was not created.")
            }
            made.label = label
            pendingClears.append(made)
            return made
        }
        func slot(_ side: String) throws -> Slot {
            var extra: [String: MTLTexture] = [:]
            for name in spec.extraSlots {
                extra[name] = try texture("\(key):\(name):\(side)")
            }
            return Slot(state: try texture("\(key):state:\(side)"), extra: extra)
        }
        return Entry(spec: spec, a: try slot("a"), b: try slot("b"), display: try texture("\(key):display"))
    }
}
