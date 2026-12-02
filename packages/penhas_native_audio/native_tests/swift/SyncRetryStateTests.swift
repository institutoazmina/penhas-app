import XCTest
@testable import PenhasEvidence

final class SyncRetryStateTests: XCTestCase {
    func testServerBackpressurePersistsAcrossRelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = SyncRetryState(root: root)
        try state.failure(status: 503, nowMs: 1000, retryAfterSeconds: 900)
        XCTAssertEqual(try SyncRetryState(root: root).snapshot()["nextRetryAtMs"] as? Double, 901000)
        try state.reset()
        try state.failure(status: 429, nowMs: 1000, retryAfterSeconds: -1)
        XCTAssertEqual(try state.snapshot()["nextRetryAtMs"] as? Double, 61000)
    }
    func testRetryAndCredentialBlockSurviveRelaunchAndFailedCommit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = SyncRetryState(root: root)
        try state.failure(status: 503, nowMs: 1000)
        XCTAssertEqual(try SyncRetryState(root: root).snapshot()["status"] as? String, "waiting_retry")
        XCTAssertEqual(try state.snapshot()["nextRetryAtMs"] as? Double, 61000)
        let broken = SyncRetryState(root: root, checkpoint: { throw StoreError.invalid })
        XCTAssertThrowsError(try broken.failure(status: 401, nowMs: 2000))
        XCTAssertEqual(try state.snapshot()["attempts"] as? Int, 1)
        try state.failure(status: 401, nowMs: 2000)
        let reopened = SyncRetryState(root: root)
        XCTAssertEqual(try reopened.snapshot()["status"] as? String, "action_required")
        XCTAssertEqual(try reopened.snapshot()["reason"] as? String, "credentials")
        try reopened.reset()
        XCTAssertEqual(try state.snapshot()["status"] as? String, "pending")
        try state.failure(status: 200, nowMs: 3000)
        XCTAssertEqual(try state.snapshot()["reason"] as? String, "invalid_receipt")
    }
}
