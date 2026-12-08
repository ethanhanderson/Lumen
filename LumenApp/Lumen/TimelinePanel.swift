import AppKit
import LumenComponents
import struct LumenEngine.AudioAnalysis
import Observation
import SwiftUI

/// One line of the track list: a node header or one animated prop.
struct TimelineRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case group(String)
        case track(String)
    }

    var id: String
    var kind: Kind
}

/// Sizes and pure helpers of the timeline panel.
enum TimelineGeometry {
    /// The one row height. Drawing, labels and the hit test read it, so they stay in step.
    static let rowHeight = 28.0
    static let rulerHeight = 30.0
    static let waveformHeight = 44.0
    static let labelWidth = 220.0
    /// Width of one drawn tile. Only the tiles in view exist.
    static let tileWidth = 1024.0
    /// Seconds per point. Small is zoomed in.
    static let zoomRange = 0.004...5.0
    private static let tickSteps = [0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]

    static func nodeID(of target: String) -> String {
        target.split(separator: ".", maxSplits: 1).first.map(String.init) ?? target
    }

    static func propPath(of target: String) -> String {
        guard let dot = target.firstIndex(of: ".") else { return target }
        return String(target[target.index(after: dot)...])
    }

    /// Tracks grouped by node, in file order. A collapsed node shows only its header.
    static func rows(_ timeline: SceneTimeline?, collapsed: Set<String>) -> [TimelineRow] {
        var order: [String] = []
        var targets: [String: [String]] = [:]
        for track in timeline?.tracks ?? [] {
            let node = nodeID(of: track.target)
            if targets[node] == nil { order.append(node) }
            targets[node, default: []].append(track.target)
        }
        var rows: [TimelineRow] = []
        for node in order {
            rows.append(TimelineRow(id: "g:\(node)", kind: .group(node)))
            guard !collapsed.contains(node) else { continue }
            rows += (targets[node] ?? []).map { TimelineRow(id: "t:\($0)", kind: .track($0)) }
        }
        return rows
    }

    /// Every key time of the tracks of `node`, sorted, with duplicates within 1e-6 s merged. A group
    /// row draws these as summary keys, so a collapsed node still shows where it changes.
    /// - Ensures: summary keys are drawn only; a press on a group row selects nothing and moves no key.
    static func summaryKeyTimes(of node: String, in timeline: SceneTimeline?) -> [Double] {
        let times = (timeline?.tracks ?? [])
            .filter { nodeID(of: $0.target) == node }
            .flatMap { ($0.keys ?? []).map(\.t) }
            .sorted()
        var merged: [Double] = []
        for time in times where merged.last.map({ time - $0 > 1e-6 }) ?? true {
            merged.append(time)
        }
        return merged
    }

    /// The prefix that every animated node id shares. Labels drop it, so `sv-mark-0` reads "Mark 0".
    static func nodePrefix(_ timeline: SceneTimeline?) -> String {
        var seen = Set<String>()
        let ids = (timeline?.tracks ?? []).map { nodeID(of: $0.target) }.filter { seen.insert($0).inserted }
        return TrackLabels.sharedPrefix(of: ids)
    }

    static func snapped(_ time: Double, fps: Double, enabled: Bool) -> Double {
        enabled && fps > 0 ? (time * fps).rounded() / fps : time
    }

    static func clampedZoom(_ secondsPerPoint: Double) -> Double {
        min(zoomRange.upperBound, max(zoomRange.lowerBound, secondsPerPoint))
    }

    /// The smallest tick step that leaves 80 points between two labels.
    static func tickStep(secondsPerPoint: Double) -> Double {
        tickSteps.first { $0 / secondsPerPoint >= 80 } ?? 3600
    }

    /// The track target on the row at `y`, or nil on a node header or below the rows.
    static func target(atY y: Double, in rows: [TimelineRow]) -> String? {
        let index = Int(y / rowHeight)
        guard y >= 0, rows.indices.contains(index), case .track(let target) = rows[index].kind else { return nil }
        return target
    }

    /// The time of the key of `target` within 9 points (the selected key radius plus 1) of `x`, or nil.
    static func keyTime(of target: String, nearX x: Double, in timeline: SceneTimeline?, secondsPerPoint: Double) -> Double? {
        let keys = timeline?.track(for: target)?.keys ?? []
        let near = keys.filter { abs($0.t / secondsPerPoint - x) <= 9 }
        return near.min { abs($0.t / secondsPerPoint - x) < abs($1.t / secondsPerPoint - x) }?.t
    }
}

