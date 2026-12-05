import Foundation
import Testing

/// I-REN-7 in the shader source: every layer is premultiplied, and a pass reads and writes layers only through the
/// helpers in the "Alpha" block of `Shaders.metal`. A source check, so a new pass that breaks the rule fails here
/// before it renders anything.
@Suite("Shader alpha rules (source)")
struct ShaderAlphaTests {
    static let shaderFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/LumenEngine/Shaders.metal")

    /// The source without the helper block (the only place that may touch a layer texture directly) and without
    /// `//` comments.
    static func checkedSource() throws -> String {
        let text = try String(contentsOf: shaderFile, encoding: .utf8)
        let start = try #require(text.range(of: "// ── Alpha (I-REN-7)"))
        let end = try #require(text.range(of: "// ── end Alpha"))
        let outside = String(text[..<start.lowerBound]) + String(text[end.upperBound...])
        return outside.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// Each top-level function: its header line and its body (up to the closing brace at column 0).
    static func functions(_ source: String) -> [(header: String, body: String)] {
        var result: [(String, String)] = []
        var header: String?
        var body: [Substring] = []
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if header == nil {
                if !line.hasPrefix(" "), !line.hasPrefix("}"), line.contains("(") { header = String(line); body = [] }
                continue
            }
            body.append(line)
            if line.hasPrefix("}") {
                result.append((header!, body.joined(separator: "\n")))
                header = nil
            }
        }
        return result
    }

    @Test("I-REN-7: a layer fragment returns only through writeLayer")
    func layerFragmentsReturnThroughWriteLayer() throws {
        let source = try Self.checkedSource()
        let returnPattern = try Regex(#"\breturn\b([^;]*);"#)
        var offenders: [String] = []
        for function in Self.functions(source) where function.header.hasPrefix("fragment float4 ") {
            for match in function.body.matches(of: returnPattern) {
                let value = String(match.output[1].substring ?? "").trimmingCharacters(in: .whitespaces)
                if !value.hasPrefix("writeLayer(") { offenders.append("\(function.header): return \(value)") }
            }
        }
        #expect(offenders == [], "\(offenders.count) returns skip writeLayer")
    }

    @Test("I-REN-7: a layer texture is read only through sampleLayer or readLayer")
    func layerTexturesAreReadThroughHelpers() throws {
        let source = try Self.checkedSource()
        let declared = Set(source.matches(of: try Regex(#"\blayer2d\s+([A-Za-z_][A-Za-z0-9_]*)"#))
            .compactMap { $0.output[1].substring.map(String.init) })
        #expect(!declared.isEmpty)
        var offenders: [String] = []
        for name in declared.sorted() {
            let direct = try Regex("\\b\(name)\\s*\\.\\s*(sample|read|gather|sample_compare)\\s*\\(")
            if source.contains(direct) { offenders.append(name) }
        }
        #expect(offenders == [], "read directly: \(offenders)")
    }

    @Test("I-REN-7: a fragment texture input is a layer2d or is named as a field")
    func fragmentInputsAreTyped() throws {
        let source = try Self.checkedSource()
        // A raw texture2d<float> parameter of a fragment must say what it holds: a layer (layer2d) or a field,
        // whose name then ends in Field, Mask, Lut, Sdf or Chain.
        let raw = try Regex(#"texture2d<float>\s+([A-Za-z_][A-Za-z0-9_]*)\s*\[\[texture"#)
        let fieldSuffixes = ["Field", "field", "Mask", "mask", "Lut", "lut", "Sdf", "sdf", "Chain", "chain"]
        var offenders: [String] = []
        for function in Self.functions(source) where function.header.hasPrefix("fragment ") {
            let signature = function.header + "\n" + (function.body.components(separatedBy: ") {").first ?? "")
            for match in signature.matches(of: raw) {
                let name = String(match.output[1].substring ?? "")
                if !fieldSuffixes.contains(where: { name.hasSuffix($0) }) { offenders.append("\(function.header) \(name)") }
            }
        }
        #expect(offenders == [], "untyped texture inputs: \(offenders)")
    }

    @Test("I-REN-7: the old per-pass conversions are gone")
    func oldHelpersAreGone() throws {
        let source = try Self.checkedSource()
        for name in ["unpremultiplyAlpha", "bloomPremultiplied", "sampleStraightLayer", "sampleChild"] {
            #expect(!source.contains(name), "\(name) is still used")
        }
    }
}
