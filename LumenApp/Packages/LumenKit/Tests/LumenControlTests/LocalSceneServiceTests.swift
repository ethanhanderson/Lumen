import Foundation
import LumenEdit
import Testing
@testable import LumenControl
@testable import LumenStore

@Suite("LocalSceneService.run(.editScene)")
struct LocalSceneServiceTests {
    @Test("I-APP-CTL-2: a dry run stores nothing and touches no canvas")
    func dryRunStoresNothing() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        let response = await service.run(retitleRequest(dryRun: true))
        guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return }
        #expect(report.dryRun)
        #expect(!report.persisted && !report.live && !report.undoable)
        #expect(report.applied == 1)
        #expect(report.changedNodes == ["title"])
        #expect(store.commitCount == 0)
        #expect(store.storedDocument == testDocument())
        #expect(canvas.applied.withLock { $0 }.isEmpty)
    }

    @Test("I-APP-CTL-2: with the scene open, persisted and live are true and the undo step is named")
    func persistedAndLiveWithCanvas() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        let response = await service.run(retitleRequest(dryRun: false))
        guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return }
        #expect(report.persisted && report.live && report.undoable && !report.dryRun)
        #expect(report.digest == SceneDigest.of(store.storedDocument))
        #expect(store.commitCount == 1)
        #expect(canvas.applied.withLock { $0 } == ["Retitle"])
    }

    @Test("I-APP-CTL-2: with no app, persisted is true and live and undoable are false")
    func persistedWithoutCanvas() async throws {
        let store = RecordingStore()
        let service = makeLocalService(store: store, canvas: nil)
        let response = await service.run(retitleRequest(dryRun: false))
        guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return }
        #expect(report.persisted)
        #expect(!report.live && !report.undoable)
        #expect(store.commitCount == 1)
    }

    @Test("I-APP-CTL-2: a canvas that shows another scene gives live false")
    func canvasOnAnotherScene() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: SceneRef(library: "lib", scene: "other"))
        let service = makeLocalService(store: store, canvas: canvas)
        let response = await service.run(retitleRequest(dryRun: false))
        guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return }
        #expect(report.persisted && !report.live)
    }

    @Test("I-APP-EDIT-4: the edit reaches the canvas with the digest before the commit as base")
    func canvasGetsTheBaseDigest() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        _ = await service.run(retitleRequest(dryRun: false))
        #expect(canvas.bases.withLock { $0 } == [SceneDigest.of(testDocument())])
    }

    @Test("one edit path: an undo goes to the store with the caller's digest, then to the canvas")
    func undoRunsThroughTheStoreThenTheCanvas() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        let digest = SceneDigest.of(testDocument())
        let response = await service.run(undoRequest(digest: digest))
        guard case .edit(let report) = response else { Issue.record("expected edit, got \(response)"); return }
        #expect(report.persisted && report.live && !report.dryRun)
        #expect(store.undoDigests == [digest])
        #expect(canvas.bases.withLock { $0 } == [digest])
    }

    @Test("I-APP-EDIT-1: a stale digest is a conflict with the actual digest, and nothing changes")
    func staleDigestConflicts() async throws {
        let store = RecordingStore()
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        let stale = SceneDigest(value: "0000000000000000")
        let response = await service.run(retitleRequest(digest: stale, dryRun: false))
        guard case .failure(let failure) = response else { Issue.record("expected failure, got \(response)"); return }
        #expect(failure.code == .conflict)
        #expect(failure.actualDigest == SceneDigest.of(testDocument()))
        #expect(failure.fix.contains("scene.get") || failure.fix.lowercased().contains("read"))
        #expect(store.commitCount == 0)
        #expect(store.storedDocument == testDocument())
        #expect(canvas.applied.withLock { $0 }.isEmpty)
    }

    @Test("a store-side conflict is also a conflict failure, and the canvas is not changed")
    func storeConflictConflicts() async throws {
        let actual = SceneDigest(value: "1111111111111111")
        let store = RecordingStore(commitError: .conflict(expected: SceneDigest.of(testDocument()), actual: actual))
        let canvas = RecordingCanvas(open: testRef)
        let service = makeLocalService(store: store, canvas: canvas)
        let response = await service.run(retitleRequest(dryRun: false))
        guard case .failure(let failure) = response else { Issue.record("expected failure, got \(response)"); return }
        #expect(failure.code == .conflict)
        #expect(failure.actualDigest == actual)
        #expect(canvas.applied.withLock { $0 }.isEmpty)
    }
}
