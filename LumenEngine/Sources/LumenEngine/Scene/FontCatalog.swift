import CoreText
import Foundation

/// Fonts the engine ships. `Fraunces` is the NCBF brand face: two variable files (roman, italic)
/// with weight, optical size, SOFT and WONK axes. `Inter` (SemiBold, text cut) and
/// `IBM Plex Sans` (Medium digits) are the live scenes' kicker and clock faces. Other families
/// resolve from the scene's own `Fonts/` folder (any .ttf, .otf or .ttc, by family name), else through Core Text.
enum FontCatalog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var registered = false
    nonisolated(unsafe) private static var descriptors: [String: CTFontDescriptor] = [:]
    /// Faces found in each scene `Fonts/` folder, by lowercase family name. Guarded by `lock`.
    nonisolated(unsafe) private static var folderFaces: [String: [String: [CTFontDescriptor]]] = [:] // I-TXT-FONTS

    private static func axis(_ tag: String) -> NSNumber {
        var value: UInt32 = 0
        for byte in tag.utf8 { value = (value << 8) | UInt32(byte) }
        return NSNumber(value: value)
    }

    private static let fontExtensions: Set<String> = ["ttf", "otf", "ttc"]

    /// Every face in `directory`, indexed by lowercase family name. Scanned once per path.
    /// Descriptors are used directly: no process-wide font registration.
    private static func faces(inFolder directory: String) -> [String: [CTFontDescriptor]] {
        lock.lock(); defer { lock.unlock() }
        if let cached = folderFaces[directory] { return cached }
        var index: [String: [CTFontDescriptor]] = [:]
        let root = URL(fileURLWithPath: directory)
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for url in files.sorted(by: { $0.path < $1.path }) where fontExtensions.contains(url.pathExtension.lowercased()) {
            let list = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []
            for face in list {
                guard let name = CTFontDescriptorCopyAttribute(face, kCTFontFamilyNameAttribute) as? String else { continue }
                index[name.lowercased(), default: []].append(face)
            }
        }
        folderFaces[directory] = index
        return index
    }

    /// CSS weight 100...900 as a Core Text weight trait (-1...1).
    private static func weightTrait(css weight: Double) -> Double {
        let table: [(Double, Double)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23),
                                         (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]
        let clamped = min(max(weight, 100), 900)
        for index in 1..<table.count where clamped <= table[index].0 {
            let low = table[index - 1], high = table[index]
            return low.1 + (high.1 - low.1) * (clamped - low.0) / (high.0 - low.0)
        }
        return table[table.count - 1].1
    }

    private static func traits(of face: CTFontDescriptor) -> (weight: Double, italic: Bool) {
        let dict = CTFontDescriptorCopyAttribute(face, kCTFontTraitsAttribute) as? [CFString: Any] ?? [:]
        let weight = (dict[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
        let symbolic = (dict[kCTFontSymbolicTrait] as? NSNumber)?.uint32Value ?? 0
        let style = (CTFontDescriptorCopyAttribute(face, kCTFontStyleNameAttribute) as? String ?? "").lowercased()
        let italic = symbolic & CTFontSymbolicTraits.italicTrait.rawValue != 0
            || style.contains("italic") || style.contains("oblique")
        return (weight, italic)
    }

    /// The range of one variation axis (`wght`, `wdth`) of a variable face, if it has that axis.
    private static func axisRange(_ tag: String, of face: CTFontDescriptor) -> (min: Double, max: Double)? {
        guard let axes = CTFontDescriptorCopyAttribute(face, kCTFontVariationAxesAttribute) as? [[CFString: Any]] else { return nil }
        for entry in axes {
            guard (entry[kCTFontVariationAxisIdentifierKey] as? NSNumber) == axis(tag),
                  let low = (entry[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                  let high = (entry[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue else { continue }
            return (low, high)
        }
        return nil
    }

    /// The scene-folder font for a family, at this weight, width and slant. Nil if the folder has no such family.
    /// `width` is the `wdth` axis value (100 = normal, lower = condensed). 0 leaves the axis at the face's
    /// default, so scenes without a width draw as before. A face without a `wdth` axis ignores it.
    private static func folderFont(family: String, weight: Double, width: Double, italic: Bool, size: CGFloat, directory: String?) -> CTFont? {
        guard let directory, let all = faces(inFolder: directory)[family.lowercased()], !all.isEmpty else { return nil }
        let slanted = all.filter { traits(of: $0).italic == italic }
        let pool = slanted.isEmpty ? all : slanted
        let target = weightTrait(css: weight)
        // A variable face covers any weight: set the axis. Otherwise take the nearest static weight.
        if let variable = pool.first(where: { axisRange("wght", of: $0) != nil }), let range = axisRange("wght", of: variable) {
            var variation: [NSNumber: Double] = [axis("wght"): min(max(weight, range.min), range.max)]
            if width > 0, let widths = axisRange("wdth", of: variable) {
                variation[axis("wdth")] = min(max(width, widths.min), widths.max)
            }
            let attributes: [CFString: Any] = [kCTFontVariationAttribute: variation]
            let varied = CTFontDescriptorCreateCopyWithAttributes(variable, attributes as CFDictionary)
            return CTFontCreateWithFontDescriptor(varied, size, nil)
        }
        guard let best = pool.min(by: { abs(traits(of: $0).weight - target) < abs(traits(of: $1).weight - target) }) else { return nil }
        return CTFontCreateWithFontDescriptor(best, size, nil)
    }

    private static func descriptor(file: String, directory: String?) -> CTFontDescriptor? {
        lock.lock(); defer { lock.unlock() }
        // The scene's own `Fonts/` folder wins over the bundled copy.
        let own = directory.map { URL(fileURLWithPath: $0).appendingPathComponent(file + ".ttf") }
        let ownPath = own.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil }
        let key = ownPath ?? file
        if let cached = descriptors[key] { return cached }
        guard let url = own.flatMap({ _ in ownPath.map { URL(fileURLWithPath: $0) } })
                ?? Bundle.module.url(forResource: file, withExtension: "ttf", subdirectory: "Resources/Fonts")
                ?? Bundle.module.url(forResource: file, withExtension: "ttf", subdirectory: "Fonts")
                ?? Bundle.module.url(forResource: file, withExtension: "ttf") else { return nil }
        guard let list = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let first = list.first else { return nil }
        descriptors[key] = first
        return first
    }

    /// The font for a text node. `size` is in pixels.
    /// The bundled single-weight file for a family at this weight and size, if there is one. The web page loads Inter without the
    /// optical-size axis, so every size uses the text cut (optical size 14).
    private static func staticFile(family: String, weight: Double, italic: Bool, size: CGFloat) -> String? {
        guard !italic else { return nil }
        switch family.lowercased() {
        case "inter" where abs(weight - 600) <= 50:
            return "Inter-SemiBold"
        case "ibm plex sans" where abs(weight - 500) <= 50:
            return "IBMPlexSans-Medium"
        default:
            return nil
        }
    }

    /// `width` sets a variable folder face's `wdth` axis (0 = the face default). `opticalSize` 0 is automatic: the size in px, within the axis range (CSS font-optical-sizing: auto).
    static func font(family: String, weight: Double, width: Double = 0, italic: Bool, size: CGFloat,
                     opticalSize: Double = 0, soft: Double = 0, wonk: Double = 1, directory: String? = nil) -> CTFont {
        if let file = staticFile(family: family, weight: weight, italic: italic, size: size),
           let base = descriptor(file: file, directory: directory) {
            return CTFontCreateWithFontDescriptor(base, size, nil)
        }
        if family.lowercased() == "fraunces",
           let base = descriptor(file: italic ? "Fraunces-italic" : "Fraunces-roman", directory: directory) {
            let variation: [NSNumber: Double] = [
                axis("wght"): min(max(weight, 100), 900),
                axis("SOFT"): min(max(soft, 0), 100),
                axis("WONK"): min(max(wonk, 0), 1),
                axis("opsz"): opticalSize > 0 ? min(max(opticalSize, 9), 144) : Double(min(max(size, 9), 144)),
            ]
            let attributes: [CFString: Any] = [kCTFontVariationAttribute: variation]
            let varied = CTFontDescriptorCreateCopyWithAttributes(base, attributes as CFDictionary)
            return CTFontCreateWithFontDescriptor(varied, size, nil)
        }
        if let own = folderFont(family: family, weight: weight, width: width, italic: italic, size: size, directory: directory) {
            return own
        }
        let plain = CTFontCreateWithName(family as CFString, size, nil)
        var traits: CTFontSymbolicTraits = []
        if italic { traits.insert(.italicTrait) }
        if weight >= 600 { traits.insert(.boldTrait) }
        return CTFontCreateCopyWithSymbolicTraits(plain, size, nil, traits, traits) ?? plain
    }
}
