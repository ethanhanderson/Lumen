import AppKit
import Foundation
import os
import Synchronization

/// Launch timing marks: the steps between process start and the first frame on screen (the first frame picture of a page, or the
/// first live frame of a focused scene).
/// Each mark is a signpost event (Instruments, subsystem `org.ncbf.Lumen`, category `Launch`).
/// With `LUMEN_LAUNCH_PROFILE` set, each mark also prints its time since process start to stderr, and
/// with the value `exit` the app quits one second after the first live frame, so a script can repeat runs.
enum LaunchProfile {
    static let isEnabled = ProcessInfo.processInfo.environment["LUMEN_LAUNCH_PROFILE"] != nil
    private static let exitsAfterLiveFrame = ProcessInfo.processInfo.environment["LUMEN_LAUNCH_PROFILE"] == "exit"
    private static let liveFrameSeen = Mutex(false)
    private static let seenSteps = Mutex<Set<String>>([])
    private static let signposter = OSSignposter(subsystem: "org.ncbf.Lumen", category: "Launch")

    /// Wall-clock time the kernel started this process, so the marks include dyld and runtime start.
    private static let processStart: TimeInterval = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 else {
            return Date().timeIntervalSince1970
        }
        let start = info.kp_proc.p_starttime
        return TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000
    }()

    static func mark(_ name: StaticString) {
        signposter.emitEvent(name)
        guard isEnabled else { return }
        let milliseconds = (Date().timeIntervalSince1970 - processStart) * 1000
        FileHandle.standardError.write(Data(String(format: "launch %8.1f ms  %@\n", milliseconds, "\(name)").utf8))
    }

    /// One line of text for the log when `LUMEN_LAUNCH_PROFILE` is set (a frame that rendered, for example). It has no signpost.
    static func note(_ text: @autoclosure () -> String) {
        guard isEnabled else { return }
        let milliseconds = (Date().timeIntervalSince1970 - processStart) * 1000
        FileHandle.standardError.write(Data(String(format: "launch %8.1f ms  %@\n", milliseconds, text()).utf8))
    }

    /// Marks for the AppKit steps of a launch: the app delegate calls and the first window on screen.
    /// Call once in `main()`. It only registers observers.
    static func observeAppKit() {
        let center = NotificationCenter.default
        let steps: [(Notification.Name, StaticString)] = [
            (NSApplication.willFinishLaunchingNotification, "app will finish launching"),
            (NSApplication.didFinishLaunchingNotification, "app did finish launching"),
            (NSWindow.didBecomeKeyNotification, "window became key"),
            (NSWindow.didChangeOcclusionStateNotification, "window occlusion changed")
        ]
        for (name, label) in steps {
            // The observers stay for the life of the process. Each step is marked one time.
            _ = center.addObserver(forName: name, object: nil, queue: nil) { _ in
                let isFirst = seenSteps.withLock { $0.insert("\(label)").inserted }
                if isFirst { mark(label) }
            }
        }
    }

    /// The first frame is on screen: the end of the launch. A page view: the first frame picture. A focused view: the first live frame.
    static func markLiveFrame() {
        // Only the first live frame of the process ends the launch. Later scenes have first frames too.
        let isFirst = liveFrameSeen.withLock { seen -> Bool in
            defer { seen = true }
            return !seen
        }
        guard isFirst else { return }
        mark("live frame")
        guard exitsAfterLiveFrame else { return }
        // Quit like Command-Q, so the store and the socket close; a quit that hangs ends the process after 3 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            AppQuit.requestQuit()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
        }
    }
}