/// Scroll position and size of the track area. Only the playhead and the label column read it, so a
/// scroll does not rebuild the panel.
@MainActor @Observable
private final class TimelineViewport {
    var scrollX = 0.0
    var width = 0.0
}

// MARK: Drawing

/// Canvas drawing for one tile. Each function draws only what falls inside the tile.
private enum TimelinePainter {
    static func ruler(_ context: GraphicsContext, size: CGSize, x0: Double, secondsPerPoint: Double, markers: [TimelineMarker]) {
        let step = TimelineGeometry.tickStep(secondsPerPoint: secondsPerPoint)
        let minor = step / 5
        var ticks = Path()
        var index = max(0, Int((x0 * secondsPerPoint / minor).rounded(.down)))
        while Double(index) * minor / secondsPerPoint - x0 <= size.width + 1 {
            let time = Double(index) * minor
            let x = time / secondsPerPoint - x0
            let major = index % 5 == 0
            ticks.move(to: CGPoint(x: x, y: size.height - (major ? 12 : 5)))
            ticks.addLine(to: CGPoint(x: x, y: size.height))
            if major {
                let label = Text(verbatim: Timecode.ruler(time, step: step))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                context.draw(label, at: CGPoint(x: x + 3, y: 2), anchor: .topLeading)
            }
            index += 1
        }
        context.stroke(ticks, with: .color(.secondary.opacity(0.4)), lineWidth: 1)
        drawMarkers(context, size: size, x0: x0, secondsPerPoint: secondsPerPoint, markers: markers)
    }

    private static func drawMarkers(_ context: GraphicsContext, size: CGSize, x0: Double, secondsPerPoint: Double, markers: [TimelineMarker]) {
        let sorted = markers.sorted { $0.t < $1.t }
        for (index, marker) in sorted.enumerated() {
            let x = marker.t / secondsPerPoint - x0
            // A name may reach over the edge of the next tile.
            guard x > -200, x < size.width + 8 else { continue }
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(line, with: .color(.orange), lineWidth: 1)
            let nextX = index + 1 < sorted.count ? sorted[index + 1].t / secondsPerPoint - x0 : .infinity
            drawMarkerName(context, name: marker.name, x: x, room: nextX - x - 4, height: size.height)
        }
    }

