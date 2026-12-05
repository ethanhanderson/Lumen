import Foundation
import LumenEngine

// lumenctl — headless engine tool: live timing, SDF files, the catalog, and library listings (engine `REPO_MAP.md`, CLI).
// Stills and video are in the export package: `lumenexport` in ../LumenExport.
// Progress and results are JSON lines on stdout. Exit codes: 0 ok, 1 scene/options,
// 2 render, 3 encode, 4 asset.

let usage = """
usage:
  lumenctl live    --scene <file> [--assets <folder> --width N --height N --frames N --start S]   (real-time timing, non-blocking media)
  lumenctl sdf     --in <file.svg|file.pdf> --out <file.bin> [--size 512 --fit viewBox|content|square]
  lumenctl sdf     --in <file.bin> --to-svg <file.svg>
  lumenctl catalog
  lumenctl scenes  <library folder>
  lumenctl bench   <library folder> [--frames N --only <scene id> --dump <folder>]   (load and frame times, pixel hashes)
  lumenctl bench-diff <dump folder a> <dump folder b>
  A scene is a schema v1 scene file (.lumen.json). --assets is that scene's own asset folder
  ({Fonts,Shapes,Photos}); names such as 46.svg are found there. Without --assets, a scene file inside a
  library folder uses <library>/<assets>/<scene id>/ from the nearest library.json above it.
"""

func emit(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
}

func fail(_ message: String, code: Int32) -> Never {
    emit(["event": "error", "message": message])
    exit(code)
}

struct Arguments {
    var command: String
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ raw: [String]) {
        command = raw.dropFirst().first ?? ""
        var index = 2
        while index < raw.count {
            let token = raw[index]
            if token.hasPrefix("--"), index + 1 < raw.count, !raw[index + 1].hasPrefix("--") {
                values[String(token.dropFirst(2))] = raw[index + 1]
                index += 2
            } else {
                flags.insert(String(token.dropFirst(2)))
                index += 1
            }
        }
    }

    func string(_ key: String) -> String? { values[key] }
    func url(_ key: String) -> URL? { values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }

    func int(_ key: String) -> Int? {
        guard let text = values[key] else { return nil }
        guard let value = Int(text) else { fail("--\(key) expects an integer, got \(text)", code: 1) }
        return value
    }

    func double(_ key: String) -> Double? {
        guard let text = values[key] else { return nil }
        guard let value = Double(text) else { fail("--\(key) expects a number, got \(text)", code: 1) }
        return value
    }

    func choice<T: RawRepresentable>(_ key: String, _ type: T.Type) -> T? where T.RawValue == String {
        guard let text = values[key] else { return nil }
        guard let value = T(rawValue: text) else { fail("--\(key) does not accept \(text)", code: 1) }
        return value
    }
}

/// The scene of a `--scene` argument: its document and asset folder (`--assets`, else the library's folder for it).
func sceneFile(_ args: Arguments, command: String) -> (document: SceneDocument, assets: URL?) {
    guard let path = args.string("scene") else { fail("\(command) needs --scene <file>", code: 1) }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    let document: SceneDocument
    do {
        document = try SceneDocument.decode(json: Data(contentsOf: url))
    } catch {
        fail("cannot read scene \(url.path): \(error)", code: 1)
    }
    let assets = args.url("assets") ?? LibraryFolder.assetDirectory(forSceneFile: url, sceneID: document.id ?? "")
    return (document, assets)
}

/// A minimal reader for the app's library folders (`library.json` > `category.json` > scene files). It lives
/// in the CLI only: the engine and the export module know scenes, not libraries. The app's full reader, with
/// validation, is `LibraryLoader` in `LumenComponents`.
enum LibraryFolder {
    private struct Library: Decodable { var id: String; var name: String; var categories: [String]; var assets: String? }
    private struct Category: Decodable { var id: String; var name: String; var media: String; var scenes: [String] }

