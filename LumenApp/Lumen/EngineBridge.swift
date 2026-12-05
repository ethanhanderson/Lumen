import Foundation

/// `SHADER_CANVAS_STUB=1` keeps the solid-color stub.
/// The engine draws the live canvas and file export (`AppExport`). It draws nothing for previews.
enum EngineBridge {
    static var usesStub: Bool { StubRenderer.forcesStub }
}
