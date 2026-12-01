import XCTest
@testable import PenhasEvidence

final class EvidenceStoreTests: XCTestCase {
    func testUploadFailureAndReceiptBothRetainOriginalAcrossRelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0, 2, 0])); try store.finish(id)
        let original = try store.read(id)
        try store.receiveUpload(id, status: 503, body: Data("unavailable".utf8))
        XCTAssertEqual(try store.evidence(id).status, "pending")
        try store.receiveUpload(id, status: 200, body: Data("{\"success\":0}".utf8))
        XCTAssertEqual(try store.evidence(id).status, "pending")
        try store.receiveUpload(id, status: 200, body: Data("{\"success\":1,\"data\":{\"id\":42,\"original_sha256\":\"wrong\"}}".utf8))
        XCTAssertEqual(try store.evidence(id).status, "pending")
        let checksum = try store.evidence(id).sha256
        try store.receiveUpload(id, status: 200, body: Data("{\"success\":1,\"data\":{\"id\":42,\"original_sha256\":\"\(checksum)\"}}".utf8))
        let reopened = try EvidenceStore(root: root)
        XCTAssertEqual(try reopened.evidence(id).status, "uploaded")
        XCTAssertEqual(try reopened.evidence(id).receipt, "42")
        XCTAssertEqual(try reopened.read(id), original)
    }

    func testRecoveryRepairsUnfinishedAudioWithoutMixingAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = try store.begin(owner: "account-a", session: UUID().uuidString, sequence: 1, sampleRate: 16000)
        try store.append(id, pcm: Data([1, 0, 2, 0]))
        let reopened = try EvidenceStore(root: root)
        try reopened.recover()
        XCTAssertTrue(try reopened.list(owner: "account-b").isEmpty)
        XCTAssertTrue(try reopened.evidence(id).recovered)
        XCTAssertEqual(try reopened.evidence(id).status, "pending")
        XCTAssertEqual(try reopened.read(id).suffix(4), Data([1, 0, 2, 0]))
        try reopened.recover()
        XCTAssertEqual(try reopened.read(id).count, 48)
    }

    func testFinalizedRecordingSurvivesReopeningWithOriginalSamples() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root)
        let id = try store.begin(owner: "account-a", session: UUID().uuidString, sequence: 1, sampleRate: 16000)
        let samples = Data([0, 0, 255, 127, 0, 128, 1, 0])
        try store.append(id, pcm: samples)
        try store.finish(id)

        let reopened = try EvidenceStore(root: root)
        let recordings = try reopened.list(owner: "account-a")
        XCTAssertEqual(recordings.count, 1)
        XCTAssertEqual(recordings[0].status, "pending")
        let wav = try reopened.read(id)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(wav.count, 52)
        XCTAssertEqual(wav.suffix(8), samples)
    }
}
