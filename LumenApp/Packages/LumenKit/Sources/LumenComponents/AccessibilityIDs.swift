import Foundation

// The accessibility identifiers of the app views. The app target sets them, and the UI tests (`UITests/`) find each view
// by them. They live in this package so that both targets compile against one list: a UI test cannot import the app module.
// I-APP-E2E-2: a view that a flow of `E2EFlow` uses gets its identifier from these enums, never from a string literal.

/// The page canvas.
public enum CanvasID {
    public static let root = "canvas.root"
    public static let pagePicker = "canvas.pagePicker"
    public static let back = "canvas.back"

    /// `canvas.frame.<library>/<scene>`.
    /// - Requires: `address` is a two-part scene address, `<library id>/<scene id>` (I-APP-DB-4).
    public static func frame(_ address: String) -> String {
        "canvas.frame.\(address)"
    }
}

/// The keyframe timeline of a focused video scene.
public enum TimelineID {
    /// `timeline.key.<target>@<time>`: one key of one track. `time` prints with 3 decimals, so a test can name a key by
    /// the time in the scene file.
    /// - Requires: `target` is a timeline target of the scene (`<node id>.<prop>`).
    public static func key(target: String, time: Double) -> String {
        // `String(format:)` with no locale writes a "." decimal point on every system.
        "timeline.key.\(target)@" + String(format: "%.3f", time)
    }
}

/// The form of the selected keyframe (`KeyframeInspector`).
public enum KeyframeID {
    public static let time = "keyframe.time"
    public static let value = "keyframe.value"
    public static let ease = "keyframe.ease"
}
