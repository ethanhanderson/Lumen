import Foundation
import LumenComponents
import LumenControl
import LumenEdit
import LumenStore
import XCTest

/// One test for each `E2EFlow` case. Each test launches the test copy, drives the UI by the identifiers in
/// `LumenComponents/AccessibilityIDs.swift`, and checks the result with `StoreOracle`.
/// Run them with `scripts/e2e.sh`, never from the Lumen scheme of a normal build (I-APP-E2E-1).
@MainActor
final class FlowTests: XCTestCase {
    private var app: XCUIApplication?

    override func setUp() async throws {
        continueAfterFailure = false
    }

    override func tearDown() async throws {
        if let app {
            add(XCTAttachment(screenshot: app.screenshot()))
            TestCopy.quit(app)
        }
        app = nil
    }

    override class func tearDown() {
        TestCopy.removeStores()
    }

    /// `E2EFlow.launch`.
    func testLaunch() async throws {
        let app = try TestCopy.launch()
        self.app = app
        let oracle = try await StoreOracle.connect(store: app.testStore, timeout: .seconds(30))
        let status = try await oracle.status()
        XCTAssertTrue(status.appRunning)
        XCTAssertTrue(status.storePath.hasPrefix(app.testStore.path), "store \(status.storePath)")
        XCTAssertGreaterThan(status.sceneCount, 0)
        guard case .page = status.view else {
            return XCTFail("After a launch on a fresh store the canvas shows \(String(describing: status.view)), not a page")
        }
    }

    /// `E2EFlow.pageAndFocus`.
    func testPageAndFocus() async throws {
        let app = try TestCopy.launch()
        self.app = app
        let oracle = try await StoreOracle.connect(store: app.testStore, timeout: .seconds(30))
        guard case .page(let start)? = try await oracle.status().view else { return XCTFail("The launch shows no page") }
        let pages = try await oracle.pages()
        let library = try XCTUnwrap(pages.first { $0.key == start }?.library, "page \(start) is not in the store")
        guard let next = pages.first(where: { $0.library == library && $0.key != start && $0.frameCount > 0 }) else {
            throw XCTSkip("The design file of \(start) has no second page with a frame")
        }

        let picker = element(CanvasID.pagePicker, in: app)
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "no page picker")
        pick(next.name, in: picker, app: app)
        try await oracle.waitForView(.page(next.key))

        // A frame of the new page, by its scene: an element of the old page can still be in the tree for a moment.
        let category = String(next.key.split(separator: "/").last ?? "")
        let found = try await oracle.scenes(SceneQuery(library: library, category: category, limit: 1))
        let scene = try XCTUnwrap(found.first, "page \(next.key) has no scene")
        let ref = scene.ref
        let frame = element(CanvasID.frame(ref.description), in: app)
        XCTAssertTrue(frame.waitForExistence(timeout: 5), "no frame for \(ref) on page \(next.key)")
        frame.doubleClick()
        try await oracle.waitForView(.focused(page: next.key, sceneID: ref.scene))