    static func assetDirectory(forSceneFile url: URL, sceneID: String) -> URL? {
        guard !sceneID.isEmpty else { return nil }
        var folder = url.deletingLastPathComponent()
        while folder.path != "/" && !folder.path.isEmpty {
            if let data = try? Data(contentsOf: folder.appendingPathComponent("library.json")),
               let library = try? JSONDecoder().decode(Library.self, from: data) {
                guard let assets = library.assets else { return nil }
                let candidate = folder.appendingPathComponent(assets).appendingPathComponent(sceneID)
                return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
            }
            folder = folder.deletingLastPathComponent()
        }
        return nil
    }

    /// The scene files of the library in `folder`, in manifest order, each with its composite id.
    static func sceneFiles(_ folder: URL) -> [(id: String, url: URL)] {
        let manifest = folder.appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: manifest), let library = try? JSONDecoder().decode(Library.self, from: data) else {
            fail("no readable library.json in \(folder.path)", code: 1)
        }
        var files: [(id: String, url: URL)] = []
        for categoryPath in library.categories {
            let categoryURL = folder.appendingPathComponent(categoryPath)
            guard let data = try? Data(contentsOf: categoryURL), let category = try? JSONDecoder().decode(Category.self, from: data) else { continue }
            for scenePath in category.scenes {
                let url = categoryURL.deletingLastPathComponent().appendingPathComponent(scenePath)
                let stem = url.lastPathComponent.replacingOccurrences(of: ".lumen.json", with: "")
                files.append(("\(library.id)/\(category.id)/\(stem)", url))
            }
        }
        return files
    }

    /// One JSON line for each scene of the library in `folder`, in manifest order.
    static func list(_ folder: URL) {
        let manifest = folder.appendingPathComponent("library.json")
        guard let data = try? Data(contentsOf: manifest), let library = try? JSONDecoder().decode(Library.self, from: data) else {
            fail("no readable library.json in \(folder.path)", code: 1)
        }
        for categoryPath in library.categories {
            let categoryURL = folder.appendingPathComponent(categoryPath)
            guard let data = try? Data(contentsOf: categoryURL), let category = try? JSONDecoder().decode(Category.self, from: data) else {
                emit(["event": "error", "message": "cannot read \(categoryURL.path)"])
                continue
            }
            for scenePath in category.scenes {
                let sceneURL = categoryURL.deletingLastPathComponent().appendingPathComponent(scenePath)
                guard let document = try? SceneDocument.decode(json: Data(contentsOf: sceneURL)) else {
                    emit(["event": "error", "message": "cannot read \(sceneURL.path)"])
                    continue
                }
                let id = document.id ?? sceneURL.lastPathComponent
                let canvas = document.canvas
                emit(["id": "\(library.id)/\(category.id)/\(id)", "library": library.name, "category": category.name,
                      "name": document.displayName, "kind": document.renderKind.rawValue, "path": sceneURL.path,
                      "width": canvas?.width ?? 0, "height": canvas?.height ?? 0, "fps": canvas?.fps ?? 0,
                      "duration": canvas?.durationSeconds ?? 0])
            }
        }
    }
}

