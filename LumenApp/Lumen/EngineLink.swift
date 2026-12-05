import Foundation
import LumenEngine

/// The app links the local package product `LumenEngine`.
/// Scene JSON is passed with `ShaderRenderer.setScene(json:)`.
/// The package `SceneDocument` and `LumenComponents.SceneDocument` are different types.
enum EngineLinkProbe {
    static let isLinked = true
    static let workingSpace = ColorWorkingSpace.linearDisplayP3
}
