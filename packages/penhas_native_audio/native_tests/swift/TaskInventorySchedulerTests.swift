import XCTest
@testable import PenhasEvidence

final class TaskInventorySchedulerTests: XCTestCase {
    func testCancellationRejectsOldInventoryAndRelaunchPreservesActiveTask() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID().uuidString
        let id = "signed:\(session)"
        let directory = root.appendingPathComponent("signed/\(String(repeating: "a", count: 64))/\(session)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let body = directory.appendingPathComponent("signed-upload.body")
        try Data("active request".utf8).write(to: body)
        let store = try EvidenceStore(root: root)
        var callbacks: [(Set<String>) -> Void] = []
        var cleaned: [Set<String>] = []
        var scheduled = 0
        let scheduler = TaskInventoryScheduler(inventory: { callbacks.append($0) }, apply: { active in
            cleaned.append(active)
            do { try store.cleanupStaging(activeIDs: active) }
            catch { XCTFail("Cleanup failed: \(error)") }
            if active.contains(id) { return [] }
            scheduled += 1
            return [id]
        })
        scheduler.request()
        scheduler.pause()
        callbacks.removeFirst()([])
        XCTAssertTrue(cleaned.isEmpty)
        XCTAssertEqual(scheduled, 0)
        scheduler.resume()
        callbacks.removeFirst()([id]) // Restored background task.
        XCTAssertEqual(cleaned, [[id]])
        XCTAssertEqual(try Data(contentsOf: body), Data("active request".utf8))
        XCTAssertEqual(scheduled, 0)
        scheduler.request()
        callbacks.removeFirst()([]) // Task left OS inventory; completion is queued.
        XCTAssertEqual(cleaned.last, [id])
        XCTAssertEqual(try Data(contentsOf: body), Data("active request".utf8))
        XCTAssertEqual(scheduled, 0)
        scheduler.completed(id)
        callbacks.removeFirst()([])
        XCTAssertEqual(scheduled, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: body.path))
        scheduler.request()
        callbacks.removeFirst()([]) // Newly created task not yet in OS snapshot.
        XCTAssertEqual(scheduled, 1)
    }

    func testConcurrentRefreshDiscardsStaleSnapshotBeforeCleanup() {
        var callbacks: [(Set<String>) -> Void] = []
        var cleaned: [Set<String>] = []
        let scheduler = TaskInventoryScheduler(inventory: { callbacks.append($0) }, apply: {
            cleaned.append($0); return []
        })
        scheduler.request()
        scheduler.request()
        callbacks.removeFirst()([])
        XCTAssertTrue(cleaned.isEmpty)
        XCTAssertEqual(callbacks.count, 1)
        callbacks.removeFirst()(["signed:active"])
        XCTAssertEqual(cleaned, [["signed:active"]])
        scheduler.request()
        scheduler.completed("signed:active")
        callbacks.removeFirst()(["signed:active"]) // Snapshot predates completion.
        XCTAssertEqual(cleaned.count, 1)
        callbacks.removeFirst()([])
        XCTAssertEqual(cleaned.last, [])
    }
}
