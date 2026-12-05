import Foundation
import Metal

/// One prop from a shader `index.ts`. `defaultValue` is the library default.
public struct ShaderParameter: Codable, Sendable, Equatable {
    public var name: String
    public var defaultValue: JSONValue
    public var detail: String

    private enum CodingKeys: String, CodingKey {
        case name
        case defaultValue = "default"
        case detail
    }
}

/// A loop the app can encode. The frame after the last index is frame 0.
public struct LoopSpec: Sendable, Equatable {
    public var size: RenderSize
    public var fps: Double
    public var duration: Double

    public init(size: RenderSize, fps: Double, duration: Double) {
        self.size = size
        self.fps = fps
        self.duration = duration
    }

    /// How many frames cover `[0, duration)`. The time `duration` is frame 0 of the next pass.
    public var frameCount: Int {
        if duration <= 0 || fps <= 0 { return 1 }
        return max(1, Int((fps * duration).rounded()))
    }
}

/// One loop frame. `texture` is linear Display P3, `rgba16Float`. The app encodes it.
public struct RenderedLoopFrame {
    public var index: Int
    public var time: Double
    public var size: RenderSize
    public var texture: MTLTexture
}

enum ShaderCatalog {
    static let names: [String] = parametersByShader.keys.sorted()

    static func parameters(for name: String) -> [ShaderParameter] {
        parametersByShader[name] ?? []
    }

    private static let parametersByShader: [String: [ShaderParameter]] = {
        guard let url = Bundle.module.url(forResource: "ShaderParameters", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [ShaderParameter]].self, from: data) else {
            return [:]
        }
        return decoded
    }()
}