        element(CanvasID.back, in: app).click()
        try await oracle.waitForView(.page(next.key))
    }

    /// `E2EFlow.editAndUndo`.
    func testEditAndUndo() async throws {
        let app = try TestCopy.launch()
        self.app = app
        let oracle = try await StoreOracle.connect(store: app.testStore, timeout: .seconds(30))
        let choice = try await makeKeyedVideoScene(oracle)
        let ref = choice.scene.ref
        let page = "\(ref.library)/\(choice.scene.categoryID)"
        try await oracle.showPage(page)
        try await oracle.waitForView(.page(page))

        let frame = element(CanvasID.frame(ref.description), in: app)
        XCTAssertTrue(frame.waitForExistence(timeout: 5), "no frame for \(ref)")
        let pageWidth = app.windows.firstMatch.frame.width
        frame.doubleClick()
        try await oracle.waitForView(.focused(page: page, sceneID: ref.scene))
        let base = try await oracle.head(ref)

        let key = element(TimelineID.key(target: choice.target, time: choice.key.t), in: app)
        XCTAssertTrue(key.waitForExistence(timeout: 10), "no timeline key \(choice.target) at \(choice.key.t)")
        click(key)
        let field = element(KeyframeID.value, in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the keyframe form did not open")
        // The timeline and the inspector fit in the window: opening them must not widen it past the edge of its display.
        let editorWidth = app.windows.firstMatch.frame.width
        guard editorWidth == pageWidth else { throw FlowError.widened(from: pageWidth, to: editorWidth) }
        try requireHittable(field)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        // Half the value (or 0.5 near 0) stays inside the range of a prop that a key can drive. The runner and the app run as
        // the same user, so the runner's locale writes the number as the field parses it.
        let value = abs(choice.key.v) < 0.01 ? 0.5 : choice.key.v / 2
        field.typeText(value.formatted(.number.precision(.fractionLength(0...4)).grouping(.never)) + "\r")

        let edited = try await oracle.waitForRevision(of: ref, after: base.revision)
        XCTAssertEqual(edited.author, .user)
        XCTAssertNotEqual(edited.digest, base.digest)

        // The keyboard focus leaves the text field, so Cmd-Z reaches the Edit menu step and not the text undo of the field.
        click(key)
        app.typeKey("z", modifierFlags: .command)
        let undone = try await oracle.waitForRevision(of: ref, after: edited.revision)
        XCTAssertEqual(undone.digest, base.digest, "Cmd-Z did not restore the scene of revision \(base.revision)")
    }

    // MARK: Helpers

    /// Clicks a timeline key 3 points right of its center: a key at time 0 sits on the left edge of the track area, and a
    /// click within 9 points of a key selects it (`TimelineGeometry.keyTime`).
    private func click(_ key: XCUIElement) {
        key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: 3, dy: 0)).click()
    }

    /// A click on an element with no hit point fails inside XCUIAutomation, and in these async tests that click never
    /// returns: the test then waits until its time limit. So the test checks the element first and throws.
    private func requireHittable(_ element: XCUIElement) throws {
        guard element.isHittable else { throw FlowError.notHittable(element.identifier, element.frame) }
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// Picks a page by name: a segmented picker shows a segment for each page, a menu picker shows a menu.
    private func pick(_ name: String, in picker: XCUIElement, app: XCUIApplication) {
        if picker.elementType == .popUpButton || picker.elementType == .menuButton {
            picker.click()
            app.menuItems[name].click()
        } else {
            picker.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR title == %@", name, name)).firstMatch.click()
        }
    }

    /// Creates a video scene with one keyed track in the first page of the store, and returns its first key. Only a video
    /// scene shows the timeline (`VideoEditorLayout`), and the shipped libraries have no video scene with keys.
    private func makeKeyedVideoScene(_ oracle: StoreOracle) async throws -> (scene: SceneSummary, target: String, key: TimelineKey) {
        let pages = try await oracle.pages()
        let page = try XCTUnwrap(pages.first, "the store has no page")
        let parts = page.key.split(separator: "/").map(String.init)
        var canvas = CanvasSettings(width: 1920, height: 1080)
        canvas.durationSeconds = 2
        let target = "root.opacity"
        let keys = [TimelineKey(t: 0, v: 1), TimelineKey(t: 1, v: 0.5)]
        let spec = CreateScene(library: parts[0], category: parts[1], id: "e2e-edit-undo", name: "E2E edit and undo",
                               from: .blank(width: 1920, height: 1080, kind: .video),
                               ops: [.setCanvas(canvas), .setTrack(target: target, track: TimelineTrack(target: target, keys: keys))])
        let scene = try await oracle.create(spec)
        return (scene, target, keys[0])
    }
}

enum FlowError: Error, CustomStringConvertible {
    case notHittable(String, CGRect)
    case widened(from: CGFloat, to: CGFloat)

    var description: String {
        switch self {
        case .notHittable(let identifier, let frame):
            "\(identifier) at \(frame) has no hit point: it is off the window, off its display or covered."
        case .widened(let from, let to):
            "The video editor widened the window from \(from) to \(to) points: a panel asks for more width than the window has."
        }
    }
}
