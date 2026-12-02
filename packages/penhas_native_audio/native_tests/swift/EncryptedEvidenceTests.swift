import XCTest
@testable import PenhasEvidence

/// Ticket 05 contract at the existing native store/session boundary.
/// Keys here are disposable fixtures, never application key material.
final class EncryptedEvidenceTests: XCTestCase {
    func testLegacyMigrationRetainsOriginalThroughFailuresAndResumes() throws {
        for failure in ["key", "migration_metadata", "migration_cleanup", "none"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let legacy = try EvidenceStore(root: root)
            let id = try legacy.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
            try legacy.append(id, pcm: Data([1, 0, 2, 0])); try legacy.finish(id)
            let original = try legacy.read(id)
            let hash = try legacy.evidence(id).sha256
            try legacy.receiveUpload(id, status: 200, body: Data("{\"success\":1,\"data\":{\"id\":42,\"original_sha256\":\"\(hash)\"}}".utf8))
            let migrating = try EvidenceStore(root: root, beforeWrite: {
                if $0 == failure { throw StoreError.invalid }
            }, encryptionKey: {
                if failure == "key" { throw StoreError.invalid }
                return self.key
            })
            try migrating.recover()
            if failure != "none" {
                XCTAssertEqual(try Data(contentsOf: legacy.audioURL(id)), original)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: try legacy.audioURL(id).path))
            }
            let reopened = try EvidenceStore(root: root, encryptionKey: { self.key })
            try reopened.recover()
            XCTAssertEqual(try reopened.read(id), original)
            XCTAssertEqual(try reopened.evidence(id).status, "uploaded")
            XCTAssertEqual(try reopened.evidence(id).receipt, "42")
            XCTAssertFalse(FileManager.default.fileExists(atPath: try legacy.audioURL(id).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(id)/audio.penc").path))
            try reopened.recover()
            XCTAssertEqual(try reopened.read(id), original)
        }
    }

