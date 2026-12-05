import LumenComponents
import LumenStore
import SwiftUI

/// What the button of the dock does. The commands are one object (`DockCommands`), so two values are equal when they hold the same
/// object, and the dock does not run for a fresh closure.
struct DockActions: Equatable {
    var commands: DockCommands?

    static let none = DockActions()

    static func == (left: DockActions, right: DockActions) -> Bool {
        left.commands === right.commands
    }
}

/// The Liquid Glass status row over the canvas, at the bottom middle. It holds only what the toolbar does not: things that come and
/// go with time. The toolbar has the names, the frame format and every frame action, so nothing here says them again.
///
/// - the FILL status: the progress of a page that renders its frames. Information only.
/// - the NOTICE of an agent edit: its label in one glass shape, and Undo as a glass button of its own beside it. Information and a
///   control never share a glass shape (I-APP-UI-1).
///
/// For a video scene the playback bar and the timeline have the bottom, so the notice sits at the top middle. Nothing shows for a
/// selected or an open frame: the canvas is clean. Glass never goes on frames or labels (content layer).
struct CanvasDock: View, Equatable {
    let state: DockState
    let actions: DockActions
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The glass shapes of the row sit this far apart. The container blends shapes that are closer than `blendDistance`, so
    /// nothing blends at rest.
    private static let gap = 8.0
    private static let blendDistance = 4.0
    private static let height = 36.0
    /// The label of Undo: with the padding of the glass button style, the button is as high as the notice.
    private static let undoSymbol = 27.0

    static func == (left: CanvasDock, right: CanvasDock) -> Bool {
        left.state == right.state && left.actions == right.actions
    }

    var body: some View {
        GlassEffectContainer(spacing: Self.blendDistance) {
            VStack(spacing: Self.gap) {
                if state.noticeAtTop { noticeRow }
                Spacer(minLength: 0)
                if !state.noticeAtTop { noticeRow }
                fillStatus
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // One animation each for the fill and for the notice. Reduce Motion: the state still changes, with no animation.
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: state.fill != nil)
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: state.notice?.id)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: state.notice?.canUndo)
    }

    // MARK: Fill

    @ViewBuilder
    private var fillStatus: some View {
        if let fill = state.fill {
            HStack(spacing: 10) {
                ProgressView(value: Double(fill.done), total: Double(max(fill.total, 1)))
                    .progressViewStyle(.linear)
                    .frame(width: 72)
                Text("\(fill.done) of \(fill.total)")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: Self.height)
            .glassEffect(.regular, in: .capsule)
            .glassEffectID("fill", in: glass)
            .glassEffectTransition(.materialize)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Rendering frames")
            .accessibilityValue("\(fill.done) of \(fill.total)")
        }
    }

    // MARK: Notice

    @ViewBuilder
    private var noticeRow: some View {
        if let notice = state.notice {
            HStack(spacing: Self.gap) {
                Label(notice.label, systemImage: "sparkles")
                    .font(.callout)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .frame(height: Self.height)
                    .glassEffect(.regular, in: .capsule)
                    .glassEffectID("notice", in: glass)
                    .glassEffectTransition(.materialize)
                    .help("Changed by an agent")
                    .accessibilityLabel("Changed by an agent: \(notice.label)")
                if notice.canUndo {
                    Button { actions.commands?.undoNotice() } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                            .labelStyle(.iconOnly)
                            .frame(width: Self.undoSymbol, height: Self.undoSymbol)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .glassEffectID("undo", in: glass)
                    .glassEffectTransition(.materialize)
                    .help("Undo the change by the agent")
                }
            }
        }
    }
}

/// Reads the model and gives the dock plain values. The dock reads the state and the selected frame, never
/// the viewport itself, so the focus zoom does not run `body` of the dock.
struct CanvasDockHost: View {
    @Environment(AppModel.self) private var model
    /// True once a fill has lasted 250 ms: a quick fill shows no progress capsule.
    @State private var fillVisible = false

    var body: some View {
        if model.chromeReady, let pages = model.pageModel {
            CanvasDock(state: model.dockState(fillVisible: fillVisible), actions: DockActions(commands: model.commands))
                .equatable()
                .task(id: pages.isFilling) {
                    guard pages.isFilling else {
                        fillVisible = false
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                    if !Task.isCancelled { fillVisible = true }
                }
                .onChange(of: model.notice?.id) { _, id in
                    // A notice is announced one time, when it appears (VoiceOver does not read a view that appears on its own).
                    guard id != nil, let notice = model.notice else { return }
                    AccessibilityNotification.Announcement("Changed by an agent: \(notice.label)").post()
                }
        }
    }
}

#Preview("Notice and fill") {
    let notice = DockNotice(id: 1, label: "Set title", ref: SceneRef(library: "example", scene: "title"), revision: 3)
    return CanvasDock(state: DockState(fill: .init(done: 3, total: 12), notice: notice), actions: .none)
        .frame(width: 900, height: 200)
        .background(.gray.opacity(0.3))
}
