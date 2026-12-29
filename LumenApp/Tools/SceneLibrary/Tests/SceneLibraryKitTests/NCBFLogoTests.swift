import Foundation
import Testing
@testable import SceneLibraryKit

// I-APP-LOGO-1: every NCBF logo in a scene is live Text layers with the type settings of the Logo Package spec.

/// The run table is the spec's table (Fixtures/logo/Specifications.txt, sections 1, 2 and 4).
@Test func logoRunsAreTheSpecTable() {
    let stacked = NCBFLogo.runs(.wordmarkStacked)
    #expect(stacked.map(\.text) == ["New Covenant", "Bible Fellowship"])
    #expect(stacked.map(\.sizePoints) == [150, 132])
    #expect(stacked.map(\.tracking) == [-0.028, -0.018])
    #expect(stacked[1].join == .line(baselinePoints: 175.6))
    let horizontal = NCBFLogo.runs(.wordmarkHorizontal)
    #expect(horizontal.map(\.sizePoints) == [82.92, 82.92])
    #expect(horizontal.map(\.tracking) == [-0.026, -0.012])
    #expect(horizontal.map(\.weight) == [600, 700])
    #expect(horizontal.map(\.italic) == [true, false])
    #expect(NCBFLogo.runs(.lettermark) == [NCBFLogo.Run(text: "NCBF", italic: false, weight: 600, tracking: -0.05, sizePoints: 200, join: .line(baselinePoints: 0))])
    #expect(NCBFLogo.runs(.lettermarkStacked)[1].join == .line(baselinePoints: 168))
    #expect(NCBFLogo.runs(.lettermarkNc).map(\.italic) == [false, true])
}

/// The check finds a logo Text with the wrong face props and a logo picture, and passes a correct Text.
@Test func logoIssuesFindWrongTextAndImages() {
    let good: JSONObject = ["text": "NCBF", "fontFamily": "Fraunces", "fontWeight": 600, "opticalSize": 144, "soft": 0, "wonk": 1,
                            "letterSpacing": -0.05]
    var wonky = good
    wonky["wonk"] = 0
    var tracked = good
    tracked["letterSpacing"] = -0.04
    let root = SceneFile.node("Group", "root", [:], children: [
        SceneFile.node("Text", "good", good),
        SceneFile.node("Text", "wonky", wonky),
        SceneFile.node("Text", "tracked", tracked),
        SceneFile.node("Text", "title", ["text": "NCBF Live", "fontFamily": "Inter"]),
        SceneFile.node("ImageTexture", "picture", ["url": "ncbf-wordmark-horizontal@2x.png"]),
    ])
    let issues = NCBFLogo.issues(in: root, sceneID: "s")
    #expect(issues.count == 3)
    #expect(issues.contains { $0.hasPrefix("s/wonky:") && $0.contains("wonk") })
    #expect(issues.contains { $0.hasPrefix("s/tracked:") && $0.contains("letterSpacing") })
    #expect(issues.contains { $0.hasPrefix("s/picture:") })
}

/// The check leaves ordinary text, other pictures and the scene's own choices alone.
@Test func logoIssuesLeaveOtherContentAlone() {
    let styledLogo: JSONObject = ["text": "NCBF", "fontFamily": "Fraunces", "fontWeight": 600, "opticalSize": 144, "soft": 0, "wonk": 1,
                                  "letterSpacing": -0.0502, "textTransform": "uppercase", "color": "#4A6B63",
                                  "textAlign": "right", "opacity": 0.4, "rotation": 12]
    let root = SceneFile.node("Group", "root", [:], children: [
        SceneFile.node("Text", "sermon-title", ["text": "New Covenant", "fontFamily": "Fraunces", "fontWeight": 400]),
        SceneFile.node("Text", "caption", ["text": "NCBF", "fontFamily": "Inter", "fontWeight": 500]),
        SceneFile.node("Text", "styled-logo", styledLogo),
        SceneFile.node("ImageTexture", "partner", ["url": "partner-church-logo.png"]),
    ])
    #expect(NCBFLogo.issues(in: root, sceneID: "s").isEmpty)
}

/// "New Covenant" and "Bible Fellowship" together in Fraunces are the wordmark, so both are checked.
@Test func logoIssuesCheckBothRunsOfAWordmark() {
    let root = SceneFile.node("Group", "root", [:], children: [
        SceneFile.node("Text", "one", ["text": "New Covenant", "fontFamily": "Fraunces", "fontWeight": 400]),
        SceneFile.node("Text", "two", ["text": "Bible Fellowship", "fontFamily": "Fraunces", "fontWeight": 400]),
    ])
    #expect(NCBFLogo.issues(in: root, sceneID: "s").count == 2)
}

/// Every library scene follows I-APP-LOGO-1.
@Test func everyLibraryLogoFollowsTheSpec() throws {
    let issues = try NCBFLogo.libraryIssues(folders)
    #expect(issues.isEmpty, "\(issues.prefix(10))")
}

/// The builder centres the lockup's ink where the placement says, at the spec's size (render with the export engine).
@Test func logoNodesPlaceTheInk() throws {
    let fonts = NCBFLogo.measuringFonts(folders)
    let placement = NCBFLogo.Placement(centerX: 0.4, centerY: 0.6, pixelsPerPoint: 1, color: "#FFFFFF",
                                       canvasWidth: 1600, canvasHeight: 900, ids: ["a"])
    let nodes = try NCBFLogo.nodes(.lettermark, placement, fonts: fonts)
    let box = try #require(try NCBFLogo.inkBox(of: nodes.compactMap(\.object), canvasWidth: 1600, canvasHeight: 900, fonts: fonts))
    #expect(abs((box.x0 + box.x1) / 2 * 1600 - 640) <= 1)
    #expect(abs((box.y0 + box.y1) / 2 * 900 - 540) <= 1)
    #expect(abs((box.y1 - box.y0) * 900 - (try NCBFLogo.inkHeightPoints(.lettermark, fonts: fonts))) <= 1)
}
