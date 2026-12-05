import Foundation
import LumenComponents
import LumenEdit
import LumenStore
import Synchronization

/// What the page view needs to know about one dynamic frame (`SceneMotion.isDynamic`, I-APP-PAGE-5).
struct FrameMotionInfo: Sendable, Equatable {
    /// The time in seconds after which the animation repeats (`SceneMotion.loopDuration`). nil: the clock runs on with no wrap.
    var loopDuration: Double?
}

/// One scene to classify: the frame, the digest that the verdict is cached by, and the scene JSON that the app holds in memory.
struct MotionItem: Sendable {
    var ref: SceneRef
    var digest: SceneDigest
    var json: Data
}

/// Decides which scenes of a page are dynamic, and remembers the verdict for each scene digest.
///
/// Rules:
/// - `classify` decodes scene JSON, so call it off the main thread (I-APP-RUN-1 is not at risk: it never calls `ShaderRenderer`).
/// - A scene whose JSON does not decode is not dynamic.
/// - The cache holds at most `limit` digests; it is cleared when it grows beyond that.
final class SceneMotionIndex: Sendable {
    private struct Verdict {
        var info: FrameMotionInfo?
    }

    private let verdicts = Mutex<[String: Verdict]>([:])
    private static let limit = 1024

    /// The dynamic frames among `items`, each with its loop.
    /// - Ensures: a digest that was classified before is not decoded again.
    func classify(_ items: [MotionItem]) -> [SceneRef: FrameMotionInfo] {
        var found: [SceneRef: FrameMotionInfo] = [:]
        for item in items {
            if let info = verdict(for: item).info { found[item.ref] = info }
        }
        return found
    }

    private func verdict(for item: MotionItem) -> Verdict {
        let key = item.digest.value
        if let known = verdicts.withLock({ $0[key] }) { return known }
        let made = Verdict(info: Self.decide(item.json))
        verdicts.withLock { cache in
            if cache.count >= Self.limit { cache.removeAll() }
            cache[key] = made
        }
        return made
    }

    private static func decide(_ json: Data) -> FrameMotionInfo? {
        guard let document = try? SceneStore.decoder().decode(SceneDocument.self, from: json), SceneMotion.isDynamic(document) else { return nil }
        return FrameMotionInfo(loopDuration: SceneMotion.loopDuration(document))
    }
}
