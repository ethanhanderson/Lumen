import CoreText
import XCTest
@testable import LumenEngine

/// I-TXT-FONTS: a scene's `Fonts/` folder supplies any family; folder fonts win over system fonts.
final class FontCatalogTests: XCTestCase {
    private let supplemental = "/System/Library/Fonts/Supplemental/"

    private func folder(copying names: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FontCatalogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        for name in names {
            try FileManager.default.copyItem(atPath: supplemental + name, toPath: dir.appendingPathComponent(name).path)
        }
        return dir
    }

    private func url(of font: CTFont) -> URL? {
        CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL
    }

    func testFolderFontWinsOverSystemFont() throws {
        let dir = try folder(copying: ["Herculanum.ttf"])
        let font = FontCatalog.font(family: "herculanum", weight: 400, italic: false, size: 40, directory: dir.path)
        XCTAssertEqual(url(of: font)?.resolvingSymlinksInPath().path,
                       dir.appendingPathComponent("Herculanum.ttf").resolvingSymlinksInPath().path)
    }

    func testFamilyMissingFromFolderResolvesThroughSystem() throws {
        let dir = try folder(copying: ["Herculanum.ttf"])
        let withFolder = FontCatalog.font(family: "Helvetica", weight: 400, italic: false, size: 40, directory: dir.path)
        let without = FontCatalog.font(family: "Helvetica", weight: 400, italic: false, size: 40)
        XCTAssertEqual(CTFontCopyPostScriptName(withFolder) as String, CTFontCopyPostScriptName(without) as String)
        XCTAssertEqual(url(of: withFolder), url(of: without))
    }

    func testWeightAndItalicSelectBetweenFaces() throws {
        let names = ["Georgia.ttf", "Georgia Bold.ttf", "Georgia Italic.ttf", "Georgia Bold Italic.ttf"]
        let dir = try folder(copying: names)
        func file(_ weight: Double, _ italic: Bool) -> String? {
            let font = FontCatalog.font(family: "Georgia", weight: weight, italic: italic, size: 40, directory: dir.path)
            return url(of: font)?.lastPathComponent
        }
        XCTAssertEqual(file(400, false), "Georgia.ttf")
        XCTAssertEqual(file(700, false), "Georgia Bold.ttf")
        XCTAssertEqual(file(400, true), "Georgia Italic.ttf")
        XCTAssertEqual(file(700, true), "Georgia Bold Italic.ttf")
    }

    /// `fontWidth` sets the `wdth` axis of a variable folder face, clamped to the axis range; 0 leaves the
    /// face default. Skia is a system font with `wght` and `wdth` axes (its width scale is 0.62...1.3).
    func testWidthSetsTheWdthAxisOfAVariableFolderFace() throws {
        let dir = try folder(copying: ["Skia.ttf"])
        let wdth = NSNumber(value: 0x7764_7468 as UInt32)
        func font(_ width: Double) -> CTFont {
            FontCatalog.font(family: "Skia", weight: 400, width: width, italic: false, size: 40, directory: dir.path)
        }
        func variation(_ font: CTFont) -> Double? {
            (CTFontCopyVariation(font) as? [NSNumber: NSNumber])?[wdth]?.doubleValue
        }
        func advance(_ font: CTFont) -> Double {
            let text = CFAttributedStringCreate(nil, "CONDENSED" as CFString, [kCTFontAttributeName: font] as CFDictionary)!
            return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil)
        }
        XCTAssertEqual(try XCTUnwrap(variation(font(0.7))), 0.7, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(variation(font(50))), 1.3, accuracy: 0.01, "clamped to the axis maximum")
        XCTAssertLessThan(advance(font(0.7)), advance(font(1.0)) * 0.95, "a condensed width draws narrower")
        XCTAssertEqual(advance(font(0)), advance(font(1.0)), accuracy: 0.5, "0 keeps the face default width")
    }
}