func run(_ args: Arguments) {
    switch args.command {
    case "sdf":
        guard let input = args.url("in") else { fail("sdf needs --in", code: 1) }
        do {
            if let svgOut = args.url("to-svg") {
                let field = try SDFFile.readWebBin(Data(contentsOf: input))
                let path = ContourTracer.trace(distances: field.distances, size: field.size)
                try ContourTracer.svg(from: path).write(to: svgOut, atomically: true, encoding: .utf8)
                emit(["event": "success", "kind": "trace", "output": svgOut.path])
                return
            }
            guard let out = args.url("out") else { fail("sdf needs --out or --to-svg", code: 1) }
            let source: VectorSource = input.pathExtension.lowercased() == "pdf" || input.pathExtension.lowercased() == "ai"
                ? .pdf(input, page: 1) : .svg(input)
            var options = SDFCompileOptions.webCompatible
            options.resolution = args.int("size") ?? 512
            options.fit = args.choice("fit", SDFFit.self) ?? .viewBox
            let compiler = try SDFCompiler()
            let field = try compiler.compile(source, options: options)
            let distances = try compiler.readDistances(field)
            guard options.resolution == SDFFile.webSize else {
                fail("the web .bin format is 512² only; use --size 512", code: 1)
            }
            try SDFFile.webBin(distances: distances).write(to: out, options: .atomic)
            emit(["event": "success", "kind": "sdf", "output": out.path, "segments": field.segmentCount,
                  "gpuMs": (field.gpuMilliseconds * 10).rounded() / 10])
        } catch let error as VectorError {
            fail(error.description, code: 4)
        } catch {
            fail(String(describing: error), code: 4)
        }

    case "catalog":
        for name in ShaderRenderer.listShaders() {
            let parameters = ShaderRenderer.listParameters(shader: name).map(\.name)
            emit(["name": name, "parameters": parameters])
        }

    case "live":
        // Plays a scene the way the app does (media loads in the background) and prints the
        // wall time of each frame, so first-use stalls show as spikes.
        let (document, assets) = sceneFile(args, command: "live")
        let width = args.int("width") ?? document.canvas?.width ?? 1920, height = args.int("height") ?? document.canvas?.height ?? 1080
        let fps = (document.canvas?.fps ?? 30) > 0 ? document.canvas?.fps ?? 30 : 30
        let frames = args.int("frames") ?? 150
        let start = args.double("start") ?? 0
        do {
            let renderer = try ShaderRenderer()
            renderer.waitsForMedia = false
            renderer.assetDirectory = assets
            try renderer.setScene(document)
            if ProcessInfo.processInfo.environment["SHADER_LIVE_WARM"] != nil {
                // What the app does before the first live frame: draw the moments where something new comes in.
                renderer.waitsForMedia = true
                for moment in renderer.warmupMoments {
                    renderer.setTime(moment)
                    _ = try renderer.renderOffscreen(size: RenderSize(width: width, height: height))
                }
                renderer.resetFrameReuse()
                renderer.waitsForMedia = false
            }
            renderer.setTime(start)
            var times: [Double] = []
            var parts: [String] = []
            var gpu: [Double] = []
            for index in 0..<frames {
                let begin = Date()
                renderer.advanceTime(by: 1.0 / fps)
                _ = try renderer.renderOffscreen(size: RenderSize(width: width, height: height))
                times.append(Date().timeIntervalSince(begin) * 1000)
                let ms = renderer.lastFrameMilliseconds
                if index > 0 { gpu.append(ms.gpu) }
                if (times.last ?? 0) > 20 {
                    parts.append(String(format: "#%d total %.0f compose %.1f media %.0f encode %.0f gpu %.0f", index, times.last ?? 0, renderer.lastComposeMs, ms.media, ms.encode, ms.gpu))
                }
                Thread.sleep(forTimeInterval: max(0, 1.0 / fps - (Date().timeIntervalSince(begin))))
            }
            let slow = times.enumerated().filter { $0.element > 20 }.map { "#\($0.offset):\(Int($0.element))ms" }
            emit(["event": "live", "frames": frames, "firstFrameMs": Int(times.first ?? 0),
                  "medianMs": Int(times.sorted()[times.count / 2]), "maxMs": Int(times.max() ?? 0), "framesOver20ms": slow, "slowFrameParts": Array(parts.prefix(12)), "gpuSeries": gpu.map { Double(Int($0 * 10)) / 10 },
                  "gpuMedianMs": Double(Int((gpu.sorted()[gpu.count / 2]) * 10)) / 10, "gpuP95Ms": Double(Int((gpu.sorted()[gpu.count * 95 / 100]) * 10)) / 10, "gpuMaxMs": Double(Int((gpu.max() ?? 0) * 10)) / 10])
        } catch {
            fail("live failed: \(error)", code: 2)
        }

    case "scenes":
        // `lumenctl scenes <library folder>`: the scenes of one app library, read from its manifests.
        guard let folder = CommandLine.arguments.dropFirst(2).first(where: { !$0.hasPrefix("--") }) else {
            fail("scenes needs a library folder, for example ../LumenApp/Libraries/ncbf/ncbf-live", code: 1)
        }
        LibraryFolder.list(URL(fileURLWithPath: (folder as NSString).expandingTildeInPath))

    default:
        FileHandle.standardError.write(Data(usage.utf8))
        exit(args.command.isEmpty || args.command == "help" ? 0 : 1)
    }
}

let arguments = Arguments(CommandLine.arguments)
if !Bench.handles(arguments) {
    run(arguments)
}