    /// The name sits in a tinted capsule, so it stays readable over ticks and tick labels. A name that
    /// does not fit before the next marker is not drawn, so names never overlap; zoom in to see it.
    private static func drawMarkerName(_ context: GraphicsContext, name: String, x: Double, room: Double, height: Double) {
        let text = context.resolve(Text(verbatim: name).font(.caption2).foregroundStyle(Color.orange))
        let textSize = text.measure(in: CGSize(width: 400, height: 20))
        guard textSize.width + 13 <= room else { return }
        let pill = CGRect(x: x + 3, y: height - textSize.height - 3, width: textSize.width + 10, height: textSize.height + 1)
        context.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2), with: .color(.orange.opacity(0.22)))
        context.draw(text, at: CGPoint(x: pill.minX + 5, y: pill.midY), anchor: .leading)
    }

    /// One bar for each point column; the bar is the loudest analysis frame of that column.
    static func waveform(_ context: GraphicsContext, size: CGSize, x0: Double, secondsPerPoint: Double, analysis: AudioAnalysis?) {
        guard let analysis, analysis.frameCount > 0 else { return }
        var bars = Path()
        var x = 0.0
        while x < size.width {
            let level = peak(analysis, from: (x0 + x) * secondsPerPoint, to: (x0 + x + 1) * secondsPerPoint)
            if level > 0 {
                let height = max(1, level.squareRoot() * size.height * 0.9)
                bars.addRect(CGRect(x: x, y: (size.height - height) / 2, width: 1, height: height))
            }
            x += 1
        }
        context.fill(bars, with: .color(.accentColor.opacity(0.7)))
    }

    private static func peak(_ analysis: AudioAnalysis, from start: Double, to end: Double) -> Double {
        let first = Int(start * analysis.frameRate)
        guard first >= 0, first < analysis.frameCount else { return 0 }
        let last = min(max(first, Int(end * analysis.frameRate)), analysis.frameCount - 1)
        // At most about 8 samples for each column, so a 60 minute file stays cheap.
        let stride = max(1, (last - first) / 8)
        var loudest: Float = 0
        var index = first
        while index <= last {
            loudest = max(loudest, analysis.levels[index])
            index += stride
        }
        return Double(loudest)
    }

    struct RowsInput {
        var rows: [TimelineRow]
        var timeline: SceneTimeline?
        var selectedTarget: String?
        var selectedKey: Double?
        var x0: Double
        var secondsPerPoint: Double
    }

    static func rows(_ context: GraphicsContext, size: CGSize, input: RowsInput) {
        let height = TimelineGeometry.rowHeight
        for (index, row) in input.rows.enumerated() {
            let band = CGRect(x: 0, y: Double(index) * height, width: size.width, height: height)
            switch row.kind {
            case .group(let node):
                drawGroup(context, node: node, band: band, separator: index > 0, input: input)
            case .track(let target):
                drawTrackRow(context, target: target, band: band, input: input)
            }
        }
    }

    /// A group row is a quiet band. Its hollow summary keys are drawn only and are never hit.
    private static func drawGroup(_ context: GraphicsContext, node: String, band: CGRect, separator: Bool, input: RowsInput) {
        context.fill(Path(band), with: .color(.secondary.opacity(0.10)))
        if separator {
            context.fill(Path(CGRect(x: 0, y: band.minY, width: band.width, height: 0.5)), with: .color(.secondary.opacity(0.35)))
        }
        for time in TimelineGeometry.summaryKeyTimes(of: node, in: input.timeline) {
            let x = time / input.secondsPerPoint - input.x0
            guard x > -8, x < band.width + 8 else { continue }
            let shape = keyPath(ease: nil, center: CGPoint(x: x, y: band.midY), radius: 4)
            context.stroke(shape, with: .color(.secondary), lineWidth: 1)
        }
    }

    private static func drawTrackRow(_ context: GraphicsContext, target: String, band: CGRect, input: RowsInput) {
        if target == input.selectedTarget {
            context.fill(Path(band), with: .color(.accentColor.opacity(0.12)))
        }
        guard let track = input.timeline?.track(for: target) else { return }
        drawTrack(context, track: track, midY: band.midY, width: band.width, input: input)
    }

    private static func drawTrack(_ context: GraphicsContext, track: TimelineTrack, midY: Double, width: Double, input: RowsInput) {
        if track.audio != nil {
            let band = CGRect(x: 0, y: midY - 7, width: width, height: 14)
            context.fill(Path(band), with: .color(.green.opacity(0.14)))
        }
        if track.wave != nil {
            var wave = Path()
            for step in stride(from: 0.0, through: width, by: 3) {
                let point = CGPoint(x: step, y: midY + sin((input.x0 + step) * 0.35) * 5)
                if step == 0 { wave.move(to: point) } else { wave.addLine(to: point) }
            }
            context.stroke(wave, with: .color(.teal), lineWidth: 1.2)
        }
        let keys = track.keys ?? []
        drawSpans(context, keys: keys, midY: midY, width: width, input: input)
        for key in keys {
            let x = key.t / input.secondsPerPoint - input.x0
            guard x > -10, x < width + 10 else { continue }
            let selected = track.target == input.selectedTarget && input.selectedKey.map { abs($0 - key.t) < 1e-6 } == true
            drawKey(context, key: key, center: CGPoint(x: x, y: midY), selected: selected)
        }
    }

    /// A bar between two keys shows that the value changes. A dashed line shows that it stays, or
    /// that the left key holds. A bar reaches at most 8 points over the tile edge, so it stays cheap.
    private static func drawSpans(_ context: GraphicsContext, keys: [TimelineKey], midY: Double, width: Double, input: RowsInput) {
        var bars = Path()
        var dashes = Path()
        for (left, right) in zip(keys, keys.dropFirst()) {
            let x1 = left.t / input.secondsPerPoint - input.x0
            let x2 = right.t / input.secondsPerPoint - input.x0
            guard x2 >= -8, x1 <= width + 8 else { continue }
            let start = max(x1, -8), end = min(x2, width + 8)
            if left.ease == .hold || abs(left.v - right.v) < 1e-9 {
                dashes.move(to: CGPoint(x: start, y: midY))
                dashes.addLine(to: CGPoint(x: end, y: midY))
            } else {
                bars.addRoundedRect(in: CGRect(x: start, y: midY - 3, width: end - start, height: 6), cornerSize: CGSize(width: 3, height: 3))
            }
        }
        context.fill(bars, with: .color(.accentColor.opacity(0.25)))
        context.stroke(dashes, with: .color(.secondary.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    private static func drawKey(_ context: GraphicsContext, key: TimelineKey, center: CGPoint, selected: Bool) {
        let shape = keyPath(ease: key.ease, center: center, radius: selected ? 8 : 6.5)
        if selected {
            context.fill(shape, with: .color(.primary))
            context.stroke(shape, with: .color(.accentColor), lineWidth: 2)
        } else {
            context.fill(shape, with: .color(.accentColor))
            context.stroke(shape, with: .color(.primary.opacity(0.35)), lineWidth: 1)
        }
        let ease = key.ease ?? .linear
        if ease != .linear, ease != .hold {
            let dot = Path(ellipseIn: CGRect(x: center.x - 1.8, y: center.y - 1.8, width: 3.6, height: 3.6))
            context.fill(dot, with: .color(selected ? .accentColor : .white.opacity(0.9)))
        }
    }

    /// The outline of a key. The ease is a second cue, after the fill: linear is a diamond, hold is a
    /// square, and bezier or any other ease is a diamond with an inner dot (drawn by `drawKey`).
    static func keyPath(ease: TimelineKey.Ease?, center: CGPoint, radius r: Double) -> Path {
        var path = Path()
        if ease == .hold {
            path.addRect(CGRect(x: center.x - r * 0.8, y: center.y - r * 0.8, width: r * 1.6, height: r * 1.6))
        } else {
            path.addLines([CGPoint(x: center.x, y: center.y - r), CGPoint(x: center.x + r, y: center.y),
                           CGPoint(x: center.x, y: center.y + r), CGPoint(x: center.x - r, y: center.y)])
            path.closeSubpath()
        }
        return path
    }
}

// MARK: Tiles

/// A row of fixed-width tiles. The lazy stack builds only the tiles in view, so a 60 minute timeline
/// never draws one huge canvas.
private struct TileStrip<Tile: View>: View {
    var contentWidth: Double
    var tile: (_ x0: Double) -> Tile

    var body: some View {
        let tileWidth = TimelineGeometry.tileWidth
        let count = max(1, Int((contentWidth / tileWidth).rounded(.up)))
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let x0 = Double(index) * tileWidth
                tile(x0).frame(width: max(1, min(tileWidth, contentWidth - x0)))
            }
        }
        .frame(width: contentWidth, alignment: .leading)
    }
}

