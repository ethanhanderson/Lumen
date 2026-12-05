import AppKit
import LumenComponents
import SwiftUI
import UniformTypeIdentifiers

/// Opens the audio popover. Shows progress while it analyzes and a warning when the audio failed.
struct AudioButton: View {
    @Binding var isPresented: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let playback = model.playback
        let error = playback.audioError
        HStack(spacing: 4) {
            if playback.isAnalyzing {
                ProgressView().controlSize(.small)
            }
            Button("Audio", systemImage: error == nil ? "waveform" : "exclamationmark.triangle.fill") {
                isPresented.toggle()
            }
            .foregroundStyle(error == nil ? Color.primary : Color.orange)
            .help(error ?? "Audio file and trim")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) { AudioPopover() }
        }
    }
}

/// Opens the statistics popover. The symbol turns orange when frames dropped.
struct StatsButton: View {
    @Binding var isPresented: Bool
    @Environment(AppModel.self) private var model

    var body: some View {
        let dropped = model.playback.stats.dropped
        Button("Frame Statistics", systemImage: "gauge.with.dots.needle.33percent") {
            isPresented.toggle()
        }
        .foregroundStyle(dropped > 0 ? Color.orange : Color.primary)
        .help(dropped > 0 ? "\(dropped) dropped frames" : "Frame statistics")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) { PlaybackStatsPopover() }
    }
}

/// Target frame rate, frames, dropped frames, worst gap and worst render time, with a reset.
/// Opens from the timeline toolbar's statistics button.
/// - Ensures: the frame rate shown is `canvas.fps`, labelled as the target rate. Nothing derives a
///   measured rate from `FrameStats`, which has no elapsed time.
struct PlaybackStatsPopover: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let stats = model.playback.stats
        let fps = model.document.canvas.fps
        Form {
            LabeledContent("Target Frame Rate") {
                Text("\(fps, format: .number.precision(.fractionLength(0...2))) fps")
            }
            LabeledContent("Frames", value: stats.frames, format: .number)
            LabeledContent("Dropped Frames") {
                Text(stats.dropped, format: .number)
                    .foregroundStyle(stats.dropped > 0 ? Color.orange : Color.primary)
            }
            LabeledContent("Longest Gap") {
                Text("\(stats.worstGapMilliseconds, format: .number.precision(.fractionLength(1))) ms")
            }
            LabeledContent("Longest Render") {
                Text("\(stats.worstRenderMilliseconds, format: .number.precision(.fractionLength(1))) ms")
            }
            Button("Reset", systemImage: "arrow.counterclockwise") { model.playback.resetStats() }
                .help("Reset the frame statistics")
        }
        .monospacedDigit()
        .formStyle(.grouped)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The audio file name, Choose Audio, and the in and out fields. Opens from the timeline toolbar's audio button.
/// - Ensures: the same parsing and validation as the old `AudioControls`: bad input restores the
///   fields, an empty out field means the end of the file.
struct AudioPopover: View {
    @Environment(AppModel.self) private var model
    @State private var startText = ""
    @State private var endText = ""

    var body: some View {
        let playback = model.playback
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let url = playback.audioURL {
                    Text(url.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(url.path)
                } else {
                    Text("No audio").foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button("Choose Audio…", systemImage: "waveform") { chooseAudio() }
            }
            HStack(spacing: 12) {
                trimField("In", text: $startText)
                trimField("Out", text: $endText)
            }
            status
        }
        .font(.callout)
        .padding(16)
        .frame(width: 340)
        .onAppear(perform: syncFields)
        .onChange(of: playback.audioStart) { syncFields() }
        .onChange(of: playback.audioEnd) { syncFields() }
    }

    @ViewBuilder
    private var status: some View {
        let playback = model.playback
        if playback.isAnalyzing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Analyzing audio").foregroundStyle(.secondary)
            }
        }
        if let error = playback.audioError {
            Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func trimField(_ title: String, text: Binding<String>) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            TextField(title, text: text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .disabled(model.playback.audioURL == nil)
                .onSubmit(applyTrim)
                .help("\(title) point of the audio, in seconds or h:mm:ss")
        }
    }

    private func syncFields() {
        let playback = model.playback
        startText = Timecode.field(playback.audioStart)
        endText = playback.audioEnd.map(Timecode.field) ?? ""
    }

    /// An empty out field means the end of the file. Bad input restores the fields.
    private func applyTrim() {
        let playback = model.playback
        let outEmpty = endText.trimmingCharacters(in: .whitespaces).isEmpty
        let end = outEmpty ? nil : Timecode.parse(endText)
        guard let url = playback.audioURL, let start = Timecode.parse(startText),
              outEmpty || (end ?? 0) > start else {
            syncFields()
            return
        }
        Task { await playback.setAudio(url: url, start: start, end: end) }
    }

    private func chooseAudio() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose the audio for this video"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let playback = model.playback
        Task { await playback.setAudio(url: url, start: 0, end: nil) }
    }
}
