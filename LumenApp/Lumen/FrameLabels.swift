import AppKit
import LumenComponents
import LumenStore
import SwiftUI

extension CanvasID {
    /// `canvas.frame.<library>/<scene>` (`CanvasID.frame(_:)` in `LumenComponents`, which the UI tests share).
    static func frame(_ ref: SceneRef) -> String {
        frame(ref.description)
    }
}

/// The name of each frame above it. It places each label with `CanvasViewport.viewRect(of:)`, so a label follows its frame.
/// It draws no frame picture.
///
/// A name shows above its frame only when the free gap above EVERY frame of the page is at least one text line plus 2 points
/// (`clearance`); else no name shows (all or none, so the page looks even). The frame under the pointer and the selected frame
/// then show their name in a small capsule that never covers its own frame: above the frame when there is room, else inside its top
/// edge. A name is cut at the width of its frame.
///
/// A linked copy (`PageFrameInfo.link`, I-APP-LINK-1) shows the SF Symbol `link` before its name, in the label and in the capsule, and
/// its accessibility label of the frame says "linked copy of <source>". The mark is the one sign of a link on the canvas.
struct FrameLabels: View {
    let frames: [PageFrameInfo]
    let viewport: CanvasViewport
    let selection: SceneRef?
    let hovered: SceneRef?

    /// Points between a label and the frame above it.
    static let clearance: CGFloat = 2
    /// The height of one line of the label font (`.caption`).
    static let lineHeight: CGFloat = {
        let font = NSFont.preferredFont(forTextStyle: .caption1)
        return ceil(font.ascender - font.descender + font.leading)
    }()
    static let capsuleInset: CGFloat = 6
    static let capsuleHeight: CGFloat = lineHeight + 4

    /// The free gap above `frame` in page units: the distance to the lowest frame above it that shares some of its width.
    /// `.infinity` when nothing is above it.
    static func gapAbove(_ frame: PageFrameInfo, in frames: [PageFrameInfo]) -> Double {
        var gap = Double.infinity
        for other in frames where other.ref != frame.ref {
            guard other.rect.maxY <= frame.rect.y, other.rect.x < frame.rect.maxX, other.rect.maxX > frame.rect.x else { continue }
            gap = min(gap, frame.rect.y - other.rect.maxY)
        }
        return gap
    }

    /// True when every frame has room for its name above it at the fitted scale.
    private var namesFit: Bool {
        let room = Double(Self.lineHeight + Self.clearance)
        return frames.allSatisfy { Self.gapAbove($0, in: frames) * viewport.scale >= room }
    }

    var body: some View {
        GeometryReader { proxy in
            let showsNames = namesFit
            ZStack(alignment: .topLeading) {
                ForEach(frames) { frame in
                    label(for: frame, size: proxy.size, showsNames: showsNames)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func label(for frame: PageFrameInfo, size: CGSize, showsNames: Bool) -> some View {
        let rect = viewport.viewRect(of: frame.rect)
        let isVisible = rect.width >= 24 && rect.maxX > 0 && rect.x < size.width && rect.maxY > 0 && rect.y < size.height
        if isVisible, showsNames {
            name(of: frame)
                .font(.caption)
                .fontWeight(frame.ref == selection ? .semibold : .regular)
                .foregroundStyle(frame.ref == selection ? Color.accentColor : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: rect.width, height: Self.lineHeight, alignment: .leading)
                .offset(x: rect.x, y: rect.y - Self.lineHeight - Self.clearance + 1)
        } else if isVisible, frame.ref == selection || frame.ref == hovered {
            capsule(for: frame, rect: rect)
        }
    }

    /// The name of `frame`, with the `link` symbol before it when the frame is a linked copy.
    private func name(of frame: PageFrameInfo) -> Text {
        guard frame.link != nil else { return Text(frame.name) }
        return Text("\(Image(systemName: "link")) \(frame.name)")
    }

    private func capsule(for frame: PageFrameInfo, rect: FrameRect) -> some View {
        let hasRoom = Self.gapAbove(frame, in: frames) * viewport.scale >= Double(Self.capsuleHeight + Self.clearance)
        let inset = Self.capsuleInset
        return name(of: frame)
            .font(.caption)
            .fontWeight(frame.ref == selection ? .semibold : .regular)
            .foregroundStyle(frame.ref == selection ? Color.accentColor : Color.primary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: max(rect.width - 2 * inset, 0), alignment: .leading)
            .padding(.horizontal, inset)
            .frame(height: Self.capsuleHeight)
            .background(.regularMaterial, in: .capsule)
            .offset(x: hasRoom ? rect.x : rect.x + 4, y: hasRoom ? rect.y - Self.capsuleHeight - Self.clearance + 1 : rect.y + 4)
    }
}
