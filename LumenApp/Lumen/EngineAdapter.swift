import Foundation
import Metal
import QuartzCore
import LumenComponents
import LumenEngine

/// App-facing calls into `ShaderRenderer`. The engine holds no scenes: the app passes it a scene file or
/// scene JSON, and the scene's asset folder (`ShaderRenderer.assetDirectory`).
enum EngineAdapter {
    static func makeRenderer(device: MTLDevice? = nil) throws -> ShaderRenderer {
        try ShaderRenderer(device: device)
    }

    /// Scene JSON (an open document) with the folder its bare file names resolve in.
    static func apply(json: Data, assetDirectory: URL?, to renderer: ShaderRenderer) throws {
        renderer.assetDirectory = assetDirectory
        try renderer.setScene(json: json)
    }

    /// A timeline edit: the open document's JSON changes the scene. The render size and the clock stay,
    /// so the frame at the current time shows the edit.
    static func applyTimeline(json: Data, assetDirectory: URL?, to renderer: ShaderRenderer) throws {
        try update(json: json, assetDirectory: assetDirectory, to: renderer)
    }

    /// A changed document of the scene that the renderer shows: the engine keeps the clock, the render size and every pass
    /// result that the edit did not touch (`ShaderRenderer.updateScene`), so an edit costs the passes that depend on it.
    static func update(json: Data, assetDirectory: URL?, to renderer: ShaderRenderer) throws {
        renderer.assetDirectory = assetDirectory
        try renderer.updateScene(json: json)
    }

    /// The spectrum analysis of the scene sound (nil: silence), for `AudioSpectrum` layers and audio-driven tracks.
    static func setAudioAnalysis(_ analysis: AudioAnalysis?, on renderer: ShaderRenderer) {
        renderer.setAudioAnalysis(analysis)
    }

    /// Media time of the frame the renderer draws next.
    static func setTime(_ seconds: Double, on renderer: ShaderRenderer) {
        renderer.setTime(seconds)
    }

    /// Drops the reused composition and pass results, so the next frame is built for the current drawable.
    static func resetFrameReuse(on renderer: ShaderRenderer) {
        renderer.resetFrameReuse()
    }

    /// A library scene from its JSON bytes (`LibraryScene.encoded`), with its own asset folder.
    static func load(_ scene: LibraryScene, on renderer: ShaderRenderer) throws {
        try load(json: scene.encoded, assetDirectory: scene.assetDirectory, on: renderer)
    }

    /// A scene from its JSON bytes and its asset folder. A launch has these before the libraries are read.
    /// Does what `ShaderRenderer.setScene(contentsOf:assetDirectory:)` does for a file: the asset folder first, then the
    /// scene, the render size of the canvas, and the clock at the default time of a still (else 0).
    static func load(json: Data, assetDirectory: URL?, on renderer: ShaderRenderer) throws {
        let document = try LumenEngine.SceneDocument.decode(json: json)
        renderer.assetDirectory = assetDirectory
        try renderer.setScene(document)
        if let width = document.canvas?.width, let height = document.canvas?.height, width > 0, height > 0 {
            renderer.setRenderSize(LumenEngine.RenderSize(width: width, height: height))
        }
        renderer.setTime(document.renderKind == .still ? document.defaultTime : 0)
    }

    /// Decode a library scene's photos and shape fields before its first frame at `renderSize` (the canvas
    /// size in pixels). The engine decodes a photo for the frame size, so a preload at another size is wasted.
    static func preloadSceneMedia(_ scene: LibraryScene, renderSize: LumenEngine.RenderSize) {
        guard let document = try? LumenEngine.SceneDocument.decode(json: scene.encoded) else { return }
        ShaderRenderer.preloadSceneMedia(document: document, assetDirectory: scene.assetDirectory, renderSize: renderSize)
    }

    static func renderFrame(
        _ drawable: CAMetalDrawable,
        delta: Double,
        on renderer: ShaderRenderer
    ) throws {
        try renderer.renderFrame(to: drawable, delta: delta)
    }

    static func beginLoop(
        width: Int,
        height: Int,
        fps: Double,
        duration: Double,
        on renderer: ShaderRenderer
    ) {
        renderer.beginLoop(LoopSpec(
            size: LumenEngine.RenderSize(width: width, height: height),
            fps: fps,
            duration: duration
        ))
    }

    static func nextLoopTexture(on renderer: ShaderRenderer) throws -> MTLTexture {
        try renderer.renderNextLoopFrame().texture
    }

    static func setParameter(
        _ name: String,
        value: LumenComponents.JSONValue,
        nodeID: String?,
        on renderer: ShaderRenderer
    ) throws {
        let data = try JSONEncoder().encode(value)
        let engineValue = try JSONDecoder().decode(LumenEngine.JSONValue.self, from: data)
        try renderer.setParameter(name, value: engineValue, nodeID: nodeID)
    }
}
