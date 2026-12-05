import AppKit
import LumenComponents
import SwiftUI
import UniformTypeIdentifiers

/// The floating playback controls of a video scene, over the bottom of the canvas, shown whether the timeline is open or not.
///
/// Four glass shapes in one `GlassEffectContainer`. A shape holds controls or information, never both (I-APP-UI-1):
/// - transport: previous marker, play and pause (Space), next marker.
/// - the scrubber with the marker ticks.
/// - the time and the length (information).
/// - options: the Subtitles menu and the Playback Speed menu.
/// Audio and frame statistics live in the timeline toolbar (`MediaControls.swift`).
/// - Ensures: the bar stays in the view tree while a video scene is open, so the Space shortcut
///   always works; it hides with opacity, never by removal.
/// - Ensures: the buttons inside a shape are borderless, not `.glass`: no glass on glass.
/// - Ensures: a subtitle error and transcription progress show a visible cue on the bar itself.
/// - Ensures: only the small time and scrubber views read `playback.currentTime`, so the 30 Hz time
///   tick does not redraw the whole bar.
struct PlaybackBar: View {
    /// False while the pointer rests and a video plays. The overlay modifier owns this value.
    var pointerActive = true

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// VoiceOver cannot reach a hidden bar, so the bar does not auto-hide while VoiceOver runs.
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var overBar = false

    /// The shapes sit `gap` apart. The container blends shapes closer than `blendDistance`, so nothing blends at rest.
    private static let gap = 8.0
    private static let blendDistance = 4.0
    private static let height = 44.0

    var body: some View {
        // Reads `isPlaying`, which changes rarely. It never reads `currentTime`.
        let revealed = voiceOver || !model.playback.isPlaying || pointerActive || overBar
        GlassEffectContainer(spacing: Self.blendDistance) {
            HStack(spacing: Self.gap) {
                BarTransportButtons()
                    .padding(.horizontal, 12)
                    .frame(height: Self.height)
                    .glassEffect(.regular, in: .capsule)
                BarScrubber()
                    .padding(.horizontal, 18)
                    .frame(height: Self.height)
                    .glassEffect(.regular, in: .capsule)
                HStack(spacing: 6) {
                    CurrentTimeText()
                    Text("/").foregroundStyle(.tertiary)
                    DurationText()
                }
                .padding(.horizontal, 16)
                .frame(height: Self.height)
                .glassEffect(.regular, in: .capsule)
                .accessibilityElement(children: .contain)
                HStack(spacing: 10) {
                    SubtitlesMenu()
                    PlaybackSpeedMenu()
                }
                .padding(.horizontal, 14)
                .frame(height: Self.height)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .onHover { overBar = $0 }
        // Hide with opacity only: the Space shortcut must stay in the view tree.
        .opacity(revealed ? 1 : 0)
        .allowsHitTesting(revealed)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: revealed)
    }
}

/// Mounts the playback bar over the bottom of the canvas and tracks the pointer for auto-hide.
///
/// Why a modifier: the canvas must keep its identity, so the modifier is always applied and only the
/// overlay content depends on `isEnabled`.
private struct PlaybackBarOverlay: ViewModifier {
    let isEnabled: Bool
    @Environment(AppModel.self) private var model
    @State private var pointerActive = true
    @State private var hideTask: Task<Void, Never>?

    private static let idleDelay = Duration.milliseconds(2500)

    func body(content: Content) -> some View {
        content
            .onContinuousHover { phase in
                if case .active = phase { pointerMoved() } else { scheduleHide() }
            }
            .overlay(alignment: .bottom) {
                if isEnabled {
                    PlaybackBar(pointerActive: pointerActive)
                        .frame(maxWidth: 720)
                        .padding(16)
                }
            }
            .onChange(of: model.playback.isPlaying) { scheduleHide() }
            .onDisappear { hideTask?.cancel() }
    }

    private func pointerMoved() {
        pointerActive = true
        scheduleHide()
    }

    /// Restarts the idle timer. Each pointer move cancels the earlier wait.
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: Self.idleDelay)
            guard !Task.isCancelled else { return }
            pointerActive = false
        }
    }
}

extension View {
    /// Overlays the `PlaybackBar` on a video scene's canvas. Applies no overlay when `isEnabled` is false.
    func playbackBarOverlay(isEnabled: Bool) -> some View {
        modifier(PlaybackBarOverlay(isEnabled: isEnabled))
    }
}

/// Previous marker, play and pause, next marker.
private struct BarTransportButtons: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let playback = model.playback
        HStack(spacing: 4) {
            Button("Previous Marker", systemImage: "backward.frame.fill") { jump(toMarker: false) }
                .help("Previous marker")
            Button(playback.isPlaying ? "Pause" : "Play", systemImage: playback.isPlaying ? "pause.fill" : "play.fill") {
                playback.togglePlay()
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("Play or pause (Space)")
            Button("Next Marker", systemImage: "forward.frame.fill") { jump(toMarker: true) }
                .help("Next marker")
        }
        .controlSize(.large)
    }

    /// Reads `currentTime` inside the action, not in `body`, so the time tick does not redraw the buttons.
    private func jump(toMarker forward: Bool) {
        let playback = model.playback
        let now = playback.currentTime
        let times = (model.document.timeline?.markers ?? []).map(\.t).sorted()
        if forward {
            playback.seek(to: times.first { $0 > now + 0.01 } ?? playback.duration)
        } else {
            playback.seek(to: times.last { $0 < now - 0.01 } ?? 0)
        }
    }
}

