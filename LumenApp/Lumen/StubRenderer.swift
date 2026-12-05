import Foundation
import LumenComponents

/// Agent B hook. Do not rename this contract.
///
/// Package path: `../LumenEngine`
/// Module: `LumenEngine`
/// Type the app calls: `ShaderRenderer`
///
/// ```swift
/// final class ShaderRenderer {
///   func setScene(_ document: SceneDocument) throws
///   func setRenderSize(_ size: RenderSize)
///   func setTime(_ seconds: Double)
///   func render(to target: RenderDestination) throws
/// }
///
/// enum RenderDestination {
///   case drawable(CAMetalDrawable)
///   case texture(MTLTexture)
/// }
/// ```
///
/// `SceneDocument` and `RenderSize` live in `LumenComponents`.
/// Preview size and export size stay independent. Export renders at the job pixel size.
/// Set `SHADER_CANVAS_STUB=1` to force this stub even after `ShaderRenderer` exists.
enum StubRenderer {
    static let engineTypeName = "ShaderRenderer"

    static func displayHex(for document: SceneDocument) -> String {
        document.stubDisplayHex(reportMissingAsMagenta: reportMissingAsMagenta)
    }

    static func color(for document: SceneDocument) -> RGBA8 {
        HexColor.parse(displayHex(for: document), fallback: HexColor.fallback)
    }

    static func rgbaBytes(for document: SceneDocument, size: RenderSize) -> [UInt8] {
        let pixel = color(for: document)
        var bytes = [UInt8](repeating: 0, count: size.width * size.height * 4)
        var index = 0
        while index < bytes.count {
            bytes[index] = pixel.r
            bytes[index + 1] = pixel.g
            bytes[index + 2] = pixel.b
            bytes[index + 3] = pixel.a
            index += 4
        }
        return bytes
    }

    static var forcesStub: Bool {
        ProcessInfo.processInfo.environment["SHADER_CANVAS_STUB"] == "1"
    }

    static var reportMissingAsMagenta: Bool {
        if forcesStub { return false }
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