    func testUnavailableKeyRecoveryIsOwnerScopedAndReversibleWithoutDeletingEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0])); try capture.stop()
        let id = try XCTUnwrap(store.list(owner: "a").first).id
        let path = root.appendingPathComponent("\(id)/audio.penc")
        let original = try Data(contentsOf: path)
        let locked = try EvidenceStore(root: root, encryptionKey: { throw StoreError.invalid })
        try locked.recover()
        XCTAssertEqual(try locked.evidence(id).status, "inaccessible")
        XCTAssertEqual(try locked.session(session, owner: "a").state, "needs_user_action")
        XCTAssertEqual(try locked.warningHistory(owner: "a").first?["reason"], "encrypted_audio_inaccessible")
        XCTAssertTrue(try locked.warningHistory(owner: "b").isEmpty)
        XCTAssertTrue(try locked.list(owner: "b").isEmpty)
        XCTAssertThrowsError(try UploadBody.prepare(store: locked, id: id, owner: "a"))
        try locked.recover()
        XCTAssertEqual(try locked.warningHistory(owner: "a").count, 1)
        XCTAssertEqual(try Data(contentsOf: path), original)
        let unlocked = try EvidenceStore(root: root, encryptionKey: { self.key })
        try unlocked.recover()
        XCTAssertEqual(try unlocked.evidence(id).status, "pending")
        XCTAssertEqual(try unlocked.session(session, owner: "a").state, "needs_user_action")
        XCTAssertEqual(try unlocked.read(id).dropFirst(44), Data([1, 0]))
        XCTAssertEqual(try Data(contentsOf: path), original)
    }

    func testUploadCompletionAndRelaunchRemoveOnlyDisposableStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0])); try store.finish(id)
        let original = try store.read(id)
        let ciphertext = try Data(contentsOf: root.appendingPathComponent("\(id)/audio.penc"))
        var body = try UploadBody.prepare(store: store, id: id, owner: "a")
        try store.receiveUpload(id, status: 503, body: Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: body.file.path))
        XCTAssertEqual(try store.evidence(id).status, "pending")
        body = try UploadBody.prepare(store: store, id: id, owner: "a")
        let reopened = try EvidenceStore(root: root, encryptionKey: { self.key })
        try reopened.cleanupStaging(activeIDs: [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: body.file.path))
        try reopened.cleanupStaging(activeIDs: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: body.file.path))
        body = try UploadBody.prepare(store: reopened, id: id, owner: "a")
        let hash = try reopened.evidence(id).sha256
        try reopened.receiveUpload(id, status: 200,
            body: Data("{\"success\":1,\"data\":{\"id\":42,\"original_sha256\":\"\(hash)\"}}".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: body.file.path))
        XCTAssertEqual(try reopened.read(id), original)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("\(id)/audio.penc")), ciphertext)
    }

    func testUnavailableKeyPreventsNewCaptureWithoutReplacingRetainedEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let capture = try CaptureSession(store: store, owner: "a", session: UUID().uuidString,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data([1, 0])); try capture.stop()
        let id = try XCTUnwrap(store.list(owner: "a").first).id
        let ciphertext = try Data(contentsOf: root.appendingPathComponent("\(id)/audio.penc"))
        let locked = try EvidenceStore(root: root, encryptionKey: { throw StoreError.invalid })
        XCTAssertThrowsError(try CaptureSession(store: locked, owner: "a", session: UUID().uuidString,
                                               sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10))
        XCTAssertEqual(try locked.sessions(owner: "a").count, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("\(id)/audio.penc")), ciphertext)
        let unlocked = try EvidenceStore(root: root, encryptionKey: { self.key })
        XCTAssertEqual(try unlocked.read(id).dropFirst(44), Data([1, 0]))
    }

    private let key = Data(repeating: 0x37, count: 32)

    func testFinalizedAudioIsEncryptedAndAuthenticatedReadPreservesOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let session = UUID().uuidString
        let pcm = Data(repeating: 0x51, count: 16000)
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(pcm)
        try capture.stop()
        let record = try XCTUnwrap(store.list(owner: "a").first)
        let folder = root.appendingPathComponent(record.id)
        let encrypted = try Data(contentsOf: folder.appendingPathComponent("audio.penc"))
        XCTAssertFalse(encrypted.starts(with: Data("RIFF".utf8)))
        XCTAssertNil(encrypted.range(of: pcm))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("audio.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("capture.part").path))
        let reopened = try EvidenceStore(root: root, encryptionKey: { self.key })
        let original = try reopened.read(record.id)
        XCTAssertEqual(original.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(original.dropFirst(44), pcm)
        XCTAssertEqual(original.count, 16044)
        XCTAssertEqual(try reopened.evidence(record.id).sha256, record.sha256)
        XCTAssertTrue(try reopened.list(owner: "b").isEmpty)
    }

    func testTamperedCiphertextCannotBeReadOrStagedForUpload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0, 2, 0]))
        try store.finish(id)
        let path = root.appendingPathComponent("\(id)/audio.penc")
        var bytes = try Data(contentsOf: path)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: path)
        let reopened = try EvidenceStore(root: root, encryptionKey: { self.key })
        XCTAssertThrowsError(try reopened.read(id))
        XCTAssertThrowsError(try UploadBody.prepare(store: reopened, id: id, owner: "a"))
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(id)/upload.body").path))
    }

    func testWrongOrUnavailableKeyRetainsCiphertextAndRejectsRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0]))
        try store.finish(id)
        let path = root.appendingPathComponent("\(id)/audio.penc")
        let retained = try Data(contentsOf: path)
        let wrong = try EvidenceStore(root: root, encryptionKey: { Data(repeating: 0x38, count: 32) })
        XCTAssertThrowsError(try wrong.read(id))
        let unavailable = try EvidenceStore(root: root, encryptionKey: { throw StoreError.invalid })
        XCTAssertThrowsError(try unavailable.read(id))
        XCTAssertThrowsError(try UploadBody.prepare(store: unavailable, id: id, owner: "a"))
        XCTAssertEqual(try Data(contentsOf: path), retained)
    }

    func testRecoveryEncryptsPartialAudioAndKeepsSampleDerivedDuration() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { self.key })
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: "a", session: session,
                                        sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 0x51, count: 16000))
        let reopened = try EvidenceStore(root: root, encryptionKey: { self.key })
        try reopened.recover()
        let record = try XCTUnwrap(reopened.list(owner: "a").first)
        XCTAssertEqual(try reopened.session(session, owner: "a").state, "needs_user_action")
        XCTAssertEqual(try reopened.session(session, owner: "a").elapsedMs, 1000)
        XCTAssertEqual(try reopened.read(record.id).count, 16044)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(record.id)/audio.penc").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("\(record.id)/audio.wav").path))
        try reopened.recover()
        XCTAssertEqual(try reopened.read(record.id).dropFirst(44), Data(repeating: 0x51, count: 16000))
    }

    func testUnavailableEncryptionKeyDoesNotDestroyUnencryptedOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { throw StoreError.invalid })
        let id = try store.begin(owner: "a", session: UUID().uuidString, sequence: 1, sampleRate: 8000)
        try store.append(id, pcm: Data([1, 0, 2, 0]))
        XCTAssertThrowsError(try store.finish(id))
        let folder = root.appendingPathComponent(id)
        let retained = ["capture.part", "audio.wav"].compactMap { name -> Data? in
            try? Data(contentsOf: folder.appendingPathComponent(name))
        }
        XCTAssertTrue(retained.contains { $0.dropFirst(44) == Data([1, 0, 2, 0]) })
        XCTAssertNotEqual(try store.evidence(id).status, "pending")
    }
}
