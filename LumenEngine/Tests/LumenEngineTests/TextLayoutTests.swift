import XCTest
@testable import LumenEngine

/// Native Text: `width` wraps at spaces, `textTransform` changes case before layout.
final class TextLayoutTests: XCTestCase {
    private func spec(_ text: String, width: Double = 0, transform: String = "none", align: String = "left") throws -> TextSpec {
        let props = Props(raw: [
            "text": .string(text), "width": .number(width), "textTransform": .string(transform),
            "textAlign": .string(align), "fontSize": .number(40), "fontFamily": .string("Helvetica"),
        ])
        return TextSpec(props: props, fonts: [:])
    }

    private struct Laid {
        var texts: [String]
        var lines: [(x: CGFloat, width: CGFloat)]
    }

    private func laid(_ spec: TextSpec) -> Laid {
        let placed = TextRaster.placedLines(spec, width: 1000, height: 500)
        return Laid(texts: placed.map(\.text), lines: placed.map { ($0.x, $0.width) })
    }

    func testWidthZeroKeepsOneLinePerBreak() throws {
        let one = laid(try spec("alpha beta gamma delta epsilon"))
        XCTAssertEqual(one.texts, ["alpha beta gamma delta epsilon"])
        XCTAssertEqual(laid(try spec("a b\nc d")).texts, ["a b", "c d"])
    }

    func testWrapsIntoLinesThatFitTheWidth() throws {
        let text = "alpha beta gamma delta epsilon zeta eta theta"
        let full = laid(try spec(text)).lines[0].width
        let wrapped = laid(try spec(text, width: Double(full / 1000 / 3)))
        XCTAssertGreaterThan(wrapped.texts.count, 2)
        XCTAssertEqual(wrapped.texts.joined(separator: " "), text)
        for line in wrapped.lines { XCTAssertLessThanOrEqual(line.width, full / 3 + 0.5) }
        XCTAssertEqual(wrapped.lines.count, wrapped.texts.count)
    }

    func testLongWordStaysAloneOnItsLine() throws {
        let laidOut = laid(try spec("a Supercalifragilistic b", width: 0.05))
        XCTAssertEqual(laidOut.texts, ["a", "Supercalifragilistic", "b"])
    }

    func testBreakKeepsExplicitParagraphs() throws {
        let laidOut = laid(try spec("one two three\nfour", width: 0.08))
        XCTAssertEqual(laidOut.texts.last, "four")
        XCTAssertEqual(laidOut.texts.dropLast().joined(separator: " "), "one two three")
    }

    func testTransforms() throws {
        XCTAssertEqual(laid(try spec("Hello wORLD", transform: "uppercase")).texts, ["HELLO WORLD"])
        XCTAssertEqual(laid(try spec("Hello wORLD", transform: "lowercase")).texts, ["hello world"])
        XCTAssertEqual(laid(try spec("hello wORLD\nnew line", transform: "capitalize")).texts, ["Hello WORLD", "New Line"])
        XCTAssertEqual(laid(try spec("Hello", transform: "none")).texts, ["Hello"])
    }

    func testWrapAlignsLinesInsideTheBlock() throws {
        let text = "aaaa bbbb cccc dddd"
        let full = laid(try spec(text)).lines[0].width
        let right = laid(try spec(text, width: Double(full / 1000 / 2), align: "right"))
        let edges = right.lines.map { $0.x + $0.width }
        for edge in edges { XCTAssertEqual(edge, edges[0], accuracy: 0.01) }
    }

    func testWrappedBoundsAreTallerAndNarrower() throws {
        let text = "alpha beta gamma delta epsilon zeta"
        let flat = try XCTUnwrap(TextRaster.bounds(try spec(text), width: 1000, height: 500))
        let wrapped = try XCTUnwrap(TextRaster.bounds(try spec(text, width: 0.2), width: 1000, height: 500))
        XCTAssertGreaterThan(wrapped.3 - wrapped.1, flat.3 - flat.1)
        XCTAssertLessThan(wrapped.2 - wrapped.0, flat.2 - flat.0)
    }
}
