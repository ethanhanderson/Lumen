import Foundation

/// Port state for one library component.
public enum ComponentStatus: String, Sendable, Codable {
    /// The Metal pass samples real props and draws the effect.
    case ported
    /// Registered. The pass draws a stable debug color.
    case stub
}

enum DrawKind: String, Sendable {
    case solid
    case group
    case image
    case text
    case chromatic
    case dropShadow
    case lens
    case glass
    case filmGrain
    case paper
    case filmStock
    case saturation
    case vibrance
    case watercolor
    case glow
    case bloom
    case textTexture
    case halation
    case inkFringe
    case waveWarp
    case ripple
    case warp
    case gradientMap
    case defocus
    case smudge
    case distress
    case bleed
    case blur
    case inkNoise
    case smudgeStroke
    case focusPeak
    case line
    case audioSpectrum
    case soundForm
    case analogSignal
    case vhsTape
    case crt
    case dither
    case stub
}

public struct ComponentRecord: Sendable, Equatable {
    public let name: String
    public let status: ComponentStatus
    /// Path of the Metal source, relative to the package root.
    public var sourcePath: String {
        "Sources/LumenEngine/Shaders.metal"
    }
    /// True when the pass runs a real port. A debug color is not a real port.
    public var isRealPort: Bool { status == .ported }
    public init(name: String, status: ComponentStatus) {
        self.name = name
        self.status = status
    }
}

enum ComponentRegistry {
    /// Shaders drawn by the social, live, and service scenes, plus Line from the core file and the native AudioSpectrum (audio bars, no web reference), Bloom, TextTexture, Halation, Warp, WaveWarp, Ripple, GradientMap, Defocus, Smudge, Distress, FocusPeak, Bleed, Blur, InkNoise and SmudgeStroke, and the analogue video passes ported from VHS Productions (MIT, Dmitry Kurash): AnalogSignal, VHSTape, CRT and Dither.
    static let records: [ComponentRecord] = [
        ComponentRecord(name: "AnalogSignal", status: .ported),
        ComponentRecord(name: "AudioSpectrum", status: .ported),
        ComponentRecord(name: "Bleed", status: .ported),
        ComponentRecord(name: "Bloom", status: .ported),
        ComponentRecord(name: "CRT", status: .ported),
        ComponentRecord(name: "Blur", status: .ported),
        ComponentRecord(name: "ChromaticAberration", status: .ported),
        ComponentRecord(name: "Defocus", status: .ported),
        ComponentRecord(name: "Distress", status: .ported),
        ComponentRecord(name: "Dither", status: .ported),
        ComponentRecord(name: "DropShadow", status: .ported),
        ComponentRecord(name: "FilmGrain", status: .ported),
        ComponentRecord(name: "FilmStock", status: .ported),
        ComponentRecord(name: "FocusPeak", status: .ported),
        ComponentRecord(name: "Glass", status: .ported),
        ComponentRecord(name: "Glow", status: .ported),
        ComponentRecord(name: "GradientMap", status: .ported),
        ComponentRecord(name: "Group", status: .ported),
        ComponentRecord(name: "Halation", status: .ported),
        ComponentRecord(name: "ImageTexture", status: .ported),
        ComponentRecord(name: "InkFringe", status: .ported),
        ComponentRecord(name: "InkNoise", status: .ported),
        ComponentRecord(name: "LensDistortion", status: .ported),
        ComponentRecord(name: "Line", status: .ported),
        ComponentRecord(name: "Paper", status: .ported),
        ComponentRecord(name: "Ripple", status: .ported),
        ComponentRecord(name: "Saturation", status: .ported),
        ComponentRecord(name: "Smudge", status: .ported),
        ComponentRecord(name: "SmudgeStroke", status: .ported),
        ComponentRecord(name: "SolidColor", status: .ported),
        ComponentRecord(name: "SoundForm", status: .ported),
        ComponentRecord(name: "Text", status: .ported),
        ComponentRecord(name: "VHSTape", status: .ported),
        ComponentRecord(name: "TextTexture", status: .ported),
        ComponentRecord(name: "Vibrance", status: .ported),
        ComponentRecord(name: "Warp", status: .ported),
        ComponentRecord(name: "Watercolor", status: .ported),
        ComponentRecord(name: "WaveWarp", status: .ported),
    ]

    static let kindByName: [String: DrawKind] = [
        "AnalogSignal": .analogSignal,
        "AudioSpectrum": .audioSpectrum,
        "Bleed": .bleed,
        "Bloom": .bloom,
        "CRT": .crt,
        "Blur": .blur,
        "ChromaticAberration": .chromatic,
        "Defocus": .defocus,
        "Distress": .distress,
        "Dither": .dither,
        "DropShadow": .dropShadow,
        "FilmGrain": .filmGrain,
        "FilmStock": .filmStock,
        "FocusPeak": .focusPeak,
        "Glass": .glass,
        "Glow": .glow,
        "GradientMap": .gradientMap,
        "Group": .group,
        "Halation": .halation,
        "ImageTexture": .image,
        "InkFringe": .inkFringe,
        "InkNoise": .inkNoise,
        "LensDistortion": .lens,
        "Line": .line,
        "Paper": .paper,
        "Ripple": .ripple,
        "Saturation": .saturation,
        "Smudge": .smudge,
        "SmudgeStroke": .smudgeStroke,
        "SolidColor": .solid,
        "SoundForm": .soundForm,
        "Text": .text,
        "TextTexture": .textTexture,
        "VHSTape": .vhsTape,
        "Vibrance": .vibrance,
        "Warp": .warp,
        "Watercolor": .watercolor,
        "WaveWarp": .waveWarp,
    ]

    static func kind(named name: String) -> DrawKind? { kindByName[name] }
}
