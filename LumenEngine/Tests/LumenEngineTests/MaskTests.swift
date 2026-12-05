import CoreGraphics
import Foundation
import Metal
import XCTest
@testable import LumenEngine

/// Banner masks and the exact arc geometry behind vector masks. Generic mask nodes are not composed any more
/// (only the banner ink mask is, see `SceneComposer.emitMasked`), so there are no render tests for them.
final class MaskTests: XCTestCase {
    func testSocialBannersUseVectorMasks() throws {
        let scenes = try Fixtures.appScenes(folder: "ncbf", category: "social")
        XCTAssertEqual(scenes.map(\.id), ["sermon", "youtube", "facebook", "x", "rumble"])
        for scene in scenes {
            let id = scene.id
            func nodes(_ node: SceneNode) -> [SceneNode] { [node] + (node.children ?? []).flatMap(nodes) }
            let all = nodes(scene.document.root)
            XCTAssertFalse(all.contains { $0.id == "\(id)-mask" }, "\(id): the Glass cutout stand-in is gone")
            let masked = all.filter { MaskSpec.parse($0.props) != nil }
            XCTAssertEqual(masked.count, 1, "\(id): the photo lens has a mask")
            if case .svgMarkup = MaskSpec.parse(masked.first?.props)?.source {} else { XCTFail("\(id): inline SVG source") }
        }
    }
    // MARK: Exact path

    func testExactArcsStayOnTheCircle() {
        let path = ExactArcs.ellipse(in: CGRect(x: -1, y: -1, width: 2, height: 2))
        var worst = 0.0
        var last = CGPoint.zero
        path.applyWithBlock { pointer in
            let e = pointer.pointee
            switch e.type {
            case .moveToPoint: last = e.points[0]
            case .addCurveToPoint:
                let p0 = last, p1 = e.points[0], p2 = e.points[1], p3 = e.points[2]
                for i in 0...64 {
                    let t = Double(i) / 64, s = 1 - t
                    let x = s * s * s * p0.x + 3 * s * s * t * p1.x + 3 * s * t * t * p2.x + t * t * t * p3.x
                    let y = s * s * s * p0.y + 3 * s * s * t * p1.y + 3 * s * t * t * p2.y + t * t * t * p3.y
                    worst = max(worst, abs((x * x + y * y).squareRoot() - 1))
                }
                last = p3
            default: break
            }
        }
        XCTAssertLessThan(worst, 1e-5, "45° cubic arcs: radial error \(worst) × r")
    }

    func testSVGArcCommandIsExact() throws {
        // Two arcs drawn with the SVG A command make a unit circle.
        let path = try PathData.parse("M 2 1 A 1 1 0 0 1 0 1 A 1 1 0 0 1 2 1 Z")
        var worst = 0.0
        var last = CGPoint.zero
        path.applyWithBlock { pointer in
            let e = pointer.pointee
            if e.type == .moveToPoint { last = e.points[0] }
            if e.type == .addCurveToPoint {
                for i in 0...32 {
                    let t = Double(i) / 32, s = 1 - t
                    let x = s * s * s * last.x + 3 * s * s * t * e.points[0].x + 3 * s * t * t * e.points[1].x + t * t * t * e.points[2].x
                    let y = s * s * s * last.y + 3 * s * s * t * e.points[0].y + 3 * s * t * t * e.points[1].y + t * t * t * e.points[2].y
                    worst = max(worst, abs(((x - 1) * (x - 1) + (y - 1) * (y - 1)).squareRoot() - 1))
                }
                last = e.points[2]
            }
        }
        XCTAssertLessThan(worst, 1e-5)
    }
}
