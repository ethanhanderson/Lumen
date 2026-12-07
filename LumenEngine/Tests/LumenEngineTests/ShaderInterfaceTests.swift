import Foundation
import Metal
import Testing
@testable import LumenEngine

/// The Swift side and the Metal side of each shader interface agree. Metal reflection gives the GPU truth.
@Suite("Shader interface (Swift ↔ Metal)")
struct ShaderInterfaceTests {
    /// Every shader name that Swift code names as a string literal, found in `Sources/LumenEngine`.
    static func entryNamesInSwift() throws -> Set<String> {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LumenEngine")
        // A literal with a shader prefix, or any literal passed where a function name is required.
        let pattern = try Regex(#"(?:"((?:fragment_|kernel|vertex)[A-Za-z0-9_]+)"|(?:makeFunction\(name:|requiring:|compute\(name:|function:) *"([A-Za-z0-9_]+)")"#)
        var names: Set<String> = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in text.matches(of: pattern) {
                if let name = match.output[1].substring ?? match.output[2].substring { names.insert(String(name)) }
            }
        }
        return names
    }

    @Test("I-SHADER-1: every entry name in Swift exists in default.metallib")
    func swiftEntryNamesExist() throws {
        let context = try MetalContext()
        let library = Set(context.library.functionNames)
        let named = try Self.entryNamesInSwift()
        #expect(!named.isEmpty)
        #expect(named.subtracting(library).sorted() == [])
    }

    /// The reflected fragment bindings of every fragment function, built the same way as `PipelineCache`.
    static func fragmentBindings(_ context: MetalContext) throws -> [(entry: String, bindings: [any MTLBinding])] {
        let vertex = try #require(context.library.makeFunction(name: "vertexFullscreen"))
        return try context.library.functionNames.filter { $0.hasPrefix("fragment_") }.sorted().map { entry in
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            // A function that declares a function constant (Glass: `kGlassVectorShape`, I-VEC-LIVE) builds only when specialized;
            // the value is ignored by every other entry. This is the sampled-field variant, as `PipelineCache` builds it.
            let constants = MTLFunctionConstantValues()
            var vectorShape = false
            constants.setConstantValue(&vectorShape, type: .bool, index: 0)
            descriptor.fragmentFunction = try context.library.makeFunction(name: entry, constantValues: constants)
            descriptor.colorAttachments[0].pixelFormat = context.rttPixelFormat
            var reflection: MTLRenderPipelineReflection?
            _ = try context.device.makeRenderPipelineState(
                descriptor: descriptor, options: [.bindingInfo, .bufferTypeInfo], reflection: &reflection)
            return (entry, reflection?.fragmentBindings ?? [])
        }
    }

    @Test("I-SHADER-2: [[buffer(0)]] of every fragment is ShaderUniforms with the Swift layout")
    func uniformBlockMatchesSwift() throws {
        let context = try MetalContext()
        let swift = UniformStore.layout(UniformStore.shaderFields)
        for (entry, bindings) in try Self.fragmentBindings(context) {
            guard let block = bindings.compactMap({ $0 as? any MTLBufferBinding }).first(where: { $0.index == BindSlot.uniforms.index })
            else { continue }
            #expect(block.bufferDataSize == swift.byteSize, "\(entry)")
            let members = block.bufferStructType?.members ?? []
            #expect(members.map(\.name) == swift.fields.map(\.name), "\(entry)")
            #expect(members.map(\.offset) == swift.fields.map(\.offset), "\(entry)")
            #expect(members.map(\.dataType) == swift.fields.map(\.type.metalDataType), "\(entry)")
        }
    }

