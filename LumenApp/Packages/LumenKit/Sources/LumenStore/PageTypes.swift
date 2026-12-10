import CryptoKit
import Foundation
import LumenComponents
import LumenEdit

// A page is a category of a library, shown as a canvas of frames (`LumenComponents/PageCanvas.swift`).
// These are the values that leave the store for a page (I-APP-DB-1: Sendable snapshots only).

/// The identity of one page state: its scenes, their order, and the sizes of their frames. A reader gets it with the page;
/// a writer sends it back (the same rule as `SceneDigest`, I-APP-EDIT-1).
public struct PageDigest: Hashable, Codable, Sendable, CustomStringConvertible {
    /// 16 lowercase hex characters.
    public let value: String

    public init(value: String) {
        self.value = value
    }

    /// The digest of a page.
    /// - Ensures: it changes when a frame is added, removed, reordered, or resized (a scene edit that changes the canvas size). Any
    ///   other scene edit does not change it (a scene has its own digest).
    /// - Ensures: the position of a frame is NOT part of it: the positions are computed from the sizes and the order. Two pages with
    ///   the same scene ids in the same order and the same frame widths and heights have the same digest. An empty page has a digest
    ///   too (16 hex characters).
    /// - Ensures: the hash input is the scene ids in order, each followed by the two numbers `width` and `height` of its rect.
    public static func of(_ frames: [PageFrame]) -> PageDigest {
        var bytes = Data()
        func append(_ number: UInt64) {
            withUnsafeBytes(of: number.bigEndian) { bytes.append(contentsOf: $0) }
        }
        func append(_ value: Double) {
            append(value.bitPattern)
        }
        for frame in frames {
            let id = Data(frame.sceneID.utf8)
            append(UInt64(id.count))
            bytes.append(id)
            append(frame.rect.width)
            append(frame.rect.height)
        }
        let hex = SHA256.hash(data: bytes).prefix(8).map { byte -> String in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }
        return PageDigest(value: hex.joined())
    }

    public init(from decoder: Decoder) throws {
        value = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public var description: String { value }
}

/// One frame of a page with what a canvas or an agent needs to show and name it.
public struct PageFrameInfo: Codable, Equatable, Sendable, Identifiable {
    public var ref: SceneRef
    public var name: String
    public var kind: SceneMeta.Kind
    /// The frame on the page, in scene pixels, from `PageLayout.automatic` at the default aspect. Its size is the scene canvas size.
    public var rect: FrameRect
    /// The digest of the scene document: a cached picture of the frame is valid for this digest only.
    public var sceneDigest: SceneDigest
    public var origin: SceneOrigin
    /// The source of a linked copy (I-APP-LINK-1); nil for a frame that is not a linked copy. The app marks a linked frame.
    public var link: SceneRef?

    public var id: String { ref.description }

    public init(ref: SceneRef, name: String, kind: SceneMeta.Kind, rect: FrameRect, sceneDigest: SceneDigest, origin: SceneOrigin, link: SceneRef? = nil) {
        self.link = link
        self.ref = ref
        self.name = name
        self.kind = kind
        self.rect = rect
        self.sceneDigest = sceneDigest
        self.origin = origin
    }
}

/// One page: its category, its frames in draw order (back to front = scene order), and its digest.
public struct PageSnapshot: Codable, Equatable, Sendable {
    public var category: CategorySummary
    public var frames: [PageFrameInfo]
    /// The smallest rectangle that holds every frame. nil for an empty page.
    public var bounds: FrameRect?
    public var digest: PageDigest

    public init(category: CategorySummary, frames: [PageFrameInfo], bounds: FrameRect?, digest: PageDigest) {
        self.category = category
        self.frames = frames
        self.bounds = bounds
        self.digest = digest
    }
}

