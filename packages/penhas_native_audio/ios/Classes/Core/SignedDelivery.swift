import Foundation
import CryptoKit

public struct SignedUpload {
    public let url: URL
    public let file: URL
    public var contentType = "application/json"
}

/// Serialize one request per session. A persisted receipt is the only cursor.
public final class SignedDelivery {
    private let store: EvidenceStore
    private let journal: SignedJournal
    private let session: String
    private let checkpoint: (String) throws -> Void
    public init(store: EvidenceStore, journal: SignedJournal, session: String,
                checkpoint: @escaping (String) throws -> Void = { _ in
                    // Production delivery does not inject test failures.
                }) {
        self.store = store; self.journal = journal; self.session = session
        self.checkpoint = checkpoint
    }
    public var file: URL { journal.root.appendingPathComponent("signed-upload.body") }
    public var retryState: SyncRetryState { SyncRetryState(root: journal.root) }
    public func pendingState() throws -> [String: Any]? {
        guard try next(journal.records()) != nil else { return nil }
        var state = try retryState.snapshot()
        if state["status"] as? String == "confirmed" { state["status"] = "pending" }
        return state
    }
    private func receipt(_ index: Int) -> URL { journal.root.appendingPathComponent("delivery-\(index).json") }
    private func next(_ records: [SignedRecord]) throws -> Int? {
        guard !records.isEmpty else { return nil }
        for index in 0...records.count {
            guard FileManager.default.fileExists(atPath: receipt(index).path) else { return index }
            let body = try Data(contentsOf: receipt(index))
            let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            let legacy = index > 0 && fields?["bytes"] == nil && fields?["objectVersion"] == nil
            _ = try validate(body, records: records, index: index, requireStorage: !legacy)
            if legacy { return index } // Re-send exact signed bytes; only a full server receipt advances.
            if index > 0, let record = try audio(records, index), record.status != "uploaded",
               let id = fields?["id"] as? String {
                try store.confirmSignedAudio(record.id, receipt: id)
            }
        }
        return nil
    }
    private func audio(_ records: [SignedRecord], _ index: Int) throws -> Evidence? {
        let fields = try JSONSerialization.jsonObject(with: records[index - 1].payload) as! [String: Any]
        guard fields["type"] as? String == "segment" else { return nil }
        let ordinal = try records.prefix(index).filter {
            (try JSONSerialization.jsonObject(with: $0.payload) as! [String: Any])["type"] as? String == "segment"
        }.count
        let candidates = try store.list(owner: journal.owner).filter { $0.session == session }
        guard candidates.count >= ordinal else { throw StoreError.invalid }
        let record = candidates[ordinal - 1]
        guard ["pending", "uploaded"].contains(record.status), record.sha256 == fields["audio_sha256"] as? String else {
            throw StoreError.invalid
        }
        return record
    }
    public func prepare(endpoint: String) throws -> SignedUpload? {
        let records = try journal.records()
        guard let index = try next(records) else {
            if !records.isEmpty, try retryState.snapshot()["status"] as? String != "confirmed" {
                try retryState.reset(confirmed: true)
            }
            return nil
        }
        var fields: [String: Any]
        var url = URLComponents(string: endpoint)!
        url.query = nil; url.fragment = nil
        if index == 0 {
            fields = ["public_key": journal.publicKey.map { String(format: "%02x", $0) }.joined()]
            url.path = AudioCaptureRoutes.keys
        } else {
            let record = records[index - 1]
            fields = ["payload": String(decoding: record.payload, as: UTF8.self),
                      "signature": record.signature.map { String(format: "%02x", $0) }.joined()]
            url.path = AudioCaptureRoutes.recordsUpload(session: session)
            let boundary = "penhas-\(UUID().uuidString)"
            try Data().write(to: file, options: .atomic)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            func text(_ value: String) throws { try handle.write(contentsOf: Data(value.utf8)) }
            for name in ["payload", "signature"] {
                try text("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
                try text(fields[name] as! String); try text("\r\n")
            }
            if let record = try audio(records, index) {
                try text("--\(boundary)\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
                try handle.write(contentsOf: store.read(record.id)); try text("\r\n")
            }
            try text("--\(boundary)--\r\n")
            try handle.synchronize()
            return SignedUpload(url: url.url!, file: file, contentType: "multipart/form-data; boundary=\(boundary)")
        }
        try JSONSerialization.data(withJSONObject: fields).write(to: file, options: .atomic)
        return SignedUpload(url: url.url!, file: file)
    }
    public func receive(status: Int, body: Data, retryAfterSeconds: Double? = nil) throws {
        defer { try? FileManager.default.removeItem(at: file) }
        guard (200...299).contains(status) else {
            let errorCode = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String
            try retryState.failure(status: status == 400 && errorCode == "expired_jwt" ? 401 : status,
                                   retryAfterSeconds: retryAfterSeconds)
            throw StoreError.invalid
        }
        let records = try journal.records()
        guard let index = try next(records) else { throw StoreError.invalid }
        let fields: [String: Any]
        do { fields = try validate(body, records: records, index: index) }
        catch { try retryState.failure(status: status); throw error }
        try checkpoint("receipt_commit")
        try body.write(to: receipt(index), options: .atomic)
        let handle = try FileHandle(forWritingTo: receipt(index))
        try handle.synchronize(); try handle.close()
        try checkpoint("audio_confirmation")
        if index > 0, let record = try audio(records, index), let id = fields["id"] as? String {
            try store.confirmSignedAudio(record.id, receipt: id)
        }
        try retryState.reset(confirmed: index == records.count)
    }
    private func validate(_ body: Data, records: [SignedRecord], index: Int, requireStorage: Bool = true) throws -> [String: Any] {
        guard let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any] else { throw StoreError.invalid }
        if index == 0 {
            let keyID = SHA256.hash(data: journal.publicKey).map { String(format: "%02x", $0) }.joined()
            guard fields["owner"] as? String == journal.owner, fields["key_id"] as? String == keyID else { throw StoreError.invalid }
        } else {
            let manifest = try JSONSerialization.jsonObject(with: records[index - 1].payload) as! [String: Any]
            let segment = manifest["type"] as? String == "segment"
            let expectedBytes = segment ? manifest["audio_bytes"] as? Int : records[index - 1].payload.count
            if requireStorage {
                guard fields["bytes"] as? Int == expectedBytes else { throw StoreError.invalid }
                if segment {
                    guard let version = fields["objectVersion"] as? String, !version.isEmpty, version != "null" else {
                        throw StoreError.invalid
                    }
                } else if !(fields["objectVersion"] is NSNull) { throw StoreError.invalid }
            }
            let digest = SHA256.hash(data: records[index - 1].payload).map { String(format: "%02x", $0) }.joined()
            guard let id = fields["id"] as? String, UUID(uuidString: id) != nil,
                  (fields["session"] as? String)?.lowercased() == session.lowercased(),
                  fields["sequence"] as? Int == index, fields["sha256"] as? String == digest,
                  fields["receivedAt"] is String else { throw StoreError.invalid }
        }
        return fields
    }
}
