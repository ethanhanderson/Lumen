import LumenComponents
import SwiftUI

/// The caption of the current time, drawn over the video frame in the canvas (not into the rendered
/// frames, so an export carries the subtitles only in its sidecar file).
///
/// - Ensures: the text sits centered near the bottom of the video frame (the aspect-fit rect of the
///   canvas, not the whole canvas view), above the playback bar when the bar is shown, in white on a
///   rounded dark backing, sized by `SubtitleModel.textSize` relative to the frame height.
/// - Ensures: nothing shows when subtitles are off, there is no track, or no cue covers the time.
/// - Ensures: this is the only subtitle view that reads `playback.currentTime`.
struct SubtitleOverlay: View {
    @Environment(AppModel.self) private var model

    /// The playback bar's height plus its 16 pt margin and a small gap.
    private static let barBand = 72.0

    var body: some View {
        let subtitles = model.subtitles
        let canvas = model.document.canvas
        GeometryReader { proxy in
            // The same fit as `CanvasStage`, so the frame rect matches the picture.
            let frame = CanvasFit.size(canvas: CGSize(width: canvas.width, height: canvas.height), in: proxy.size)
            // The caption keeps clear of the glass bar's band at the bottom of the canvas view, so the
            // bar never covers it, whether the frame is letterboxed or fills the view.
            let frameBottom = (proxy.size.height + frame.height) / 2 - frame.height * 0.08
            let bottom = min(frameBottom, proxy.size.height - Self.barBand)
            if subtitles.isOn, let track = subtitles.track {
                CaptionText(track: track, frameHeight: frame.height, size: subtitles.textSize)
                    .frame(width: frame.width, height: max(0, bottom), alignment: .bottom)
                    .position(x: proxy.size.width / 2, y: max(0, bottom) / 2)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The caption text of one cue. Only this view reads `currentTime`.
private struct CaptionText: View {
    let track: SubtitleTrack
    let frameHeight: Double
    let size: SubtitleTextSize
    @Environment(AppModel.self) private var model

    var body: some View {
        if let text = track.cue(at: model.playback.currentTime)?.text {
            Text(text)
                .font(.system(size: frameHeight * size.heightFraction, weight: .semibold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel(text)
        }
    }
}
