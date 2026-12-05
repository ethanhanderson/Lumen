import Foundation

public struct RGBA8: Equatable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }
}

public enum HexColor {
    public static let fallback = "#1a1a2e"
    public static let missingComponent = "#ff00ff"

    public static func parse(_ text: String) -> RGBA8? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") {
            hex.removeFirst()
        }
        guard hex.allSatisfy(\.isHexDigit) else { return nil }
        let value = UInt32(hex, radix: 16)
        guard let value else { return nil }
        switch hex.count {
        case 3:
            let r = UInt8((value >> 8) & 0xF)
            let g = UInt8((value >> 4) & 0xF)
            let b = UInt8(value & 0xF)
            return RGBA8(r: r * 17, g: g * 17, b: b * 17, a: 255)
        case 6:
            return RGBA8(
                r: UInt8((value >> 16) & 0xFF),
                g: UInt8((value >> 8) & 0xFF),
                b: UInt8(value & 0xFF),
                a: 255
            )
        case 8:
            return RGBA8(
                r: UInt8((value >> 24) & 0xFF),
                g: UInt8((value >> 16) & 0xFF),
                b: UInt8((value >> 8) & 0xFF),
                a: UInt8(value & 0xFF)
            )
        default:
            return nil
        }
    }

    public static func parse(_ text: String, fallback: String) -> RGBA8 {
        parse(text) ?? parse(fallback) ?? RGBA8(r: 0x1A, g: 0x1A, b: 0x2E, a: 255)
    }
}
