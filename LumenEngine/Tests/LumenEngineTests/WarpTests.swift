import CoreGraphics
import ImageIO
import Metal
import XCTest
@testable import LumenEngine

/// Warp pipeline: envelope edges, liquify bulges, flow field (with its fold guard), crisp edges.
final class WarpTests: XCTestCase {
    /// Black canvas, then a Warp that wraps only a white square of side `side` (canvas heights) at the centre.
    private func scene(_ warp: String, size: Int = 128, side: Double = 0.5) -> String {
        """
        {"schemaVersion":1,"canvas":{"width":\(size),"height":\(size)},
         "root":{"type":"Group","id":"plate","children":[
          {"type":"SolidColor","id":"black","props":{"color":"#000000"}},
          {"type":"Warp","id":"fx","props":{"style":"none","center":{"x":0.5,"y":0.5},"width":0.5,"height":0.5,\(warp)},"children":[
            {"type":"Line","id":"square","props":{"color":"#ffffff","thickness":\(side),"capStart":"square","capEnd":"square",
              "pointA":{"x":\(0.5 - side / 2),"y":0.5},"pointB":{"x":\(0.5 + side / 2),"y":0.5}}}]}]}}
        """
    }

    private func render(_ json: String, size: Int) throws -> FrameReadback {
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        return try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: size, height: size)))
    }

    private func lit(_ frame: FrameReadback, x: Int, y: Int) -> Bool { frame.pixels[y * frame.width + x].x > 0.5 }

    /// First lit row from the top in column x.
    private func topRow(_ frame: FrameReadback, x: Int) -> Int {
        (0..<frame.height).first { lit(frame, x: x, y: $0) } ?? frame.height
    }

    func testImageLastRowOfAnOddCanvasIsClean() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A photo with content only in its top half, filling a 64 x 63 canvas. The last row used to pick a coarse
        // mip (its 2x2 quad reaches past the edge) and smear the content into the bottom border.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("top-half-\(UUID().uuidString).png")
        let w = 64, h = 64
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<(h / 2) { for x in 0..<w { let o = (y * w + x) * 4; px[o] = 255; px[o + 1] = 255; px[o + 2] = 255; px[o + 3] = 255 } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        defer { try? FileManager.default.removeItem(at: url) }
        let json = """
        {"schemaVersion":1,"canvas":{"width":64,"height":63},"root":{"type":"ImageTexture","id":"i","props":{"url":"\(url.path)","objectFit":"fill"}}}
        """
        let renderer = try ShaderRenderer()
        try renderer.setScene(json: Data(json.utf8))
        let frame = try renderer.readLinearPixels(from: renderer.renderOffscreen(size: RenderSize(width: 64, height: 63)))
        let last = (0..<64).map { frame.pixels[62 * 64 + $0].w }.max() ?? 1
        XCTAssertLessThan(last, 0.01)
    }

    func testEnvelopeTopRaisesTheMiddle() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Top offsets 0, 0.5, 0 across the box: the middle of the top edge rises half a box (32 px of 128).
        let frame = try render(scene(#""top":[0,0.5,0]"#), size: 128)
        XCTAssertEqual(Double(topRow(frame, x: 32)), 32, accuracy: 2, "the ends stay")
        XCTAssertEqual(Double(topRow(frame, x: 64)), 0, accuracy: 2, "the middle rises to the canvas top")
    }

    func testBulgeMagnifiesAroundItsCentre() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A small square (0.2) under a bulge at the centre grows wider than it was.
        func width(_ warp: String) throws -> Int {
            let frame = try render(scene(warp, side: 0.2), size: 128)
            return (0..<128).filter { lit(frame, x: $0, y: 64) }.count
        }
        let plain = try width(#""crisp":0"#)
        let bulged = try width(#""crisp":0,"bulges":[{"x":0.5,"y":0.5,"radius":0.3,"strength":0.5}]"#)
        XCTAssertEqual(Double(plain), 25.6, accuracy: 2)
        XCTAssertGreaterThan(bulged, plain + 6)
    }

    func testStrongFlowDoesNotTear() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A flow far stronger than its cells. Applied as one displacement it tears the square into islands;
        // integrated as a flow it stays one piece: the largest connected piece holds nearly all lit pixels.
        let frame = try render(scene(#""flow":{"amount":60,"scale":20,"stretch":0.5,"octaves":2,"x":1,"y":1,"seed":3}"#), size: 128)
        var seen = [Bool](repeating: false, count: 128 * 128)
        var total = 0, largest = 0
        for start in 0..<(128 * 128) where lit(frame, x: start % 128, y: start / 128) && !seen[start] {
            var stack = [start], size = 0
            seen[start] = true
            while let k = stack.popLast() {
                size += 1
                let x = k % 128, y = k / 128
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < 128, ny < 128 else { continue }
                    let n = ny * 128 + nx
                    if !seen[n] && lit(frame, x: nx, y: ny) { seen[n] = true; stack.append(n) }
                }
            }
            total += size
            largest = max(largest, size)
        }
        XCTAssertGreaterThan(total, 1000)
        XCTAssertGreaterThan(Double(largest) / Double(total), 0.97)
    }

    /// First lit column from the left in row y.
    private func leftColumn(_ frame: FrameReadback, y: Int) -> Int {
        (0..<frame.width).first { lit(frame, x: $0, y: y) } ?? frame.width
    }

    func testTopShiftLeansTheShape() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Top edge shifted left by a quarter box height (16 px of 128), bottom fixed: the square's left side
        // leans back. Near the top it moves left by about 16 px, at the bottom it stays.
        let frame = try render(scene(#""topShift":[-0.25],"crisp":0"#), size: 128)
        XCTAssertEqual(Double(leftColumn(frame, y: 34)), 32 - 16 * 30 / 32, accuracy: 2)
        XCTAssertEqual(Double(leftColumn(frame, y: 94)), 32, accuracy: 2)
    }

    func testPullDragsContentAndStaysInOnePiece() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // A pull at the square's right edge with a 20 px drag to the right: the edge moves right there.
        let frame = try render(scene(#""crisp":0,"pulls":[{"x":0.75,"y":0.5,"radius":0.1,"dx":20,"dy":0}]"#), size: 128)
        let right = (0..<128).last { lit(frame, x: $0, y: 64) } ?? 0
        XCTAssertGreaterThan(right, 95 + 10)
        // A very strong drag with a twirl never tears: one piece.
        let strong = try render(scene(#""pulls":[{"x":0.5,"y":0.5,"radius":0.15,"dx":90,"dy":-40,"twirl":180}]"#), size: 128)
        var seen = [Bool](repeating: false, count: 128 * 128)
        var total = 0, largest = 0
        for start in 0..<(128 * 128) where lit(strong, x: start % 128, y: start / 128) && !seen[start] {
            var stack = [start], size = 0
            seen[start] = true
            while let k = stack.popLast() {
                size += 1
                let x = k % 128, y = k / 128
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < 128, ny < 128 else { continue }
                    let n = ny * 128 + nx
                    if !seen[n] && lit(strong, x: nx, y: ny) { seen[n] = true; stack.append(n) }
                }
            }
            total += size
            largest = max(largest, size)
        }
        XCTAssertGreaterThan(Double(largest) / Double(max(total, 1)), 0.97)
    }

    func testCrispNarrowsAMagnifiedEdge() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        // Stretch 3: the square's top edge is magnified 3x. Count soft rows (0.1 < alpha < 0.9) at the edge.
        func softRows(_ crisp: Int) throws -> Int {
            let frame = try render(scene(#""stretch":3,"crisp":\#(crisp)"#, side: 0.2), size: 256)
            return (0..<256).filter { let v = frame.pixels[$0 * 256 + 128].x; return v > 0.1 && v < 0.9 }.count
        }
        let soft = try softRows(0)
        let crisp = try softRows(1)
        XCTAssertGreaterThanOrEqual(soft, 4)
        XCTAssertLessThanOrEqual(crisp, soft / 2)
    }
}
