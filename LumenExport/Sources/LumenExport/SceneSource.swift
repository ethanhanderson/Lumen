import Foundation
import LumenEngine

/// Where a scene comes from: a scene file and the scene's own asset folder (`{Fonts,Shapes,Photos}`).
/// The engine holds no scenes; scene files live in the app's libraries (`Lumen/Libraries`).
public enum SceneSource: Sendable, Equatable {
    /// A schema v1 scene file. `assetDirectory` resolves its bare file names (`ShaderRenderer.assetDirectory`).
    case file(URL, assetDirectory: URL? = nil)
    /// Schema v1 scene JSON, for example a document the app has open and has not saved.
    case json(Data, assetDirectory: URL? = nil)

    /// A scene file path. `assets` is the scene's asset folder, if it has one.
    public init(_ text: String, assets: String? = nil) {
        let expand = { (path: String) in URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        self = .file(expand(text), assetDirectory: assets.map(expand))
    }

    /// The scene document, for analysis without a renderer.
    public func document() throws -> SceneDocument { try load().document }

    /// The scene's own export defaults.
    /// - Ensures: `width`, `height`, `fps` come from `canvas` (1920, 1080, 30 when absent); `kind` and `name` follow
    ///   `SceneDocument.renderKind` and `displayName`; `background` is the canvas hex in linear Display P3.
    /// - Throws: `ExportError.scene` if the scene does not decode.
    public func defaults() throws -> SceneDefaults { try load().defaults }

    /// The decoded scene with its design size and frame rate.
    func load() throws -> LoadedScene {
        let data: Data
        let assets: URL?
        let label: String
        switch self {
        case .file(let url, let folder):
            label = url.lastPathComponent
            assets = folder
            do { data = try Data(contentsOf: url) } catch { throw ExportError.scene("cannot read \(label): \(error)") }
        case .json(let json, let folder):
            label = "the scene JSON"
            assets = folder
            data = json
        }
        do {
            let document = try SceneDocument.decode(json: data)
            let canvas = document.canvas
            return LoadedScene(document: document, width: canvas?.width ?? 1920, height: canvas?.height ?? 1080,
                               fps: canvas?.fps ?? 30, background: canvas?.background, assetDirectory: assets)
        } catch {
            throw ExportError.scene("cannot read \(label): \(error)")
        }
    }
}

struct LoadedScene: Sendable {
    var document: SceneDocument
    var width: Int
    var height: Int
    var fps: Double
    var background: String?
    var assetDirectory: URL?

    /// Opaque background for exports without alpha, in the engine's working space (linear Display P3).
    var backgroundColor: SIMD4<Float> { SceneDefaults.background(background) }

    var defaults: SceneDefaults { SceneDefaults(document: document) }

    /// The scene asks for the ACES tone map (`canvas.toneMapping`).
    var acesToneMap: Bool { document.canvas?.toneMapping?.lowercased() == "aces" }
}