private struct HeaderTile: View {
    var x0: Double
    var secondsPerPoint: Double
    var markers: [TimelineMarker]
    var analysis: AudioAnalysis?

    var body: some View {
        VStack(spacing: 0) {
            Canvas { context, size in
                TimelinePainter.ruler(context, size: size, x0: x0, secondsPerPoint: secondsPerPoint, markers: markers)
            }
            .frame(height: TimelineGeometry.rulerHeight)
            Canvas { context, size in
                TimelinePainter.waveform(context, size: size, x0: x0, secondsPerPoint: secondsPerPoint, analysis: analysis)
            }
            .frame(height: TimelineGeometry.waveformHeight)
        }
        .background(.background)
    }
}

/// The ruler and the waveform lane. They do not scroll vertically; the strip shows the tiles for the
/// horizontal scroll position of the track area, so no second scroll view has to stay in step.
private struct HeaderStrip: View {
    var viewport: TimelineViewport
    var secondsPerPoint: Double
    var contentWidth: Double
    var markers: [TimelineMarker]
    var analysis: AudioAnalysis?
    var onScrub: (_ time: Double) -> Void

    var body: some View {
        let tileWidth = TimelineGeometry.tileWidth
        let scrollX = max(0, viewport.scrollX)
        let first = Int(scrollX / tileWidth)
        let last = max(first, Int((scrollX + max(viewport.width, 1)) / tileWidth))
        let lastTile = max(0, Int((contentWidth / tileWidth).rounded(.up)) - 1)
        ZStack(alignment: .topLeading) {
            ForEach(first...max(first, min(last, lastTile)), id: \.self) { index in
                HeaderTile(x0: Double(index) * tileWidth, secondsPerPoint: secondsPerPoint, markers: markers, analysis: analysis)
                    .frame(width: tileWidth)
                    .offset(x: Double(index) * tileWidth - viewport.scrollX)
            }
        }
        // minWidth 0: without it the strip takes the 1024-point width of a tile as its minimum, and the window grows to
        // fit the timeline when the inspector opens.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .frame(height: TimelineGeometry.rulerHeight + TimelineGeometry.waveformHeight, alignment: .top)
        .clipped()
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0).onChanged { value in
                onScrub((value.location.x + viewport.scrollX) * secondsPerPoint)
            }
        )
    }
}

