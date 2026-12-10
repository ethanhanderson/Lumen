import AppKit
import LumenComponents
import Synchronization
import SwiftUI

@main
enum LumenMain {
    static func main() {
        if ExportCommand.isInvocation {
            let code = ExportCommand.run()
            fflush(stdout)
            exit(code)
        }
        LaunchProfile.mark("main")
        LaunchProfile.observeAppKit()
        LaunchPipeline.begin()
        LumenSignals.install()
        LumenApp.main()
    }
}

struct LumenApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    /// The saved scenes or the recent files of the File menu.
    @ViewBuilder
    private func sceneItems(group: String, empty: String) -> some View {
        let items = model.items.filter { $0.group == group }
        if items.isEmpty {
            Text(empty)
        } else {
            ForEach(items) { item in
                Button(item.title) { model.open(item) }
            }
        }
    }

    var body: some Scene {
        let _ = LaunchProfile.mark("app scene body")
        WindowGroup {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarLabelStyle(fixed: .iconOnly)
        .commands {
            InspectorCommands()
            CommandGroup(replacing: .newItem) {
                Menu("New Canvas") {
                    Button("Blank") { model.newCanvas(.blank) }
                        .keyboardShortcut("n")
                    Button("Branding Board") { model.newCanvas(.branding) }
                }
                Button("Open…") { model.openPanel() }
                    .keyboardShortcut("o")
                Menu("Open Recent") {
                    sceneItems(group: "Recents", empty: "No Recent Scenes")
                }
                Menu("Saved Scenes") {
                    sceneItems(group: "Saved", empty: "No Saved Scenes")
                }
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save") { model.save() }
                    .keyboardShortcut("s")
                Button("Save As…") { model.saveAs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandGroup(after: .pasteboard) {
                Button("Copy Scene Reference") { model.copyReferenceTarget() }
                    .disabled(model.referenceTarget == nil)
                Divider()
                Button("Duplicate Frame") { model.duplicateSelectedFrame() }
                    .keyboardShortcut("d")
                    .disabled(!model.canDuplicateFrame || model.showExportSheet || model.isExporting)
                // Linked copies (I-APP-LINK-1): a copy on another page or in another design file that follows its source.
                Menu("Link Copy To") {
                    ForEach(model.linkTargetFiles) { file in
                        Menu(file.name) {
                            ForEach(file.pages, id: \.key) { page in
                                Button(page.name) { model.linkSelectedFrame(toPage: page.key) }
                            }
                        }
                    }
                }
                .disabled(!model.canLinkFrame || model.linkTargetFiles.isEmpty || model.showExportSheet || model.isExporting)
                Button("Unlink Frame") { model.unlinkSelectedFrame() }
                    .disabled(model.selectedFrameLink == nil || model.isReadOnly)
                Button("Show Link Source") { model.showLinkSource() }
                    .disabled(model.selectedFrameLink == nil)
                Button("Delete Frame…") { model.requestDeleteSelectedFrame() }
                    // A bare Backspace belongs to the canvas (`PageCanvasNSView`), so a text field keeps it.
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!model.canEditFrame || model.showExportSheet || model.isExporting)
            }
            CommandGroup(after: .sidebar) {
                // Command-1 to Command-9 show the first nine pages of the selected design file, in the order of the page control.
                ForEach(Array(model.designFilePages.prefix(9).enumerated()), id: \.element.id) { index, page in
                    Button(page.title) { model.showDesignFilePage(index) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
                Divider()
                // Return belongs to the canvas (`PageCanvasNSView`), so this item has no key equivalent.
                Button("Focus Frame") { model.focusSelectedFrame() }
                    .disabled(model.selectedFrame == nil)
                Divider()
                Button("Reload Libraries") { model.reloadLibraries() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandGroup(after: .saveItem) {
                Button("Export…") { model.exportFrame(custom: false) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(!model.canExport)
                Button("Custom Export…") { model.exportFrame(custom: true) }
                    .disabled(!model.canExport)
            }
        }
    }
}

/// What the app does before it quits: send the edit that waits to the store. `AppModel.startStore()` sets it.
@MainActor
enum AppQuit {
    static var prepare: (@MainActor () async -> Void)?
    /// One line about what the store does not have yet, for the log of a quit that did not wait for it.
    static var unsaved: (@MainActor () -> String)?
    /// The longest wait of a quit for the store, in seconds.
    static let patience = 3.0

    /// Quits like Command-Q. Call it from any thread, also from a block of the main queue: `terminate` waits in a run loop of its
    /// own for `prepare`, and a block of the main queue that is still running would keep that work from the main queue. So the
    /// call goes through the run loop, not through the queue.
    nonisolated static func requestQuit() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }
}

/// Delays the quit until the store has the last edit (`AppQuit.prepare`), for 3 s at most, then lets it go on. The store and
/// the control socket close in `NSApplication.willTerminateNotification` (`SceneHost.shutdown`).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let prepare = AppQuit.prepare else { return .terminateNow }
        let reply = QuitReply(sender)
        Task {
            await prepare()
            reply.send()
        }
        Task {
            try? await Task.sleep(for: .seconds(AppQuit.patience))
            if reply.send() { NSLog("Lumen: the quit did not wait longer than %.0f s for the store; not saved: %@", AppQuit.patience, AppQuit.unsaved?() ?? "") }
        }
        return .terminateLater
    }
}

/// The one reply to `applicationShouldTerminate`: the first caller sends it, a later one does nothing.
@MainActor
private final class QuitReply {
    private let application: NSApplication
    private var sent = false

    init(_ application: NSApplication) {
        self.application = application
    }

    /// Returns true when this call sent the reply.
    @discardableResult
    func send() -> Bool {
        guard !sent else { return false }
        sent = true
        application.reply(toApplicationShouldTerminate: true)
        return true
    }
}

/// `kill -TERM` quits like Command-Q, so the store closes and the socket file goes away. The signal is ignored by the
/// default action and read by a dispatch source (the way the system allows: no work runs inside a raw signal handler).
/// The source runs on a global queue, so a main thread that hangs cannot keep it from ending the process: if the quit did not
/// end the process within `AppQuit.patience` s plus a margin, the handler removes the socket file and calls `exit`.
enum LumenSignals {
    private static var source: DispatchSourceSignal?
    /// The control socket file, set by `AppModel.startStore()`; nil without a socket.
    private static let socket = Mutex<String?>(nil)

    static func setSocketPath(_ path: String) {
        socket.withLock { $0 = path }
    }

    /// Call once in `main()`, in GUI mode.
    static func install() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            AppQuit.requestQuit()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3.5) {
                if let path = LumenSignals.socket.withLock({ $0 }) { unlink(path) }
                exit(0)
            }
        }
        source.resume()
        self.source = source
    }
}