    @Test("I-SHADER-3: [[buffer(1)]] of every fragment is a run of float4, as FragmentResources.extended packs it")
    func extendedBlockIsFloat4Run() throws {
        let context = try MetalContext()
        for (entry, bindings) in try Self.fragmentBindings(context) {
            guard let block = bindings.compactMap({ $0 as? any MTLBufferBinding })
                .first(where: { $0.index == BindSlot.extendedUniforms.index }) else { continue }
            let members = block.bufferStructType?.members ?? []
            #expect(block.bufferDataSize % 16 == 0, "\(entry)")
            if members.isEmpty {
                // A bare `constant float4&` block.
                #expect(block.bufferDataType == .float4, "\(entry)")
            }
            // Each member is a float4, or an array of float4 with a 16-byte stride, in order with no gap.
            var next = 0
            for member in members {
                #expect(member.offset == next, "\(entry).\(member.name)")
                if member.dataType == .array, let array = member.arrayType() {
                    #expect(array.elementType == .float4 && array.stride == 16, "\(entry).\(member.name)")
                    next += array.arrayLength * 16
                } else {
                    #expect(member.dataType == .float4, "\(entry).\(member.name)")
                    next += 16
                }
            }
            if !members.isEmpty { #expect(next == block.bufferDataSize, "\(entry)") }
        }
    }
}

extension ShaderInterfaceTests {
    @Test("I-SHADER-4: OutputParams in Output.metal has the layout of OutputTransform.Params")
    func outputParamsMatchSwift() throws {
        let context = try MetalContext()
        let function = try #require(context.library.makeFunction(name: "output_transform"))
        var reflection: MTLComputePipelineReflection?
        _ = try context.device.makeComputePipelineState(
            function: function, options: [.bindingInfo, .bufferTypeInfo], reflection: &reflection)
        let block = try #require(reflection?.bindings.compactMap { $0 as? any MTLBufferBinding }.first { $0.index == 0 })
        typealias P = OutputTransform.Params
        #expect(block.bufferDataSize == MemoryLayout<P>.stride)
        let swift: [(String, Int?)] = [
            ("background", MemoryLayout<P>.offset(of: \.background)),
            ("gamut", MemoryLayout<P>.offset(of: \.gamut)),
            ("transfer", MemoryLayout<P>.offset(of: \.transfer)),
            ("toneMap", MemoryLayout<P>.offset(of: \.toneMap)),
            ("compositeBackground", MemoryLayout<P>.offset(of: \.compositeBackground)),
            ("straightAlpha", MemoryLayout<P>.offset(of: \.straightAlpha)),
            ("dither", MemoryLayout<P>.offset(of: \.dither)),
            ("ditherBits", MemoryLayout<P>.offset(of: \.ditherBits)),
            ("supersample", MemoryLayout<P>.offset(of: \.supersample)),
            ("frameIndex", MemoryLayout<P>.offset(of: \.frameIndex)),
            ("hdrReferenceWhite", MemoryLayout<P>.offset(of: \.hdrReferenceWhite)),
        ]
        let members = block.bufferStructType?.members ?? []
        #expect(members.map(\.name) == swift.map(\.0))
        #expect(members.map(\.offset) == swift.map { $0.1 ?? -1 })
    }
}

extension ShaderInterfaceTests {
    @Test("I-SHADER-5: CompositeQuadUniforms in Shaders.metal has the layout of the Swift struct")
    func compositeQuadUniformsMatchSwift() throws {
        let context = try MetalContext()
        let vertex = try #require(context.library.makeFunction(name: "vertexCompositeQuad"))
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = context.library.makeFunction(name: "fragmentCompositeQuad")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        var reflection: MTLRenderPipelineReflection?
        _ = try context.device.makeRenderPipelineState(descriptor: descriptor, options: [.bindingInfo, .bufferTypeInfo], reflection: &reflection)
        typealias Q = CompositeQuadUniforms
        let swift: [(String, Int?)] = [
            ("outer", MemoryLayout<Q>.offset(of: \.outer)), ("inner", MemoryLayout<Q>.offset(of: \.inner)),
            ("color", MemoryLayout<Q>.offset(of: \.color)), ("outlineColor", MemoryLayout<Q>.offset(of: \.outlineColor)),
            ("params", MemoryLayout<Q>.offset(of: \.params)),
        ]
        let stages: [[any MTLBinding]] = [reflection?.vertexBindings ?? [], reflection?.fragmentBindings ?? []]
        for bindings in stages {
            let block = try #require(bindings.compactMap { $0 as? any MTLBufferBinding }.first { $0.index == 0 })
            #expect(block.bufferDataSize == MemoryLayout<Q>.stride)
            let members = block.bufferStructType?.members ?? []
            #expect(members.map(\.name) == swift.map(\.0))
            #expect(members.map(\.offset) == swift.map { $0.1 ?? -1 })
            #expect(members.allSatisfy { $0.dataType == .float4 })
        }
    }
}

extension FieldType {
    /// The Metal reflection type for this Swift packer field.
    var metalDataType: MTLDataType {
        switch self {
        case .float: .float
        case .float2: .float2
        case .float3: .float3
        case .float4: .float4
        }
    }
}