private struct RowsTile: View {
    var input: TimelinePainter.RowsInput

    var body: some View {
        Canvas { context, size in
            TimelinePainter.rows(context, size: size, input: input)
        }
        .frame(height: Double(input.rows.count) * TimelineGeometry.rowHeight)
    }
}

/// One accessibility element for each key of a track row, where `TimelinePainter` draws it. The tiles draw keys as pixels, so
/// without these elements VoiceOver and the UI tests (`TimelineID.key`, I-APP-E2E-2) cannot find a key. They take no clicks:
/// a click goes to the gesture overlay above them, as it does for a user.
private struct KeyAccessibilityLayer: View {
    var rows: [TimelineRow]
    var timeline: SceneTimeline?
    var secondsPerPoint: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if case .track(let target) = row.kind {
                    ForEach(timeline?.track(for: target)?.keys ?? [], id: \.t) { key in
                        Color.clear
                            .frame(width: 14, height: 14)
                            .accessibilityElement()
                            .accessibilityLabel("Key at \(key.t.formatted()) s, value \(key.v.formatted())")
                            .accessibilityIdentifier(TimelineID.key(target: target, time: key.t))
                            .position(x: key.t / secondsPerPoint, y: (Double(index) + 0.5) * TimelineGeometry.rowHeight)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

// MARK: Labels

private struct TrackLabelColumn: View {
    var rows: [TimelineRow]
    var timeline: SceneTimeline?
    var prefix: String
    var componentTypes: [String: String]
    var selectedTarget: String?
    @Binding var collapsed: Set<String>
    var onSelect: (String) -> Void
    var onAddKey: (String) -> Void
    /// The row under the pointer. Only that row and the selected row show the Add Key button.
    @State private var hovered: String?

    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                label(row, first: row.id == rows.first?.id)
                    .frame(height: TimelineGeometry.rowHeight)
            }
        }
        .frame(width: TimelineGeometry.labelWidth, alignment: .topLeading)
    }

    @ViewBuilder
    private func label(_ row: TimelineRow, first: Bool) -> some View {
        switch row.kind {
        case .group(let node):
            groupLabel(node, first: first)
        case .track(let target):
            trackLabel(target)
        }
    }

