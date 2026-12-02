import XCTest
import CryptoKit
@testable import PenhasEvidence

final class SignedDeliveryRecoveryTests: XCTestCase {
    // Offline fixture: prepare writes a request body but never connects to this host.
    private static let endpoint = "https://example.test/me/audios"

    func testAuditOnlyQueueSurvivesRelaunchUntilReceiptConfirmation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = P256.Signing.PrivateKey()
        let journal = try SignedJournal(root: root.appendingPathComponent("chain"),
            publicKey: key.publicKey.x963Representation, owner: "owner",
            sign: { try key.signature(for: $0).derRepresentation })
        func reopen() throws -> EvidenceStore {
            try EvidenceStore(root: root, signedJournal: { _, _ in journal })
        }
        let store = try reopen()
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "owner", session: session,
                                         sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.pause()
        XCTAssertTrue(try store.list(owner: "owner").isEmpty)
        XCTAssertEqual(try store.auditQueue(owner: "owner").first?["syncStatus"] as? String, "pending")
        XCTAssertTrue(try store.auditQueue(owner: "other").isEmpty)
        let delivery = SignedDelivery(store: store, journal: journal, session: session)
        try delivery.retryState.failure(status: 401)
        XCTAssertEqual(try reopen().auditQueue(owner: "owner").first?["syncStatus"] as? String, "action_required")
        try delivery.retryState.reset(confirmed: true) // A stale hint is not a receipt.
        XCTAssertEqual(try store.auditQueue(owner: "owner").count, 1)
        let registration: [String: Any] = ["owner": "owner",
            "key_id": SHA256.hash(data: key.publicKey.x963Representation).map { String(format: "%02x", $0) }.joined()]
        try delivery.receive(status: 200, body: JSONSerialization.data(withJSONObject: registration))
        for record in try journal.records() {
            let fields = try JSONSerialization.jsonObject(with: record.payload) as! [String: Any]
            let receipt: [String: Any] = ["id": UUID().uuidString, "session": session,
                "sequence": fields["sequence"]!, "bytes": record.payload.count, "objectVersion": NSNull(),
                "sha256": SHA256.hash(data: record.payload).map { String(format: "%02x", $0) }.joined(),
                "receivedAt": "2026-01-01T00:00:00Z"]
            try delivery.receive(status: 200, body: JSONSerialization.data(withJSONObject: receipt))
        }
        XCTAssertTrue(try reopen().auditQueue(owner: "owner").isEmpty)
    }
    func testReceiptCommitFailuresRecoverWithoutFalseConfirmation() throws {
        for failure in ["receipt_commit", "audio_confirmation", "offline", "disk_busy", "expired_credentials", "legacy_expired_credentials", "invalid_receipt"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let key = P256.Signing.PrivateKey()
            let journal = try SignedJournal(root: root.appendingPathComponent("chain"),
                publicKey: key.publicKey.x963Representation, owner: "owner",
                sign: { try key.signature(for: $0).derRepresentation })
            let store = try EvidenceStore(root: root, encryptionKey: { Data(repeating: 42, count: 32) },
                                          signedJournal: { _, _ in journal })
            let session = UUID().uuidString
            let capture = try CaptureSession(store: store, owner: "owner", session: session,
                                             sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
            try capture.append(Data(repeating: 1, count: 16000)); try capture.pause()
            let id = try XCTUnwrap(store.list(owner: "owner").first).id
            var fail = false
            let delivery = SignedDelivery(store: store, journal: journal, session: session, checkpoint: {
                if fail && $0 == failure { throw StoreError.invalid }
            })
            let registration: [String: Any] = ["owner": "owner",
                "key_id": SHA256.hash(data: key.publicKey.x963Representation).map { String(format: "%02x", $0) }.joined()]
            try delivery.receive(status: 200, body: JSONSerialization.data(withJSONObject: registration))
            let start = try XCTUnwrap(journal.records().first)
            try delivery.receive(status: 200, body: JSONSerialization.data(withJSONObject: [
                "id": UUID().uuidString, "session": session, "sequence": 1,
                "sha256": SHA256.hash(data: start.payload).map { String(format: "%02x", $0) }.joined(),
                "bytes": start.payload.count, "objectVersion": NSNull(), "receivedAt": "2026-01-01T00:00:00Z"
            ]))
            let record = try journal.records()[1]
            let receipt: [String: Any] = ["id": UUID().uuidString, "session": session, "sequence": 2,
                "sha256": SHA256.hash(data: record.payload).map { String(format: "%02x", $0) }.joined(),
                "bytes": 16044, "objectVersion": "version-1", "receivedAt": "2026-01-01T00:00:00Z"]
            let body = try JSONSerialization.data(withJSONObject: receipt)
            let original = try store.read(id)
            fail = true
            let status: Int
            switch failure {
            case "offline", "disk_busy": status = 503
            case "expired_credentials": status = 401
            case "legacy_expired_credentials": status = 400
            default: status = 200
            }
            let responseBody: Data
            switch failure {
            case "invalid_receipt": responseBody = Data("{}".utf8)
            case "disk_busy": responseBody = Data("{\"error\":\"upload_disk_busy\"}".utf8)
            case "legacy_expired_credentials": responseBody = Data("{\"error\":\"expired_jwt\"}".utf8)
            default: responseBody = body
            }
            let earliestRetry = Date().timeIntervalSince1970 * 1000 + 900000
            XCTAssertThrowsError(try delivery.receive(status: status,
                body: responseBody,
                retryAfterSeconds: failure == "disk_busy" ? 900 : nil))
            if failure.contains("expired_credentials") {
                XCTAssertEqual(try delivery.retryState.snapshot()["reason"] as? String, "credentials")
            }
            XCTAssertEqual(try store.evidence(id).status, "pending", failure)
            XCTAssertEqual(try store.read(id).count, 16044)
            let reopened = SignedDelivery(store: store, journal: journal, session: session)
            if failure == "disk_busy" {
                let state = try XCTUnwrap(reopened.pendingState())
                XCTAssertEqual(state["status"] as? String, "waiting_retry")
                XCTAssertGreaterThanOrEqual(state["nextRetryAtMs"] as! Double, earliestRetry)
                XCTAssertEqual(try store.read(id), original)
            }
            let retry = try XCTUnwrap(reopened.prepare(endpoint: Self.endpoint))
            XCTAssertTrue(retry.contentType.hasPrefix("multipart/form-data; boundary="))
            let bytes = try Data(contentsOf: retry.file)
            let headerEnd = try XCTUnwrap(bytes.range(of: Data("\r\n\r\n".utf8))).upperBound
            let payloadEnd = try XCTUnwrap(bytes.range(of: Data("\r\n--".utf8), in: headerEnd..<bytes.endIndex)).lowerBound
            let payload = try JSONSerialization.jsonObject(with: bytes[headerEnd..<payloadEnd]) as! [String: Any]
            XCTAssertEqual(payload["sequence"] as? Int, failure == "audio_confirmation" ? 3 : 2)
            if failure != "audio_confirmation" {
                XCTAssertEqual(try store.evidence(id).status, "pending")
                try reopened.receive(status: 200, body: body)
            }
            XCTAssertEqual(try store.evidence(id).status, "uploaded")
            XCTAssertEqual(try journal.records().count, 3)
        }
    }
}
