import Foundation
import simd

/// Metal constant-address-space field. `float3` is 16 bytes so the next member matches MSL.
enum FieldType: Equatable {
    case float
    case float2
    case float3
    case float4

    var alignment: Int {
        switch self {
        case .float: return 4
        case .float2: return 8
        case .float3, .float4: return 16
        }
    }

    var size: Int {
        switch self {
        case .float: return 4
        case .float2: return 8
        case .float3, .float4: return 16
        }
    }
}

struct FieldLayout: Equatable {
    var name: String
    var type: FieldType
    var offset: Int
    var size: Int
}

enum UniformValue {
    case float(Float)
    case float2(SIMD2<Float>)
    case float3(SIMD3<Float>)
    case float4(SIMD4<Float>)

    var type: FieldType {
        switch self {
        case .float: return .float
        case .float2: return .float2
        case .float3: return .float3
        case .float4: return .float4
        }
    }
}

/// Packs one uniform block with Metal constant-buffer rules.
///
/// Rules (MSL constant address space, Metal Shading Language spec table 2.3):
/// - `float` align 4, size 4
/// - `float2` align 8, size 8
/// - `float3` align 16, size 16
/// - `float4` align 16, size 16
/// - the block size rounds up to 16
///
/// This is the MSL rule, not the WGSL one. WGSL `vec3f` has align 16 but size 12, so a WGSL `f32`
/// after a `vec3f` packs at +12 (gpu/uniformStore.ts). MSL `float3` is 16 bytes, so the next member
/// starts at +16. Only the WGSL uniform rule "the block size is a multiple of 16"
/// (uniformStrictLayout.test.ts) is kept as is.
enum UniformStore {
    static func layout(_ fields: [(String, FieldType)]) -> (fields: [FieldLayout], byteSize: Int) {
        var offset = 0
        var laid: [FieldLayout] = []
        for field in fields {
            let start = align(offset, to: field.1.alignment)
            laid.append(FieldLayout(name: field.0, type: field.1, offset: start, size: field.1.size))
            offset = start + field.1.size
        }
        return (laid, align(offset, to: 16))
    }

    static func pack(_ fields: [(String, UniformValue)]) -> Data {
        let plan = layout(fields.map { ($0.0, $0.1.type) })
        var data = Data(count: plan.byteSize)
        for (field, layout) in zip(fields, plan.fields) {
            write(field.1, into: &data, at: layout.offset)
        }
        return data
    }

    /// The block every fragment shares. Offsets are part of the alignment test.
    static let shaderFields: [(String, FieldType)] = [
        ("time", .float),
        ("aspect", .float),
        ("viewport", .float2),
        ("color", .float4),
        ("p0", .float4),
        ("p1", .float4),
        ("p2", .float4),
        ("p3", .float4),
        ("frame", .float4)
    ]

    /// `AlignProbe` in Shaders.metal. Swift offsets must match the GPU probe.
    static let alignProbeFields: [(String, FieldType)] = [
        ("a", .float),
        ("b", .float2),
        ("c", .float3),
        ("d", .float4),
        ("e", .float)
    ]

    private static func align(_ value: Int, to alignment: Int) -> Int {
        (value + alignment - 1) & ~(alignment - 1)
    }

    private static func write(_ value: UniformValue, into data: inout Data, at offset: Int) {
        switch value {
        case .float(let float):
            writeFloats([float], into: &data, at: offset)
        case .float2(let vector):
            writeFloats([vector.x, vector.y], into: &data, at: offset)
        case .float3(let vector):
            writeFloats([vector.x, vector.y, vector.z], into: &data, at: offset)
        case .float4(let vector):
            writeFloats([vector.x, vector.y, vector.z, vector.w], into: &data, at: offset)
        }
    }

    private static func writeFloats(_ values: [Float], into data: inout Data, at offset: Int) {
        for (index, value) in values.enumerated() {
            var bits = value.bitPattern.littleEndian
            let start = offset + index * 4
            withUnsafeBytes(of: &bits) { raw in
                data.replaceSubrange(start..<(start + 4), with: raw)
            }
        }
    }
}

struct NodeUniforms: Equatable {
    var color = SIMD4<Float>(0, 0, 0, 0)
    var p0 = SIMD4<Float>(0, 0, 0, 0)
    var p1 = SIMD4<Float>(0, 0, 0, 0)
    var p2 = SIMD4<Float>(0, 0, 0, 0)
    var p3 = SIMD4<Float>(0, 0, 0, 0)

    /// `pixelScale`: render pixels per canvas pixel (`ShaderUniforms.frame.x`).
    func pack(time: Float, viewport: SIMD2<Float>, pixelScale: Float = 1) -> Data {
        let aspect = viewport.y > 0 ? viewport.x / viewport.y : 1
        return UniformStore.pack([
            ("time", .float(time)),
            ("aspect", .float(aspect)),
            ("viewport", .float2(viewport)),
            ("color", .float4(color)),
            ("p0", .float4(p0)),
            ("p1", .float4(p1)),
            ("p2", .float4(p2)),
            ("p3", .float4(p3)),
            ("frame", .float4(SIMD4(pixelScale, 0, 0, 0)))
        ])
    }
}
