import XCTest
import CryptoKit
@testable import PenhasEvidence

/// Proposed portable verification boundary; signatures use DER ECDSA/SHA-256.
final class SignedRecordsTests: XCTestCase {
    func testCrashAfterSignedEventCommitQuarantinesSessionWithoutDuplicatingChain() throws {
        for failurePoint in ["session", "transition_cleanup"] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = P256.Signing.PrivateKey()
        let journal = try SignedJournal(root: root.appendingPathComponent("chain"),
            publicKey: key.publicKey.x963Representation, owner: "a",
            sign: { try key.signature(for: $0).derRepresentation })
        var failCheckpoint = false
        let store = try EvidenceStore(root: root, beforeWrite: {
            if $0 == failurePoint && failCheckpoint { throw StoreError.invalid }
        }, signedJournal: { _, _ in journal })
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0]))
        failCheckpoint = true
        XCTAssertThrowsError(try capture.pause())
        XCTAssertEqual(try journal.records().count, 3)
        let reopened = try EvidenceStore(root: root, signedJournal: { _, _ in journal })
        try reopened.recover()
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "needs_user_action")
        XCTAssertTrue(try reopened.recoveryIssues().contains { $0.reason == "signed_transition_uncertain" })
        let committed = try journal.records().map(\.payload)
        try reopened.recover()
        XCTAssertEqual(try journal.records().map(\.payload), committed)
        XCTAssertThrowsError(try reopened.updateSession(session, owner: "a", state: "paused",
            capturedFrames: 1, eventType: "pause"))
        XCTAssertEqual(try journal.records().map(\.payload), committed)
        XCTAssertEqual(try reopened.read(XCTUnwrap(reopened.list(owner: "a").first).id).dropFirst(44), Data([1, 0]))
        }
    }

    func testCaptureCommitsSegmentAndPauseAndStopsOnSigningFailure() throws {
        for failure in ["none", "start", "segment", "pause"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let key = P256.Signing.PrivateKey()
            let journal = try SignedJournal(root: root.appendingPathComponent("chain"),
                publicKey: key.publicKey.x963Representation, owner: "a",
                sign: {
                    let type = (try JSONSerialization.jsonObject(with: $0) as! [String: Any])["type"] as! String
                    if type == failure || (failure == "segment" && type != "start") { throw StoreError.invalid }
                    return try key.signature(for: $0).derRepresentation
                })
            let store = try EvidenceStore(root: root, signedJournal: { _, _ in journal })
            let session = UUID().uuidString
            if failure == "start" {
                XCTAssertThrowsError(try CaptureSession(store: store, owner: "a", session: session,
                    sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10))
                XCTAssertTrue(try journal.records().isEmpty)
                XCTAssertTrue(try store.list(owner: "a").isEmpty)
                try store.recover()
                XCTAssertEqual(try store.session(session, owner: "a").state, "needs_user_action")
                continue
            }
            let capture = try CaptureSession(store: store, owner: "a", session: session,
                                            sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
            try capture.append(Data([1, 0, 2, 0]))
            if failure != "none" {
                XCTAssertThrowsError(try capture.pause())
                XCTAssertEqual(try capture.snapshot().state, "failed")
                XCTAssertTrue(capture.stopped)
                XCTAssertEqual(try journal.records().count, failure == "segment" ? 1 : 2)
                let record = try XCTUnwrap(store.list(owner: "a").first)
                if failure == "segment" { XCTAssertNotEqual(record.status, "pending") }
                XCTAssertEqual(try store.read(record.id).dropFirst(44), Data([1, 0, 2, 0]))
            } else {
                try capture.pause()
                let records = try journal.records()
                XCTAssertEqual(records.count, 3)
                let types = try records.map { (try JSONSerialization.jsonObject(with: $0.payload) as! [String: Any])["type"] as! String }
                XCTAssertEqual(types, ["start", "segment", "pause"])
                let fields = try records.map { try JSONSerialization.jsonObject(with: $0.payload) as! [String: Any] }
                XCTAssertNotEqual(fields[0]["clock_identity"] as? String, "unknown")
                XCTAssertGreaterThan(fields[1]["monotonic_ns"] as! UInt64, fields[0]["monotonic_ns"] as! UInt64)
                XCTAssertEqual(try capture.snapshot().state, "paused")
            }
        }
    }

    func testCompleteManifestAndDurableChainCommit() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/complete-segment-v1.json")
        let key = P256.Signing.PrivateKey()
        let keyID = SHA256.hash(data: key.publicKey.x963Representation).map { String(format: "%02x", $0) }.joined()
        let text = try String(contentsOf: fixture).replacingOccurrences(of: String(repeating: "b", count: 64), with: keyID)
        let payload = try SignedRecords.canonicalize(text)
        try SignedRecords.validateManifest(payload)
        for invalid in [text.replacingOccurrences(of: "\"frames\":2,", with: ""),
                        text.replacingOccurrences(of: "\"audio_bytes\":48", with: "\"audio_bytes\":47"),
                        text.replacingOccurrences(of: "\"source\":\"user\"", with: "\"source\":\"invented\"")] {
            XCTAssertThrowsError(try SignedRecords.validateManifest(SignedRecords.canonicalize(invalid)))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func journal(_ fail: Bool = false) throws -> SignedJournal {
            try SignedJournal(root: root, publicKey: key.publicKey.x963Representation, owner: "account-a",
                              sign: { try key.signature(for: $0).derRepresentation },
                              beforeCommit: { if fail { throw StoreError.invalid } })
        }
        XCTAssertThrowsError(try journal(true).append(payload))
        XCTAssertTrue(try journal().records().isEmpty)
        try journal().append(payload)
        XCTAssertEqual(try journal().records().count, 1)
        XCTAssertThrowsError(try journal().append(payload))
        var event = try JSONSerialization.jsonObject(with: payload) as! [String: Any]
        for field in ["audio_bytes", "audio_sha256", "channels", "codec", "container", "ended_at", "frames", "sample_rate", "started_at"] {
            event.removeValue(forKey: field)
        }
        event["sequence"] = 2; event["type"] = "pause"; event["captured_frames"] = 2
        event["audio_end_at"] = "2026-11-30T12:00:01Z"; event["gap_bounds"] = "estimated"
        event["previous_sha256"] = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let eventPayload = try SignedRecords.canonicalize(String(decoding: JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]), as: UTF8.self))
        try journal().append(eventPayload)
        XCTAssertEqual(try journal().records().count, 2)
        try SignedRecords.verifyChain(journal().records(), publicKey: key.publicKey.x963Representation, owner: "account-a")
        let invalidSigner = try SignedJournal(root: root, publicKey: key.publicKey.x963Representation,
                                             owner: "account-a", sign: { _ in Data([0]) })
        XCTAssertThrowsError(try invalidSigner.append(eventPayload))
        XCTAssertEqual(try journal().records().count, 2)
        try Data("corrupt".utf8).write(to: root.appendingPathComponent("signed-records.json"))
        XCTAssertThrowsError(try journal().records())
        XCTAssertThrowsError(try journal().append(payload))
    }

    func testSharedIndependentKnownAnswer() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/signed-envelope-v1.json")
        let fixture = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: path))
        func hex(_ name: String) throws -> Data {
            let text = try XCTUnwrap(fixture[name])
            var bytes = Data()
            var index = text.startIndex
            while index < text.endIndex {
                let next = text.index(index, offsetBy: 2)
                bytes.append(try XCTUnwrap(UInt8(text[index..<next], radix: 16)))
                index = next
            }
            return bytes
        }
        let payload = Data(try XCTUnwrap(fixture["payload"]).utf8)
        XCTAssertEqual(Data(SHA256.hash(data: payload)), try hex("sha256"))
        XCTAssertEqual(try SignedRecords.canonicalize(String(decoding: payload, as: UTF8.self)), payload)
        try SignedRecords.verifyChain([SignedRecord(payload: payload, signature: try hex("signature"))],
                                      publicKey: try hex("public_key"), owner: "account-a")
    }

    private let first = #"{"owner":"account-a","previous_sha256":"","schema":1,"sequence":1,"session_id":"session-a","type":"segment"}"#

    func testCanonicalManifestIsIndependentOfInputKeyOrder() throws {
        let reordered = #"{"type":"segment","session_id":"session-a","sequence":1,"schema":1,"previous_sha256":"","owner":"account-a"}"#
        XCTAssertEqual(try SignedRecords.canonicalize(reordered), Data(first.utf8))
        XCTAssertThrowsError(try SignedRecords.canonicalize(#"{"sequence":1,"sequence":2}"#))
    }

    func testSignedChainRejectsAlterationReorderingMissingRecordsAndWrongOwner() throws {
        let key = P256.Signing.PrivateKey()
        func signed(_ payload: String) throws -> SignedRecord {
            SignedRecord(payload: Data(payload.utf8),
                         signature: try key.signature(for: Data(payload.utf8)).derRepresentation)
        }
        let hash = SHA256.hash(data: Data(first.utf8)).map { String(format: "%02x", $0) }.joined()
        let second = "{\"owner\":\"account-a\",\"previous_sha256\":\"\(hash)\",\"schema\":1,\"sequence\":2,\"session_id\":\"session-a\",\"type\":\"interruption_begin\"}"
        let a = try signed(first)
        let b = try signed(second)
        let publicKey = key.publicKey.x963Representation
        XCTAssertNoThrow(try SignedRecords.verifyChain([a, b], publicKey: publicKey, owner: "account-a"))
        for chain in [[b, a], [b], [a, a], [a, b, b]] {
            XCTAssertThrowsError(try SignedRecords.verifyChain(chain, publicKey: publicKey, owner: "account-a"))
        }
        XCTAssertThrowsError(try SignedRecords.verifyChain([a, b], publicKey: publicKey, owner: "account-b"))
        let altered = SignedRecord(payload: Data(first.replacingOccurrences(of: "segment", with: "pause").utf8),
                                   signature: a.signature)
        XCTAssertThrowsError(try SignedRecords.verifyChain([altered], publicKey: publicKey, owner: "account-a"))
        var corruptSignature = a.signature
        corruptSignature[corruptSignature.count - 1] ^= 1
        XCTAssertThrowsError(try SignedRecords.verifyChain(
            [SignedRecord(payload: a.payload, signature: corruptSignature)], publicKey: publicKey, owner: "account-a"))
        let brokenLink = try signed(second.replacingOccurrences(of: hash, with: String(repeating: "0", count: 64)))
        XCTAssertThrowsError(try SignedRecords.verifyChain([a, brokenLink], publicKey: publicKey, owner: "account-a"))
    }
}
