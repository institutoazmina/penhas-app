import XCTest
import CryptoKit
@testable import PenhasEvidence

final class BackendIntegrationTests: XCTestCase {
    func testStableOwnerSignedDeliveryRegistersKeyAndSendsOrderedRecords() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let tokenFile = env["PENHAS_POC_TOKEN_FILE"], let endpoint = env["PENHAS_POC_ENDPOINT"] else {
            throw XCTSkip("Requires integration stack")
        }
        let token = try String(contentsOfFile: tokenFile).trimmingCharacters(in: .whitespacesAndNewlines)
        var identityURL = URLComponents(string: endpoint)!
        identityURL.path = "/me/audio-capture/v1/identity"
        var request = URLRequest(url: identityURL.url!)
        request.setValue(token, forHTTPHeaderField: "X-Api-Key")
        let (identity, _) = try await URLSession.shared.data(for: request)
        let owner = (try JSONSerialization.jsonObject(with: identity) as! [String: Any])["owner"] as! String
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = P256.Signing.PrivateKey()
        let journal = try SignedJournal(root: root.appendingPathComponent("chain"), publicKey: key.publicKey.x963Representation,
            owner: owner, sign: { try key.signature(for: $0).derRepresentation })
        let store = try EvidenceStore(root: root, encryptionKey: { Data(repeating: 42, count: 32) },
                                     signedJournal: { _, _ in journal })
        let session = UUID().uuidString
        let capture = try CaptureSession(store: store, owner: owner, session: session, sampleRate: 8000, chunkSeconds: 5, maxSeconds: 10)
        try capture.append(Data(repeating: 1, count: 16000)); try capture.pause()
        let delivery = SignedDelivery(store: store, journal: journal, session: session)
        var sent = 0
        while let upload = try delivery.prepare(endpoint: endpoint) {
            var req = URLRequest(url: upload.url)
            req.httpMethod = "POST"; req.setValue(token, forHTTPHeaderField: "X-Api-Key")
            req.setValue(upload.contentType, forHTTPHeaderField: "Content-Type")
            let (body, response) = try await URLSession.shared.upload(for: req, fromFile: upload.file)
            let status = (response as! HTTPURLResponse).statusCode
            XCTAssertEqual(status, 200, String(decoding: body, as: UTF8.self))
            if sent == 2 {
                var invalid = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                XCTAssertEqual(invalid["bytes"] as? Int, 16044)
                invalid.removeValue(forKey: "objectVersion")
                XCTAssertThrowsError(try delivery.receive(status: status, body: JSONSerialization.data(withJSONObject: invalid)))
            }
            // Simulate termination after server acceptance but before local receipt commit.
            let reopened = SignedDelivery(store: store, journal: journal, session: session)
            let retry = try XCTUnwrap(reopened.prepare(endpoint: endpoint))
            req.setValue(retry.contentType, forHTTPHeaderField: "Content-Type")
            let (retriedBody, retriedResponse) = try await URLSession.shared.upload(for: req, fromFile: retry.file)
            XCTAssertEqual((retriedResponse as! HTTPURLResponse).statusCode, 200)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: retriedBody) as? NSDictionary)
            try delivery.receive(status: status, body: body)
            sent += 1
            XCTAssertLessThanOrEqual(sent, 4)
        }
        XCTAssertEqual(sent, 4)
        XCTAssertNil(try SignedDelivery(store: store, journal: journal, session: session).prepare(endpoint: endpoint))
        XCTAssertEqual(try store.list(owner: owner).first?.status, "uploaded")
        XCTAssertEqual(try store.read(XCTUnwrap(store.list(owner: owner).first).id).count, 16044)
        let receiptFile = journal.root.appendingPathComponent("delivery-1.json")
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: receiptFile)) as! [String: Any]
        legacy.removeValue(forKey: "bytes"); legacy.removeValue(forKey: "objectVersion")
        try JSONSerialization.data(withJSONObject: legacy).write(to: receiptFile)
        let repair = try XCTUnwrap(delivery.prepare(endpoint: endpoint))
        var repairRequest = URLRequest(url: repair.url)
        repairRequest.httpMethod = "POST"
        repairRequest.setValue(token, forHTTPHeaderField: "X-Api-Key")
        repairRequest.setValue(repair.contentType, forHTTPHeaderField: "Content-Type")
        let (repaired, repairedResponse) = try await URLSession.shared.upload(for: repairRequest, fromFile: repair.file)
        try delivery.receive(status: (repairedResponse as! HTTPURLResponse).statusCode, body: repaired)
        XCTAssertNil(try delivery.prepare(endpoint: endpoint))
        try Data("{}".utf8).write(to: journal.root.appendingPathComponent("delivery-1.json"))
        XCTAssertThrowsError(try delivery.prepare(endpoint: endpoint))
    }

    func testNativeRecordingUploadsToPythonBackendAndRetainsOriginal() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let tokenFile = env["PENHAS_POC_TOKEN_FILE"], let endpoint = env["PENHAS_POC_ENDPOINT"] else {
            throw XCTSkip("Requires local penhas-backend-py integration stack")
        }
        let token = try String(contentsOfFile: tokenFile).trimmingCharacters(in: .whitespacesAndNewlines)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try EvidenceStore(root: root, encryptionKey: { Data(repeating: 0x42, count: 32) })
        let capture = try CaptureSession(store: store, owner: "integration", session: UUID().uuidString,
                                         sampleRate: 16000, chunkSeconds: 30, maxSeconds: 60)
        var pcm = Data()
        for i in 0..<16000 {
            var sample = Int16(sin(Double(i) * 0.1) * 12000).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        try capture.append(pcm); try capture.interrupt(reason: "audio_session_interruption")
        for audit in try store.pendingAudit(owner: "integration") {
        var auditRequest = URLRequest(url: try audit.endpoint(endpoint))
        auditRequest.httpMethod = "POST"
        auditRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        auditRequest.setValue(token, forHTTPHeaderField: "X-Api-Key")
        let (auditData, auditResponse) = try await URLSession.shared.upload(for: auditRequest, from: audit.data)
        let auditStatus = try XCTUnwrap(auditResponse as? HTTPURLResponse).statusCode
        XCTAssertEqual(auditStatus, 200, String(data: auditData, encoding: .utf8) ?? "")
        try store.receiveAudit(audit, status: auditStatus, body: auditData)
        }
        XCTAssertTrue(try EvidenceStore(root: root).pendingAudit(owner: "integration").isEmpty)
        let r = try XCTUnwrap(store.list(owner: "integration").first)
        let original = try store.read(r.id)
        let body = try UploadBody.prepare(store: store, id: r.id, owner: "integration")
        var request = URLRequest(url: try XCTUnwrap(URL(string: endpoint)))
        request.httpMethod = "POST"
        request.setValue(body.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "X-Api-Key")
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: body.file)
        let status = try XCTUnwrap(response as? HTTPURLResponse).statusCode
        XCTAssertEqual(status, 200, String(data: data, encoding: .utf8) ?? "")
        try store.receiveUpload(r.id, status: status, body: data)
        let reopened = try EvidenceStore(root: root, encryptionKey: { Data(repeating: 0x42, count: 32) })
        XCTAssertEqual(try reopened.evidence(r.id).status, "uploaded")
        XCTAssertEqual(try reopened.read(r.id), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try reopened.audioURL(r.id).path))
    }
}
