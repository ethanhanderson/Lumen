import Foundation
import LumenComponents
import XCTest

/// The test copy of the app that every flow drives. `scripts/e2e.sh` builds it with `LUMEN_APP_BUNDLE_ID=org.ncbf.LumenTest`.
///
/// I-APP-E2E-1: a UI test never starts, stops or reads the user's app (`org.ncbf.Lumen`), its store or its defaults.
/// `XCUIApplication.launch()` quits a running app of the same bundle identifier, so `launch()` is the only place that
/// makes an `XCUIApplication`, from the app path that `scripts/e2e.sh` built. `scripts/check-swift-structure.sh` fails on
/// any other `XCUIApplication` initializer in `LumenUITests/` and on the user's bundle identifier there.
enum TestCopy {
    static let bundleIdentifier = "org.ncbf.LumenTest"

    /// The folder of the test stores: the temporary folder of the test runner. The runner runs in an App Sandbox, so it can
    /// connect to a control socket only inside its own container; the app (no sandbox) makes the store folder there.
    static var storeRoot: URL { FileManager.default.temporaryDirectory }

    /// The prefix of a store folder name. `removeStores()` deletes only folders with it.
    static let storePrefix = "L"

    /// The environment variable that holds the path of the test copy. `scripts/e2e.sh` sets `TEST_RUNNER_LUMEN_E2E_APP`, and
    /// xcodebuild passes it to the test runner without the prefix. The store seeds from the libraries in that app bundle.
    static let appPathVariable = "LUMEN_E2E_APP"

    /// Starts the test copy on a new, empty store and waits for the page canvas.
    /// - Requires: `appPathVariable` names an app whose bundle identifier is `bundleIdentifier`. Without it (a run from Xcode
    ///   or not from `scripts/e2e.sh`), the launch throws and starts no app: Launch Services could pick an old copy.
    /// - Ensures: the store folders of earlier launches are gone (`removeStores()`).
    /// - Ensures: the app at that path runs with `LUMEN_STORE` = a new folder in `storeRoot` (`app.testStore`), which the
    ///   launch seeds from the bundled libraries; no window state and no saved canvas view (`canvas.view`) is restored. Its
    ///   window shows `CanvasID.root`.
    /// - Throws: `TestCopyError` when the path is missing or names another app, or when no `CanvasID.root` shows in 30 seconds.
    @MainActor
    static func launch() throws -> XCUIApplication {
        guard let path = ProcessInfo.processInfo.environment[appPathVariable], !path.isEmpty else {
            throw TestCopyError.noAppPath
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let found = Bundle(url: url)?.bundleIdentifier
        guard found == bundleIdentifier else { throw TestCopyError.wrongApp(path: path, bundleIdentifier: found) }
        removeStores()
        // A short name: the app makes no control socket when the socket path is 104 bytes or more (`SceneHost`).
        let store = storeRoot.appendingPathComponent(storePrefix + UUID().uuidString.prefix(4), isDirectory: true)
        let socket = store.appendingPathComponent("control.sock").path
        guard socket.utf8.count < 104 else { throw TestCopyError.longSocketPath(socket) }
        let app = XCUIApplication(url: url)
        app.launchEnvironment["LUMEN_STORE"] = store.path
        // A string in the argument domain hides the stored `canvas.view` data (`PageModel.storedView` reads data only).
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES", "-\(viewDefaultsKey)", ""]
        app.launch()
        // The first launch on a new store imports the libraries before the canvas shows.
        guard app.descendants(matching: .any)[CanvasID.root].waitForExistence(timeout: 30) else {
            quit(app)
            throw TestCopyError.noCanvas
        }
        return app
    }

    /// `PageModel.viewKey` (the app module is not visible here).
    static let viewDefaultsKey = "canvas.view"

    /// Quits the test copy, so that the next flow starts from a launch.
    /// - Ensures: the app process ended. Its store folder stays until the next `launch()` or `removeStores()`.
    @MainActor
    static func quit(_ app: XCUIApplication) {
        app.terminate()
        _ = app.wait(for: .notRunning, timeout: 10)
    }
}

extension TestCopy {
    /// Deletes every store folder that a launch made in `storeRoot`.
    /// - Requires: the test copy of the last flow has quit (`FlowTests.tearDown` quits it).
    static func removeStores() {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: storeRoot.path)) ?? []
        for name in names where name.hasPrefix(storePrefix) && name.count == storePrefix.count + 4 {
            try? manager.removeItem(at: storeRoot.appendingPathComponent(name))
        }
    }
}

extension XCUIApplication {
    /// The store folder that `TestCopy.launch` gave this app.
    var testStore: URL {
        URL(fileURLWithPath: launchEnvironment["LUMEN_STORE"] ?? "", isDirectory: true)
    }
}

enum TestCopyError: Error, CustomStringConvertible {
    case noAppPath
    case wrongApp(path: String, bundleIdentifier: String?)
    case noCanvas
    case longSocketPath(String)

    var description: String {
        switch self {
        case .noAppPath:
            "No test copy: run the flows with scripts/e2e.sh, which sets TEST_RUNNER_\(TestCopy.appPathVariable)."
        case .wrongApp(let path, let found):
            "The app at \(path) has the bundle identifier \(found ?? "none"), not \(TestCopy.bundleIdentifier)."
        case .longSocketPath(let path):
            "The socket path \(path) is 104 bytes or more, so the app would make no control socket."
        case .noCanvas:
            "The test copy showed no \(CanvasID.root) within 30 seconds."
        }
    }
}