/// One of two bar views that read `currentTime`.
private struct CurrentTimeText: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text(Timecode.clock(model.playback.currentTime, fps: model.document.canvas.fps))
            .font(.system(.body, design: .monospaced))
            .monospacedDigit()
            .accessibilityLabel("Current time")
    }
}

private struct DurationText: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Text(Timecode.clock(model.playback.duration, fps: model.document.canvas.fps))
            .font(.system(.body, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .accessibilityLabel("Duration")
    }
}

/// The scrubber, with marker ticks drawn behind it.
///
/// Why an overlay and not `SliderTick`: ticks may snap the thumb. I could not confirm that scrubbing
/// stays continuous with ticks, so the ticks are plain shapes that do not touch the slider.
private struct BarScrubber: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let playback = model.playback
        Slider(
            value: Binding(get: { playback.currentTime }, set: { playback.seek(to: $0) }),
            in: 0...max(playback.duration, 0.001)
        )
        .controlSize(.small)
        .accessibilityLabel("Scrub")
        .background { MarkerTicks() }
    }
}

/// Marker positions. It reads `duration` and the markers, never `currentTime`.
private struct MarkerTicks: View {
    @Environment(AppModel.self) private var model

    /// The slider thumb stays this far from each end of the track.
    private static let trackInset = 8.0

    var body: some View {
        let duration = model.playback.duration
        let times = (model.document.timeline?.markers ?? []).map(\.t)
        GeometryReader { geo in
            let span = max(0, geo.size.width - 2 * Self.trackInset)
            ForEach(times, id: \.self) { time in
                Capsule()
                    .fill(.secondary.opacity(0.7))
                    .frame(width: 2, height: 10)
                    .position(x: Self.trackInset + span * min(1, max(0, time / max(duration, 0.001))),
                              y: geo.size.height / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Subtitles menu of the playback bar: Off / On, Import Subtitles…, Transcribe Audio, Show in Finder,
/// and a Text Size submenu. Shows progress while it transcribes. Replaces the audio button on the bar.
struct SubtitlesMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let subtitles = model.subtitles
        Menu {
            SubtitlesMenuItems()
        } label: {
            SubtitlesMenuLabel()
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(subtitles.errorMessage ?? "Subtitles")
        .accessibilityLabel("Subtitles")
    }
}

/// The menu button face: the captions symbol, a progress ring while it transcribes, a warning on error.
private struct SubtitlesMenuLabel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let subtitles = model.subtitles
        HStack(spacing: 4) {
            if subtitles.isTranscribing {
                ProgressView(value: subtitles.progress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
            }
            if subtitles.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Image(systemName: subtitles.isOn && subtitles.track != nil ? "captions.bubble.fill" : "captions.bubble")
            }
        }
    }
}

private struct SubtitlesMenuItems: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var subtitles = model.subtitles
        if let error = subtitles.errorMessage {
            Text(error)
            Divider()
        }
        // With no track, Off is the true state, whatever the saved choice is.
        Picker("Subtitles", selection: Binding(get: { subtitles.isOn && subtitles.track != nil },
                                               set: { subtitles.isOn = $0 })) {
            Text("Off").tag(false)
            Text("On").tag(true).disabled(subtitles.track == nil)
        }
        .pickerStyle(.inline)
        Divider()
        Button("Import Subtitles…") { importSubtitles() }
        Button("Transcribe Audio") { transcribe() }
            .disabled(model.playback.audioURL == nil || subtitles.isTranscribing)
        if subtitles.isTranscribing {
            Button("Cancel Transcription") { subtitles.cancelTranscription() }
        }
        Button("Show in Finder") {
            if let url = subtitles.fileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .disabled(subtitles.fileURL == nil)
        Divider()
        Menu("Text Size") {
            Picker("Text Size", selection: $subtitles.textSize) {
                ForEach(SubtitleTextSize.allCases, id: \.self) { Text($0.title) }
            }
            // Inline, so the sizes are the submenu's items and not a second submenu.
            .pickerStyle(.inline)
        }
    }

    private func importSubtitles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a subtitle file (.srt or .vtt)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.subtitles.importFile(url)
    }

    private func transcribe() {
        let playback = model.playback
        guard let url = playback.audioURL else { return }
        let start = playback.audioStart
        let end = playback.audioEnd
        let sceneID = model.document.id
        let subtitles = model.subtitles
        Task { await subtitles.transcribe(audioURL: url, start: start, end: end, sceneID: sceneID) }
    }
}

/// Playback speed menu of the playback bar: the `PlaybackRate.choices`, with the current one checked and
/// its label ("1×") on the button. Replaces the statistics button on the bar.
struct PlaybackSpeedMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let playback = model.playback
        Menu {
            Picker("Playback Speed", selection: Binding(get: { playback.rate }, set: { playback.setRate($0) })) {
                ForEach(PlaybackRate.choices, id: \.self) { Text(PlaybackRate.label($0)) }
            }
            // Inline, so the speeds are one click away and not in a submenu.
            .pickerStyle(.inline)
        } label: {
            Text(PlaybackRate.label(playback.rate))
                .monospacedDigit()
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Playback Speed")
        .accessibilityLabel("Playback Speed")
    }
}