    private func groupLabel(_ node: String, first: Bool) -> some View {
        let name = TrackLabels.node(id: node, prefix: prefix)
        let isCollapsed = collapsed.contains(node)
        return Button {
            if isCollapsed { collapsed.remove(node) } else { collapsed.insert(node) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2)
                    .frame(width: 12)
                Text(name).font(.callout.weight(.semibold)).lineLimit(1)
                if let type = componentTypes[node] {
                    Text(TrackLabels.componentType(type)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(maxHeight: .infinity)
            .background(Color.secondary.opacity(0.10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) {
            if !first { Rectangle().fill(Color.secondary.opacity(0.35)).frame(height: 0.5) }
        }
        .help(node)
        .accessibilityLabel("\(name), \(isCollapsed ? "collapsed" : "expanded")")
    }

    private func trackLabel(_ target: String) -> some View {
        let track = timeline?.track(for: target)
        let selected = target == selectedTarget
        return HStack(spacing: 4) {
            Text(TrackLabels.property(TimelineGeometry.propPath(of: target)))
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(target)
            if track?.audio != nil {
                Image(systemName: "speaker.wave.2.fill").font(.caption2).foregroundStyle(.green)
                    .help("Driven by the audio")
            }
            if track?.wave != nil {
                Image(systemName: "waveform.path").font(.caption2).foregroundStyle(.teal)
                    .help("Driven by a wave")
            }
            Spacer(minLength: 0)
            if selected || hovered == target {
                Button("Add Key", systemImage: "plus") { onAddKey(target) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Add a key at the playhead")
            }
        }
        .padding(.leading, 22)
        .padding(.trailing, 6)
        .frame(maxHeight: .infinity)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(target) }
        .onHover { inside in
            if inside { hovered = target } else if hovered == target { hovered = nil }
        }
    }
}

// MARK: Playhead

/// The playhead line. Its own view, so the 30 Hz time tick redraws only this and does not rebuild the panel.
private struct PlayheadOverlay: View {
    @Environment(AppModel.self) private var model
    var viewport: TimelineViewport
    var secondsPerPoint: Double
    @Binding var position: ScrollPosition

    var body: some View {
        let time = model.playback.currentTime
        let x = time / secondsPerPoint - viewport.scrollX
        Canvas { context, size in
            guard x >= -6, x <= size.width + 6 else { return }
            var line = Path()
            line.move(to: CGPoint(x: x, y: 0))
            line.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(line, with: .color(.red), lineWidth: 1.5)
            var head = Path()
            head.addRoundedRect(in: CGRect(x: x - 4.5, y: 0, width: 9, height: 12), cornerSize: CGSize(width: 3, height: 3))
            context.fill(head, with: .color(.red))
        }
        .allowsHitTesting(false)
        .onChange(of: time) { _, newTime in follow(newTime) }
    }

    /// Scrolls a page when the playhead leaves the view, while playing, or after a seek.
    private func follow(_ time: Double) {
        let x = time / secondsPerPoint
        let width = viewport.width
        guard width > 0, x < viewport.scrollX || x > viewport.scrollX + width - 24 else { return }
        position.scrollTo(x: max(0, x - width * 0.1))
    }
}

/// ⌘ and scroll wheel zoom the timeline. A local monitor reads the wheel, because SwiftUI has no scroll event.
private struct CommandScrollZoom: NSViewRepresentable {
    var onZoom: (Double) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.onZoom = onZoom
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onZoom: onZoom) }

    @MainActor
    final class Coordinator {
        var onZoom: (Double) -> Void
        private weak var view: NSView?
        private var monitor: Any?

        init(onZoom: @escaping (Double) -> Void) {
            self.onZoom = onZoom
        }

        func attach(to view: NSView) {
            self.view = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let swallowed = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return swallowed ? nil : event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        /// True when the event zoomed the timeline and must not scroll it.
        private func handle(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.contains(.command), let view, event.window === view.window,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)) else { return false }
            onZoom(exp(-event.scrollingDeltaY * 0.02))
            return true
        }
    }
}

// MARK: Panel

/// The keyframe timeline of a video scene: ruler, waveform, and one row for each animated prop.
struct TimelinePanel: View {
    @Environment(AppModel.self) private var model
    @State private var viewport = TimelineViewport()
    @State private var position = ScrollPosition()
    @State private var collapsed: Set<String> = []
    @State private var drag: KeyDrag?
    @State private var gestureStarted = false
    @State private var zoomBase: Double?
    @State private var showAudio = false
    @State private var showStats = false
    @FocusState private var focused: Bool

    private struct KeyDrag {
        var target: String
        var startTime: Double
        var currentTime: Double
    }

