import Foundation
import LumenEngine

/// `lumenctl bench <library folder>`: for each scene of a library, the time to load it and draw its first
/// frame, the time of the frames after it, and a hash of the linear pixels of two frames. Run it before
/// and after an engine change: the times show the gain and equal hashes show the picture did not change.
enum Bench {
    struct Options {
        var frames = 12
        var only: String?
        /// Folder for the raw `Float32` RGBA pixels of each hashed frame (`<scene>.<n>.f32`), to compare
        /// two runs value by value when a hash differs.
        var dump: URL?
    }

    /// Runs `bench` or `bench-diff`. Returns false for any other command.
    static func handles(_ args: Arguments) -> Bool {
        let paths = CommandLine.arguments.dropFirst(2).prefix { !$0.hasPrefix("--") }
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        switch args.command {
        case "bench":
            guard let folder = paths.first else { fail("bench needs a library folder", code: 1) }
            var options = Options()
            options.frames = args.int("frames") ?? options.frames
            options.only = args.string("only")
            options.dump = args.url("dump")
            run(folder: folder, options: options)
        case "bench-diff":
            guard paths.count == 2 else { fail("bench-diff needs two dump folders", code: 1) }
            diff(paths[0], paths[1])
        default:
            return false
        }
        return true
    }

    static func run(folder: URL, options: Options) {
        var totals = (set: 0.0, first: 0.0, steady: 0.0, gpu: 0.0, scenes: 0)
        for scene in LibraryFolder.sceneFiles(folder) where options.only == nil || scene.id.hasSuffix(options.only ?? "") {
            do {
                let row = try measure(scene, options: options)
                totals.set += row.setMs
                totals.first += row.firstMs
                totals.steady += row.steadyMs
                totals.gpu += row.gpuMs
                totals.scenes += 1
                emit(row.json)
            } catch {
                emit(["event": "error", "id": scene.id, "message": String(describing: error)])
            }
        }
        emit(["event": "bench", "scenes": totals.scenes, "setMs": round1(totals.set), "firstMs": round1(totals.first),
              "steadyMedianSumMs": round1(totals.steady), "gpuMedianSumMs": round1(totals.gpu)])
    }

    private struct Row {
        var id: String
        var setMs = 0.0, firstMs = 0.0, steadyMs = 0.0, gpuMs = 0.0, steadyMaxMs = 0.0
        var first = (compose: 0.0, media: 0.0, encode: 0.0, gpu: 0.0)
        var hashes: [String] = []
        var warnings = 0

        var json: [String: Any] {
            ["id": id, "setMs": round1(setMs), "firstMs": round1(firstMs), "firstComposeMs": round1(first.compose),
             "firstMediaMs": round1(first.media), "firstEncodeMs": round1(first.encode), "firstGpuMs": round1(first.gpu),
             "steadyMedianMs": round1(steadyMs), "steadyMaxMs": round1(steadyMaxMs), "gpuMedianMs": round1(gpuMs),
             "hashes": hashes, "warnings": warnings]
        }
    }

    private static func measure(_ scene: (id: String, url: URL), options: Options) throws -> Row {
        var row = Row(id: scene.id)
        let renderer = try ShaderRenderer()
        var begin = Date()
        let peek = try SceneDocument.decode(json: Data(contentsOf: scene.url))
        let assets = LibraryFolder.assetDirectory(forSceneFile: scene.url, sceneID: peek.id ?? "")
        begin = Date()
        let document = try renderer.setScene(contentsOf: scene.url, assetDirectory: assets)
        row.setMs = Date().timeIntervalSince(begin) * 1000
        let size = RenderSize(width: document.canvas?.width ?? 1920, height: document.canvas?.height ?? 1080)

        begin = Date()
        var texture = try renderer.renderOffscreen(size: size)
        row.firstMs = Date().timeIntervalSince(begin) * 1000
        let parts = renderer.lastFrameMilliseconds
        row.first = (renderer.lastComposeMs, parts.media, parts.encode, parts.gpu)
        row.warnings = renderer.mediaWarnings.count
        row.hashes.append(try hash(renderer.readLinearPixels(from: texture), scene: scene.id, index: 0, options: options))

        let fps = (document.canvas?.fps ?? 30) > 0 ? document.canvas?.fps ?? 30 : 30
        var times: [Double] = [], gpu: [Double] = []
        for _ in 0..<max(options.frames, 1) {
            begin = Date()
            renderer.advanceTime(by: 1 / fps)
            texture = try renderer.renderOffscreen(size: size)
            times.append(Date().timeIntervalSince(begin) * 1000)
            gpu.append(renderer.lastFrameMilliseconds.gpu)
        }
        row.steadyMs = times.sorted()[times.count / 2]
        row.steadyMaxMs = times.max() ?? 0
        row.gpuMs = gpu.sorted()[gpu.count / 2]

        // A second moment, so a change that only shows in motion is caught too.
        let duration = document.canvas?.durationSeconds ?? 0
        renderer.setTime(duration > 0 ? min(duration / 2, 3) : 3)
        texture = try renderer.renderOffscreen(size: size)
        row.hashes.append(try hash(renderer.readLinearPixels(from: texture), scene: scene.id, index: 1, options: options))
        return row
    }

    /// FNV-1a over the linear float pixels.
    private static func hash(_ readback: FrameReadback, scene: String, index: Int, options: Options) throws -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        readback.pixels.withUnsafeBytes { bytes in
            for byte in bytes {
                value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
        }
        if let dump = options.dump {
            try FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true)
            let name = scene.replacingOccurrences(of: "/", with: "_") + ".\(index).f32"
            try readback.pixels.withUnsafeBytes { Data($0) }.write(to: dump.appendingPathComponent(name))
        }
        return String(value, radix: 16)
    }

    /// `lumenctl bench-diff <folder a> <folder b>`: the largest channel difference of each dumped frame.
    static func diff(_ a: URL, _ b: URL) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: a.path)) ?? []).filter { $0.hasSuffix(".f32") }.sorted()
        for name in names {
            guard let left = try? Data(contentsOf: a.appendingPathComponent(name)),
                  let right = try? Data(contentsOf: b.appendingPathComponent(name)), left.count == right.count else {
                emit(["event": "error", "frame": name, "message": "missing or different size"])
                continue
            }
            var worst: Float = 0, differing = 0
            left.withUnsafeBytes { (x: UnsafeRawBufferPointer) in
                right.withUnsafeBytes { (y: UnsafeRawBufferPointer) in
                    let p = x.bindMemory(to: Float.self), q = y.bindMemory(to: Float.self)
                    for index in 0..<p.count where p[index] != q[index] {
                        differing += 1
                        worst = max(worst, abs(p[index] - q[index]))
                    }
                }
            }
            emit(["frame": name, "differingValues": differing, "maxDifference": Double(worst)])
        }
    }

    private static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
}
