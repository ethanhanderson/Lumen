import LumenComponents
import SwiftUI

/// The selected keyframe of the timeline: its time, value and ease, with a curve editor for bezier eases.
struct KeyframeInspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let selection = model.timelineSelection
        if let target = selection.target, let time = selection.keyTime,
           let key = model.document.timeline?.track(for: target)?.keys?.first(where: { abs($0.t - time) <= 1e-6 }) {
            KeyframeForm(target: target, key: key)
        } else {
            ContentUnavailableView("No Keyframe", systemImage: "diamond",
                                   description: Text("Select a key in the timeline."))
        }
    }
}

private struct KeyframeForm: View {
    @Environment(AppModel.self) private var model
    var target: String
    var key: TimelineKey

    var body: some View {
        Form {
            Section("Keyframe") {
                LabeledContent("Target") {
                    Text(TrackLabels.target(target, prefix: TimelineGeometry.nodePrefix(model.document.timeline)))
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .help(target)
                }
                TextField("Time", value: timeBinding, format: .number.precision(.fractionLength(0...3)))
                    .accessibilityIdentifier(KeyframeID.time)
                TextField("Value", value: valueBinding, format: .number.precision(.fractionLength(0...4)))
                    .accessibilityIdentifier(KeyframeID.value)
                Picker("Ease", selection: easeBinding) {
                    ForEach(TimelineKey.Ease.allCases, id: \.self) { ease in
                        Text(Self.easeName(ease)).tag(ease)
                    }
                }
                .accessibilityIdentifier(KeyframeID.ease)
            }
            if key.ease == .bezier {
                Section("Curve") {
                    BezierEditor(points: bezierBinding)
                        .frame(height: 220)
                    BezierPresets(apply: { bezierBinding.wrappedValue = $0 })
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The raw value is a single lower-case word or camelCase, so the label splits at the humps.
    private static func easeName(_ ease: TimelineKey.Ease) -> String {
        TrackLabels.componentType(String(ease.rawValue.prefix(1).uppercased() + ease.rawValue.dropFirst()))
    }

    private var timeBinding: Binding<Double> {
        Binding(
            get: { key.t },
            set: { newTime in
                let time = max(0, newTime)
                model.editTimeline { $0.moveKey(target: target, from: key.t, to: time) }
                model.timelineSelection.keyTime = time
            }
        )
    }

    private var valueBinding: Binding<Double> {
        Binding(
            get: { key.v },
            set: { value in
                model.editTimeline { timeline in
                    timeline.setKey(target: target, t: key.t, v: value, ease: key.ease)
                    // `setKey` writes the ease only, so the curve is set again.
                    timeline.setEase(target: target, at: key.t, ease: key.ease, bezier: key.bezier)
                }
            }
        )
    }

    private var easeBinding: Binding<TimelineKey.Ease> {
        Binding(
            get: { key.ease ?? .linear },
            set: { ease in
                let curve = ease == .bezier ? (key.bezier ?? BezierEditor.defaultPoints) : nil
                model.editTimeline { $0.setEase(target: target, at: key.t, ease: ease, bezier: curve) }
            }
        )
    }

    private var bezierBinding: Binding<[Double]> {
        Binding(
            get: { validPoints(key.bezier) },
            set: { points in
                model.editTimeline { $0.setEase(target: target, at: key.t, ease: .bezier, bezier: points) }
            }
        )
    }

    private func validPoints(_ points: [Double]?) -> [Double] {
        guard let points, points.count == 4 else { return BezierEditor.defaultPoints }
        return points
    }
}

private struct BezierPresets: View {
    var apply: ([Double]) -> Void

    private static let presets: [(name: String, points: [Double])] = [
        ("Ease", [0.25, 0.1, 0.25, 1]),
        ("Ease In", [0.42, 0, 1, 1]),
        ("Ease Out", [0, 0, 0.58, 1]),
        ("Ease In Out", [0.42, 0, 0.58, 1]),
        ("Easy Ease", [0.33, 0, 0.67, 1])
    ]

    var body: some View {
        Menu("Presets") {
            ForEach(Self.presets, id: \.name) { preset in
                Button(preset.name) { apply(preset.points) }
            }
        }
    }
}

/// A square editor for a CSS cubic-bezier. The start is at the lower left and the end at the upper right.
/// x of each handle stays in 0...1 and y in -0.5...1.5, so the curve can overshoot.
private struct BezierEditor: View {
    static let defaultPoints = [0.25, 0.1, 0.25, 1.0]
    private static let yRange = -0.5...1.5

    @Binding var points: [Double]
    @State private var activeHandle: Int?

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            Canvas { context, size in
                draw(context, side: min(size.width, size.height))
            }
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .gesture(dragGesture(side: side))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityLabel("Bezier curve")
        .accessibilityValue(points.map { String(format: "%.2f", $0) }.joined(separator: ", "))
    }

    private func screen(_ x: Double, _ y: Double, side: Double) -> CGPoint {
        let unit = (y - Self.yRange.lowerBound) / (Self.yRange.upperBound - Self.yRange.lowerBound)
        return CGPoint(x: x * side, y: (1 - unit) * side)
    }

    private func draw(_ context: GraphicsContext, side: Double) {
        let frame = CGRect(x: 0, y: 0, width: side, height: side)
        context.fill(Path(frame), with: .color(.secondary.opacity(0.08)))
        // The 0 and 1 lines of value and time.
        var grid = Path()
        for level in [0.0, 1.0] {
            let y = screen(0, level, side: side).y
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: side, y: y))
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.4)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        let start = screen(0, 0, side: side), end = screen(1, 1, side: side)
        let first = screen(points[0], points[1], side: side), second = screen(points[2], points[3], side: side)
        var arms = Path()
        arms.move(to: start)
        arms.addLine(to: first)
        arms.move(to: end)
        arms.addLine(to: second)
        context.stroke(arms, with: .color(.secondary), lineWidth: 1)
        var curve = Path()
        curve.move(to: start)
        curve.addCurve(to: end, control1: first, control2: second)
        context.stroke(curve, with: .color(.accentColor), lineWidth: 2.5)
        for handle in [first, second] {
            let dot = Path(ellipseIn: CGRect(x: handle.x - 6, y: handle.y - 6, width: 12, height: 12))
            context.fill(dot, with: .color(.yellow))
            context.stroke(dot, with: .color(.black.opacity(0.6)), lineWidth: 1)
        }
    }

    private func dragGesture(side: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if activeHandle == nil { activeHandle = nearestHandle(to: value.startLocation, side: side) }
                guard let handle = activeHandle, side > 0 else { return }
                let x = min(1, max(0, value.location.x / side))
                let unit = 1 - value.location.y / side
                let y = Self.yRange.lowerBound + unit * (Self.yRange.upperBound - Self.yRange.lowerBound)
                var next = points
                next[handle * 2] = x
                next[handle * 2 + 1] = min(Self.yRange.upperBound, max(Self.yRange.lowerBound, y))
                if next != points { points = next }
            }
            .onEnded { _ in activeHandle = nil }
    }

    private func nearestHandle(to point: CGPoint, side: Double) -> Int {
        let first = screen(points[0], points[1], side: side), second = screen(points[2], points[3], side: side)
        let d1 = hypot(first.x - point.x, first.y - point.y), d2 = hypot(second.x - point.x, second.y - point.y)
        return d1 <= d2 ? 0 : 1
    }
}