    var body: some View {
        let timeline = model.document.timeline
        let rows = TimelineGeometry.rows(timeline, collapsed: collapsed)
        let prefix = TimelineGeometry.nodePrefix(timeline)
        VStack(spacing: 0) {
            zoomBar
            Divider()
            HStack(spacing: 0) {
                headerLabel
                Divider()
                HeaderStrip(
                    viewport: viewport,
                    secondsPerPoint: model.timelineSelection.secondsPerPoint,
                    contentWidth: contentWidth,
                    markers: timeline?.markers ?? [],
                    analysis: model.playback.analysis,
                    onScrub: scrub(to:)
                )
            }
            .background(.background)
            Divider()
            // One vertical scroll holds the labels and the keys, so row i of each is at the same height.
            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    TrackLabelColumn(
                        rows: rows,
                        timeline: timeline,
                        prefix: prefix,
                        componentTypes: TrackLabels.componentTypes(in: model.document.root),
                        selectedTarget: model.timelineSelection.target,
                        collapsed: $collapsed,
                        onSelect: select(target:),
                        onAddKey: addKey(target:)
                    )
                    Divider()
                    trackArea(rows: rows, timeline: timeline)
                }
            }
            .frame(maxHeight: .infinity)
            .overlay {
                // The playhead crosses the header and the rows. The label column is left of it.
                HStack(spacing: 0) {
                    Color.clear.frame(width: TimelineGeometry.labelWidth + 1)
                    PlayheadOverlay(viewport: viewport, secondsPerPoint: model.timelineSelection.secondsPerPoint, position: $position)
                }
                .padding(.top, -(TimelineGeometry.rulerHeight + TimelineGeometry.waveformHeight + 1))
                .allowsHitTesting(false)
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in deleteSelectedKey() ? .handled : .ignored }
        .onKeyPress("k") { addKeyToSelection() ? .handled : .ignored }
    }

    // MARK: Pieces

    private var zoomBar: some View {
        let selection = model.timelineSelection
        let range = TimelineGeometry.zoomRange
        return HStack(spacing: 4) {
            iconButton("Add Key", symbol: "plus.diamond", help: "Add Key at Playhead (K)") { _ = addKeyToSelection() }
                .disabled(selection.target == nil)
            iconButton("Delete Key", symbol: "trash", help: "Delete Key (Delete)") { _ = deleteSelectedKey() }
                .disabled(selection.keyTime == nil)
            Divider().frame(height: 14)
            HStack(spacing: 4) {
                AudioButton(isPresented: $showAudio)
                StatsButton(isPresented: $showStats)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            Spacer()
            iconButton("Zoom Out", symbol: "minus.magnifyingglass", help: "Zoom Out") { zoom(by: 1.5) }
            Slider(
                value: Binding(
                    get: { -log10(selection.secondsPerPoint) },
                    set: { selection.secondsPerPoint = TimelineGeometry.clampedZoom(pow(10, -$0)) }
                ),
                in: -log10(range.upperBound)...(-log10(range.lowerBound))
            )
            .frame(width: 120)
            .controlSize(.mini)
            .accessibilityLabel("Timeline zoom")
            iconButton("Zoom In", symbol: "plus.magnifyingglass", help: "Zoom In") { zoom(by: 1 / 1.5) }
            iconButton("Fit", symbol: "arrow.left.and.right", help: "Zoom to Fit") { fitToWindow() }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func iconButton(_ title: LocalizedStringKey, symbol: String, help: LocalizedStringKey,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(help)
    }

    private var headerLabel: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: TimelineGeometry.rulerHeight)
            Group {
                if model.playback.analysis == nil {
                    Text("No Audio").foregroundStyle(.tertiary)
                } else {
                    Label("Audio", systemImage: "waveform").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 8)
            .frame(height: TimelineGeometry.waveformHeight)
        }
        .frame(width: TimelineGeometry.labelWidth)
        .background(.background)
    }

    private var contentWidth: Double {
        let seconds = max(model.playback.duration, model.document.timeline?.duration ?? 0, 1)
        return (seconds / model.timelineSelection.secondsPerPoint).rounded(.up) + 40
    }

    private func trackArea(rows: [TimelineRow], timeline: SceneTimeline?) -> some View {
        let selection = model.timelineSelection
        let spp = selection.secondsPerPoint
        let width = contentWidth
        let input = TimelinePainter.RowsInput(
            rows: rows, timeline: timeline, selectedTarget: selection.target,
            selectedKey: selection.keyTime, x0: 0, secondsPerPoint: spp
        )
        return ScrollView(.horizontal) {
            TileStrip(contentWidth: width) { x0 in
                var tile = input
                tile.x0 = x0
                return RowsTile(input: tile)
            }
            .overlay {
                ZStack {
                    KeyAccessibilityLayer(rows: rows, timeline: timeline, secondsPerPoint: spp)
                    Color.clear.contentShape(Rectangle())
                        .gesture(keyGesture(rows: rows, timeline: timeline, secondsPerPoint: spp))
                }
            }
        }
        .frame(height: max(Double(rows.count) * TimelineGeometry.rowHeight, 1))
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, offset in
            viewport.scrollX = offset
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewport.width = $0 }
        .background { CommandScrollZoom { zoom(by: $0) } }
        .simultaneousGesture(magnifyGesture)
    }

