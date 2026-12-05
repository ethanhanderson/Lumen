import Metal
import XCTest
@testable import LumenEngine

/// Written from the contract of `ShaderRenderer.updateScene(json:)` (I-REN-11). They trap on the stub until the body exists.
final class SceneUpdateTests: XCTestCase {
    private let size = RenderSize(width: 480, height: 270)

    /// FNV-1a over the linear float pixels, the hash `lumenctl bench` prints.
    private func hash(_ readback: FrameReadback) -> UInt64 {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        readback.pixels.withUnsafeBytes { bytes in
            for byte in bytes { value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        }
        return value
    }

    /// The scene file with the text of its first `Text` node changed.
    private func editedJSON(_ id: String) throws -> Data {
        let original = try Data(contentsOf: Fixtures.sceneURL(id))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var changed = false
        func visit(_ node: inout [String: Any]) {
            if !changed, node["type"] as? String == "Text", var props = node["props"] as? [String: Any], props["text"] is String {
                props["text"] = "Edited"
                node["props"] = props
                changed = true
                return
            }
            guard var children = node["children"] as? [[String: Any]] else { return }
            for index in children.indices where !changed { visit(&children[index]) }
            node["children"] = children
        }
        visit(&root)
        if !changed, var graph = root["root"] as? [String: Any] {
            visit(&graph)
            root["root"] = graph
        }
        XCTAssertTrue(changed, "\(id) has a Text node to edit")
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func frameHash(_ renderer: ShaderRenderer, at time: Double) throws -> UInt64 {
        renderer.setTime(time)
        return hash(try renderer.readLinearPixels(from: renderer.renderOffscreen(size: size)))
    }

    func testUpdateSceneEqualsSetSceneForAnEditedText() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper", "youtube"] {
            let edited = try editedJSON(id)
            for time in [0.0, 6.0] {
                let updated = try Fixtures.renderer(id)
                updated.setRenderSize(size)
                _ = try frameHash(updated, at: time)
                try updated.updateScene(json: edited)

                let reloaded = try Fixtures.renderer(id)
                reloaded.setRenderSize(size)
                _ = try frameHash(reloaded, at: time)
                try reloaded.setScene(json: edited)

                XCTAssertEqual(try frameHash(updated, at: time), try frameHash(reloaded, at: time),
                               "\(id) at t=\(time): updateScene equals setScene (I-REN-11)")
            }
        }
    }

    // MARK: Every valid input: the result equals setScene (I-REN-11)

    /// The child-index path of the first leaf node whose id no timeline track names (never the root), depth first.
    private func leafNode(in root: [String: Any], timelineText: String) -> [Int]? {
        func find(_ node: [String: Any], _ path: [Int], leafOnly: Bool) -> [Int]? {
            let children = node["children"] as? [[String: Any]] ?? []
            for (index, child) in children.enumerated() {
                if let found = find(child, path + [index], leafOnly: leafOnly) { return found }
            }
            let id = node["id"] as? String ?? ""
            let isCandidate = !path.isEmpty && !timelineText.contains("\"\(id)") && (!leafOnly || children.isEmpty)
            return isCandidate ? path : nil
        }
        return find(root, [], leafOnly: true)
    }

    private func mutate(_ id: String, _ change: (inout [String: Any], String) throws -> Void) throws -> Data {
        let original = try Data(contentsOf: Fixtures.sceneURL(id))
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let timeline = String(decoding: try JSONSerialization.data(withJSONObject: root["timeline"] ?? [:]), as: UTF8.self)
        try change(&root, timeline)
        return try JSONSerialization.data(withJSONObject: root)
    }

    /// Removes or renames the node at the child-index `path` below `root["root"]`.
    private func editNode(_ root: inout [String: Any], path: [Int], remove: Bool, rename: Bool) throws {
        func edit(_ node: inout [String: Any], _ path: ArraySlice<Int>) {
            guard let index = path.first, var children = node["children"] as? [[String: Any]] else { return }
            if path.count == 1 {
                if remove { children.remove(at: index) } else if rename { children[index]["id"] = (children[index]["id"] as? String ?? "node") + "-renamed" }
            } else {
                edit(&children[index], path.dropFirst())
            }
            node["children"] = children
        }
        var graph = try XCTUnwrap(root["root"] as? [String: Any])
        edit(&graph, path[...])
        root["root"] = graph
    }

    private func assertUpdateEqualsSet(_ id: String, _ edited: Data, _ label: String) throws {
        for time in [0.0, 6.0] {
            let updated = try Fixtures.renderer(id)
            updated.setRenderSize(size)
            _ = try frameHash(updated, at: time)
            try updated.updateScene(json: edited)

            let reloaded = try Fixtures.renderer(id)
            reloaded.setRenderSize(size)
            _ = try frameHash(reloaded, at: time)
            try reloaded.setScene(json: edited)

            XCTAssertEqual(try frameHash(updated, at: time), try frameHash(reloaded, at: time), "\(id) \(label) at t=\(time): updateScene equals setScene (I-REN-11)")
        }
    }

    func testUpdateSceneEqualsSetSceneForARenamedNode() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper"] {
            let edited = try mutate(id) { root, timeline in
                let path = try XCTUnwrap(leafNode(in: try XCTUnwrap(root["root"] as? [String: Any]), timelineText: timeline), "\(id) has an untargeted node")
                try editNode(&root, path: path, remove: false, rename: true)
            }
            try assertUpdateEqualsSet(id, edited, "renamed node")
        }
    }

    func testUpdateSceneEqualsSetSceneForACanvasSizeChange() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper"] {
            let edited = try mutate(id) { root, _ in
                var canvas = try XCTUnwrap(root["canvas"] as? [String: Any])
                canvas["width"] = 1280
                canvas["height"] = 720
                root["canvas"] = canvas
            }
            try assertUpdateEqualsSet(id, edited, "canvas 1280x720")
        }
    }

    func testUpdateSceneEqualsSetSceneForARemovedNode() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        for id in ["welcome", "supper"] {
            let edited = try mutate(id) { root, timeline in
                let path = try XCTUnwrap(leafNode(in: try XCTUnwrap(root["root"] as? [String: Any]), timelineText: timeline), "\(id) has an untargeted leaf")
                try editNode(&root, path: path, remove: true, rename: false)
            }
            try assertUpdateEqualsSet(id, edited, "removed node")
        }
    }

    func testUpdateSceneKeepsTheClock() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try Fixtures.renderer("welcome")
        renderer.setTime(6.5)
        try renderer.updateScene(json: try editedJSON("welcome"))
        XCTAssertEqual(renderer.timeSeconds, 6.5)
    }

    func testUnchangedDocumentReusesEveryStep() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let renderer = try Fixtures.renderer("supper")
        renderer.setRenderSize(size)
        _ = try frameHash(renderer, at: 0)
        _ = try frameHash(renderer, at: 0)
        try renderer.updateScene(json: try Data(contentsOf: Fixtures.sceneURL("supper")))
        _ = try frameHash(renderer, at: 0)
        let counts = renderer.lastFrameStepCounts
        XCTAssertEqual(counts.executed, 1, "only the step that writes the destination runs again after an unchanged update (planFrame always runs it, also in a steady state without any update)")
        XCTAssertGreaterThan(counts.skipped, 0)
    }
}
