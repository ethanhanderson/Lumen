import AppKit
import LumenComponents
import SwiftUI

extension CategoryManifest.Media {
    var title: String {
        switch self {
        case .image: "Image"
        case .video: "Video"
        }
    }

    var kind: ExportKind {
        switch self {
        case .image: .still
        case .video: .video
        }
    }
}

/// Export settings as a window sheet. Controls use the system form layout.
struct ExportSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    ExportKindPicker()
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                    ExportOptions()
                        .scrollDisabled(true)
                }
            }
            .scrollEdgeEffectStyle(.hard, for: .bottom)
            .scrollEdgeEffectHidden(true, for: .top)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.showExportSheet = false }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export") {
                        model.applyCustomExport()
                        model.confirmExport()
                    }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        .modifier(ExportCategorySync())
    }
}

/// When the category changes, the sheet kind follows that category.
private struct ExportCategorySync: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.onChange(of: model.category) { _, _ in
            if let media = model.currentCategory?.media {
                model.exportKind = media.kind
            }
        }
    }
}

private struct ExportKindPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ExportKindControl(kind: $model.exportKind)
    }
}

/// The system segmented control, sized to the sheet width.
/// `Picker` with `.segmented` keeps the macOS control at the width of its labels.
private struct ExportKindControl: NSViewRepresentable {
    @Binding var kind: ExportKind

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: ["Image", "Video"],
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.change(_:))
        )
        control.segmentDistribution = .fillEqually
        control.borderShape = .capsule
        if #available(macOS 27.0, *) {
            control.role = .valueSelection
        }
        control.setAccessibilityLabel("Kind")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.kind = $kind
        let index = kind == .still ? 0 : 1
        if control.selectedSegment != index {
            control.selectedSegment = index
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSSegmentedControl,
        context: Context
    ) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? nsView.intrinsicContentSize.width
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(kind: $kind)
    }

    final class Coordinator: NSObject {
        var kind: Binding<ExportKind>

        init(kind: Binding<ExportKind>) {
            self.kind = kind
        }

        @objc func change(_ sender: NSSegmentedControl) {
            kind.wrappedValue = sender.selectedSegment == 0 ? .still : .video
        }
    }
}

private struct ExportOptions: View {
    var body: some View {
        Form {
            ExportResolutionSlider()
            ExportQualitySlider()
            ExportFilePicker()
            ExportAudioRow()
        }
        .formStyle(.grouped)
        .contentMargins(.top, 0, for: .scrollContent)
        .ignoresSafeArea(.container, edges: .top)
    }
}

private struct ExportResolutionSlider: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Slider(value: $model.resolutionStep, in: 0...2, step: 1) {
            Text("Resolution")
        } currentValueLabel: {
            Text(resolutionTitle(model.resolutionStep))
        } tick: { value in
            switch Int(value.rounded()) {
            case 0: SliderTick("Half", value)
            case 1: SliderTick("Native", value)
            case 2: SliderTick("Double", value)
            default: nil
            }
        }
    }
}

private struct ExportQualitySlider: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Slider(value: $model.qualityStep, in: 0...2, step: 1) {
            Text("Quality")
        } currentValueLabel: {
            Text(qualityTitle(model.qualityStep))
        } tick: { value in
            switch Int(value.rounded()) {
            case 0: SliderTick("Standard", value)
            case 1: SliderTick("High", value)
            case 2: SliderTick("Maximum", value)
            default: nil
            }
        }
    }
}

private struct ExportFilePicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("File", selection: $model.exportDelivery) {
            ForEach(ExportDelivery.allCases) { delivery in
                Text(delivery.title).tag(delivery)
            }
        }
    }
}

/// The sound of a video scene: the file the export muxes, and its trimmed length.
private struct ExportAudioRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.document.renderKind == .video {
            let playback = model.playback
            LabeledContent("Audio") {
                if let url = playback.audioURL {
                    VStack(alignment: .trailing) {
                        Text(url.lastPathComponent)
                        Text(Duration.seconds(playback.duration).formatted(.time(pattern: .hourMinuteSecond)))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("None").foregroundStyle(.secondary)
                }
            }
        }
    }
}

private func resolutionTitle(_ step: Double) -> String {
    switch Int(step.rounded()) {
    case 0: "Half"
    case 2: "Double"
    default: "Native"
    }
}

private func qualityTitle(_ step: Double) -> String {
    switch Int(step.rounded()) {
    case 0: "Standard"
    case 2: "Maximum"
    default: "High"
    }
}