    // MARK: Gestures

    private func scrub(to time: Double) {
        focused = true
        model.playback.seek(to: time)
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let selection = model.timelineSelection
                let base = zoomBase ?? selection.secondsPerPoint
                zoomBase = base
                selection.secondsPerPoint = TimelineGeometry.clampedZoom(base / value.magnification)
            }
            .onEnded { _ in zoomBase = nil }
    }

    private func keyGesture(rows: [TimelineRow], timeline: SceneTimeline?, secondsPerPoint: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !gestureStarted {
                    gestureStarted = true
                    begin(at: value.startLocation, rows: rows, timeline: timeline, secondsPerPoint: secondsPerPoint)
                }
                move(by: value.translation.width, secondsPerPoint: secondsPerPoint)
            }
            .onEnded { _ in
                gestureStarted = false
                drag = nil
            }
    }

    /// A press on a key selects it and starts a drag. A press on a row selects the track.
    private func begin(at point: CGPoint, rows: [TimelineRow], timeline: SceneTimeline?, secondsPerPoint: Double) {
        focused = true
        let selection = model.timelineSelection
        guard let target = TimelineGeometry.target(atY: point.y, in: rows) else { return }
        selection.target = target
        guard let time = TimelineGeometry.keyTime(of: target, nearX: point.x, in: timeline, secondsPerPoint: secondsPerPoint) else {
            selection.keyTime = nil
            return
        }
        selection.keyTime = time
        drag = KeyDrag(target: target, startTime: time, currentTime: time)
    }

    private func move(by distance: Double, secondsPerPoint: Double) {
        guard var current = drag, abs(distance) >= 2 || current.currentTime != current.startTime else { return }
        let fps = model.document.canvas.fps
        let limit = max(model.playback.duration, 0)
        let raw = min(limit, max(0, current.startTime + distance * secondsPerPoint))
        let time = TimelineGeometry.snapped(raw, fps: fps, enabled: !NSEvent.modifierFlags.contains(.shift))
        guard abs(time - current.currentTime) > 1e-9 else { return }
        model.editTimeline { $0.moveKey(target: current.target, from: current.currentTime, to: time) }
        current.currentTime = time
        drag = current
        model.timelineSelection.keyTime = time
    }

    // MARK: Commands

    private func select(target: String) {
        focused = true
        model.timelineSelection.target = target
        model.timelineSelection.keyTime = nil
    }

    private func zoom(by factor: Double) {
        let selection = model.timelineSelection
        selection.secondsPerPoint = TimelineGeometry.clampedZoom(selection.secondsPerPoint * factor)
    }

    private func fitToWindow() {
        let seconds = max(model.playback.duration, 1)
        model.timelineSelection.secondsPerPoint = TimelineGeometry.clampedZoom(seconds / max(viewport.width - 60, 100))
        position.scrollTo(x: 0)
    }

    /// Adds a key at the playhead, on a frame, with the value the track has there.
    private func addKey(target: String) {
        let fps = model.document.canvas.fps
        let time = TimelineGeometry.snapped(model.playback.currentTime, fps: fps, enabled: true)
        let exists = model.document.timeline?.track(for: target)?.keys?.contains { abs($0.t - time) <= 1e-6 } == true
        if !exists {
            model.editTimeline { timeline in
                let value = timeline.value(of: target, at: time) ?? 0
                timeline.setKey(target: target, t: time, v: value, ease: nil)
            }
        }
        model.timelineSelection.target = target
        model.timelineSelection.keyTime = time
    }

    private func addKeyToSelection() -> Bool {
        guard let target = model.timelineSelection.target else { return false }
        addKey(target: target)
        return true
    }

    private func deleteSelectedKey() -> Bool {
        let selection = model.timelineSelection
        guard let target = selection.target, let time = selection.keyTime else { return false }
        model.editTimeline { $0.removeKey(target: target, at: time) }
        selection.keyTime = nil
        return true
    }
}
