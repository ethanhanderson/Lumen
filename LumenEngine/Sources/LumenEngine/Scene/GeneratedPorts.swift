import Foundation
import simd

struct GeneratedSpec {
    var readsChild: Bool
    var floatKeys: [String]
    var floatDefaults: [Float]
    var colorKey: String
    var colorDefault: String
    var hasColor: Bool
    var color2Key: String
    var color2Default: String
    var hasColor2: Bool
    var vecKey: String
    var vecX: Float
    var vecY: Float
    var hasVec: Bool
}

enum GeneratedPorts {
    static func spec(named name: String) -> GeneratedSpec? {
        specs[name]
    }

    /// Scene shaders live in `Shaders.metal`. This map stays empty.
    static let specs: [String: GeneratedSpec] = [:]
}
