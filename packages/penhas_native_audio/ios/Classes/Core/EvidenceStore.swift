import Foundation
import CryptoKit

public struct Evidence: Codable {
    public let id: String
    public let owner: String
    public let session: String
    public let sequence: Int
    public let sampleRate: Int
    public let createdAt: String
    public var status: String
    public var recovered: Bool = false
    public var sha256: String = ""
    public var receipt: String? = nil
    public var encrypted: Bool? = nil
}

/// A single process owns this store. Callers serialize operations on one queue.
/// Original audio is never deleted, including after a server receipt.
public final class EvidenceStore {
    public let root: URL
    let beforeWrite: (String) throws -> Void
    private static let processClockIdentity = UUID().uuidString
    private static let processClockOrigin = DispatchTime.now().uptimeNanoseconds
    let clockIdentity: String
    let monotonicNow: () -> UInt64
    private let encryptionKey: (() throws -> Data)?
    let signedJournal: ((String, String) throws -> SignedJournal)?
    let appVersion: String
    let osVersion: String
    func manifestFields(session: String, type: String, declaredAt: String,
                        source: String, reason: String) -> [String: Any] {
        ["session_id": session, "type": type, "declared_at": String(declaredAt.prefix(19)) + "Z",
         "source": source, "reason": reason, "clock_identity": clockIdentity, "monotonic_ns": monotonicNow(),
         "app_version": appVersion, "os_version": osVersion]
    }
    func requireEncryptionKey() throws {
        if let encryptionKey {
            guard try encryptionKey().count == 32 else { throw StoreError.invalid }
        }
    }
    public init(root: URL, beforeWrite: @escaping (String) throws -> Void = { _ in },
                clockIdentity: String? = nil,
                monotonicNow: (() -> UInt64)? = nil,
                encryptionKey: (() throws -> Data)? = nil,
                signedJournal: ((String, String) throws -> SignedJournal)? = nil,
                appVersion: String = "unknown", osVersion: String = "unknown") throws {
        self.root = root
        self.beforeWrite = beforeWrite
        self.clockIdentity = clockIdentity ?? Self.processClockIdentity
        let origin = Self.processClockOrigin
        self.monotonicNow = monotonicNow ?? { DispatchTime.now().uptimeNanoseconds - origin }
        self.encryptionKey = encryptionKey
        self.signedJournal = signedJournal
        self.appVersion = appVersion; self.osVersion = osVersion
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func begin(owner: String, session: String, sequence: Int, sampleRate: Int) throws -> String {
        guard UUID(uuidString: session) != nil, (1...1000).contains(sequence),
              (8000...192000).contains(sampleRate), !owner.isEmpty else { throw StoreError.invalid }
        let id = UUID().uuidString.lowercased()
        let folder = try directory(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try save(Evidence(id: id, owner: owner, session: session, sequence: sequence,
                          sampleRate: sampleRate, createdAt: ISO8601DateFormatter().string(from: Date()), status: "recording"))
        try header(bytes: 0, rate: sampleRate).write(to: folder.appendingPathComponent("capture.part"), options: .atomic)
        return id
    }

    public func append(_ id: String, pcm: Data) throws {
        guard pcm.count % 2 == 0, try evidence(id).status == "recording" else { throw StoreError.invalid }
        let handle = try FileHandle(forWritingTo: directory(id).appendingPathComponent("capture.part"))
        defer { try? handle.close() }
        let committedLength = try handle.seekToEnd()
        let marker = try directory(id).appendingPathComponent("write-in-progress")
        guard !FileManager.default.fileExists(atPath: marker.path) else { throw StoreError.invalid }
        try Data(String(committedLength).utf8).write(to: marker, options: .atomic)
        let journal = try FileHandle(forWritingTo: marker)
        try journal.synchronize()
        try journal.close()
        do {
            try beforeWrite("audio")
            try handle.write(contentsOf: pcm)
            try handle.synchronize()
            try FileManager.default.removeItem(at: marker)
        } catch {
            // A short write must not turn an unacknowledged buffer into evidence.
            try beforeWrite("rollback")
            try handle.truncate(atOffset: committedLength)
            try handle.synchronize()
            try FileManager.default.removeItem(at: marker)
            throw error
        }
    }

    public func finish(_ id: String) throws {
        var record = try evidence(id)
        guard !FileManager.default.fileExists(atPath: try transitionURL(record.session).path)
        else { throw StoreError.invalid }
        let folder = try directory(id)
        guard !FileManager.default.fileExists(atPath: folder.appendingPathComponent("write-in-progress").path)
        else { throw StoreError.invalid }
        try beforeWrite("finalize")
        let marker = folder.appendingPathComponent("finalization-in-progress")
        guard !FileManager.default.fileExists(atPath: marker.path) else { throw StoreError.invalid }
        try Data("uncertain".utf8).write(to: marker, options: .atomic)
        let journal = try FileHandle(forWritingTo: marker)
        try journal.synchronize()
        try journal.close()
        let part = folder.appendingPathComponent("capture.part")
        let final = folder.appendingPathComponent("audio.wav")
        if FileManager.default.fileExists(atPath: part.path) {
            let handle = try FileHandle(forUpdating: part)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size > 44, size < UInt32.max else { throw StoreError.invalid }
            let bytes = Int(size - 44) / 2 * 2
            try handle.truncate(atOffset: UInt64(bytes + 44))
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header(bytes: bytes, rate: record.sampleRate))
            try handle.synchronize()
            try handle.close()
            try beforeWrite("rename")
            try FileManager.default.moveItem(at: part, to: final)
        }
        let original = try Data(contentsOf: final)
        record.sha256 = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        if let encryptionKey {
            let bytes = try encryptionKey()
            guard bytes.count == 32 else { throw StoreError.invalid }
            let key = SymmetricKey(data: bytes)
            let sealed = try AES.GCM.seal(original, using: key, authenticating: associatedData(record))
            guard let combined = sealed.combined else { throw StoreError.invalid }
            let encryptedURL = folder.appendingPathComponent("audio.penc")
            try (Data("PENC1".utf8) + combined).write(to: encryptedURL, options: .atomic)
            let file = try FileHandle(forWritingTo: encryptedURL)
            try file.synchronize()
            try file.close()
            // Verify the durable replacement before retiring the last plaintext.
            guard try decrypt(Data(contentsOf: encryptedURL), record: record, key: key) == original else {
                throw StoreError.invalid
            }
            record.encrypted = true
        }
        if let signedJournal {
            var fields = manifestFields(session: record.session, type: "segment",
                declaredAt: ISO8601DateFormatter().string(from: Date()), source: "native_observation", reason: "finalized")
            fields["audio_sha256"] = record.sha256
            fields["audio_bytes"] = original.count
            fields["container"] = "wav"; fields["codec"] = "pcm_s16le"
            fields["sample_rate"] = record.sampleRate; fields["channels"] = 1
            fields["frames"] = (original.count - 44) / 2
            fields["started_at"] = String(record.createdAt.prefix(19)) + "Z"
            fields["ended_at"] = fields["declared_at"]
            try signedJournal(record.owner, record.session).commit(fields)
        }
        record.status = "pending"
        try beforeWrite("finalize_metadata")
        try save(record)
        if record.encrypted == true { try FileManager.default.removeItem(at: final) }
        try FileManager.default.removeItem(at: marker)
    }

    public func list(owner: String) throws -> [Evidence] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .compactMap { try isolatedEvidence($0.lastPathComponent) }
            .filter { $0.owner == owner }
            .sorted { ($0.session, $0.sequence) < ($1.session, $1.sequence) }
    }

    public func read(_ id: String) throws -> Data {
        let record = try evidence(id)
        let encryptedURL = try directory(id).appendingPathComponent("audio.penc")
        if record.encrypted == true || FileManager.default.fileExists(atPath: encryptedURL.path) {
            guard let encryptionKey else { throw StoreError.invalid }
            let bytes = try encryptionKey()
            guard bytes.count == 32 else { throw StoreError.invalid }
            return try decrypt(Data(contentsOf: encryptedURL), record: record, key: SymmetricKey(data: bytes))
        }
        return try Data(contentsOf: audioURL(id))
    }

    private func associatedData(_ record: Evidence) -> Data {
        Data("PENC1|\(record.id)|\(record.session)|\(record.sequence)|\(record.owner)".utf8)
    }

    private func decrypt(_ bytes: Data, record: Evidence, key: SymmetricKey) throws -> Data {
        guard bytes.count >= 33, bytes.prefix(5) == Data("PENC1".utf8) else { throw StoreError.invalid }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: bytes.dropFirst(5)),
                                using: key, authenticating: associatedData(record))
    }
    public func receiveUpload(_ id: String, status: Int, body: Data) throws {
        try clearStaging(id)
        var record = try evidence(id)
        guard record.status == "pending", (200...299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["success"] as? Int == 1, let data = json["data"] as? [String: Any],
              data["original_sha256"] as? String == record.sha256,
              let receipt = data["id"] as? Int, receipt > 0 else { return }
        record.status = "uploaded"
        record.receipt = String(receipt)
        try save(record)
    }
    func confirmSignedAudio(_ id: String, receipt: String) throws {
        var record = try evidence(id)
        record.status = "uploaded"; record.receipt = receipt
        try save(record)
    }
    public func delivery(owner: String, session: String) throws -> SignedDelivery? {
        guard let signedJournal else { return nil }
        return try SignedDelivery(store: self, journal: signedJournal(owner, session), session: session)
    }
    public func clearStaging(_ id: String) throws {
        let file: URL
        if id.hasPrefix("audit:") {
            guard UUID(uuidString: String(id.dropFirst(6))) != nil else { throw StoreError.invalid }
            file = root.appendingPathComponent("\(id).body")
        } else {
            file = try directory(id).appendingPathComponent("upload.body")
        }
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    /// Call only after enumerating transport-owned tasks, on the serialized queue.
    public func cleanupStaging(activeIDs: Set<String>) throws {
        let signedRoot = root.appendingPathComponent("signed")
        func ownedDirectory(_ url: URL) throws -> Bool {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        if FileManager.default.fileExists(atPath: signedRoot.path), try ownedDirectory(signedRoot) {
            let active = Set(activeIDs.map { $0.lowercased() })
            for scope in try FileManager.default.contentsOfDirectory(at: signedRoot, includingPropertiesForKeys: nil) {
                guard scope.lastPathComponent.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                      try ownedDirectory(scope) else { continue }
                for session in try FileManager.default.contentsOfDirectory(at: scope, includingPropertiesForKeys: nil) {
                    guard UUID(uuidString: session.lastPathComponent) != nil, try ownedDirectory(session),
                          !active.contains("signed:\(session.lastPathComponent.lowercased())") else { continue }
                    let body = session.appendingPathComponent("signed-upload.body")
                    if FileManager.default.fileExists(atPath: body.path) {
                        try FileManager.default.removeItem(at: body)
                    }
                }
            }
        }
        for entry in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = entry.lastPathComponent
            if UUID(uuidString: name) != nil, !activeIDs.contains(name) {
                try clearStaging(name)
            } else if name.hasPrefix("audit:"), name.hasSuffix(".body") {
                let id = String(name.dropLast(5))
                if !activeIDs.contains(id) { try clearStaging(id) }
            }
        }
    }

    public func auditQueue(owner: String) throws -> [[String: Any]] {
        let audioSessions = Set(try list(owner: owner).map { $0.session })
        return try sessions(owner: owner).filter { !audioSessions.contains($0.id) }.compactMap { session in
            let state: [String: Any]
            do {
                guard let pending = try delivery(owner: owner, session: session.id)?.pendingState() else { return nil }
                state = pending
            } catch {
                state = ["status": "action_required", "reason": "local_state"]
            }
            return ["id": "signed:\(session.id)", "session": session.id, "kind": "audit",
                    "status": "pending", "syncStatus": state["status"] ?? "pending",
                    "syncReason": state["reason"] ?? "", "nextRetryAtMs": state["nextRetryAtMs"] ?? 0]
        }
    }
    /// Only call before opening a capture session, never while a writer is active.
    private func migratePlaintext(_ record: Evidence) throws {
        guard let encryptionKey else { return }
        let final = try audioURL(record.id)
        guard FileManager.default.fileExists(atPath: final.path) else { return }
        let original = try Data(contentsOf: final)
        guard SHA256.hash(data: original).map({ String(format: "%02x", $0) }).joined() == record.sha256
        else { throw StoreError.invalid }
        let bytes = try encryptionKey()
        guard bytes.count == 32 else { throw StoreError.invalid }
        let key = SymmetricKey(data: bytes)
        let destination = try directory(record.id).appendingPathComponent("audio.penc")
        if !FileManager.default.fileExists(atPath: destination.path) {
            guard record.encrypted != true else { throw StoreError.invalid }
            let sealed = try AES.GCM.seal(original, using: key, authenticating: associatedData(record))
            guard let combined = sealed.combined else { throw StoreError.invalid }
            try (Data("PENC1".utf8) + combined).write(to: destination, options: .atomic)
        }
        let file = try FileHandle(forWritingTo: destination)
        try file.synchronize()
        try file.close()
        guard try decrypt(Data(contentsOf: destination), record: record, key: key) == original
        else { throw StoreError.invalid }
        try beforeWrite("migration_metadata")
        var migrated = record
        migrated.encrypted = true
        try save(migrated)
        try beforeWrite("migration_cleanup")
        try FileManager.default.removeItem(at: final)
    }

    public func recover() throws {
        for folder in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where UUID(uuidString: folder.lastPathComponent) != nil {
            guard var record = try isolatedEvidence(folder.lastPathComponent) else { continue }
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("finalization-in-progress").path) {
                try reportRecoveryIssue(record.id, reason: "finalization_uncertain")
                try reportSessionWarning(record, reason: "finalization_uncertain")
                continue
            }
            if ["pending", "uploaded", "inaccessible"].contains(record.status) {
                do {
                    try migratePlaintext(record)
                    record = try evidence(record.id)
                } catch {
                    try reportSessionWarning(record, reason: "encryption_migration_deferred")
                    continue
                }
            }
            if record.encrypted == true && ["pending", "uploaded", "inaccessible"].contains(record.status) {
                let accessible = (try? read(record.id)) != nil
                if accessible {
                    if record.status == "inaccessible" {
                        record.status = record.receipt == nil ? "pending" : "uploaded"
                        try save(record)
                    }
                } else {
                    record.status = "inaccessible"
                    try save(record)
                    if let state = try? session(record.session, owner: record.owner), state.state != "needs_user_action" {
                        try updateSession(state.id, owner: state.owner, state: "needs_user_action",
                                          capturedFrames: state.capturedFrames)
                    }
                    try reportSessionWarning(record, reason: "encrypted_audio_inaccessible")
                }
                continue
            }
            if record.status != "recording" { continue }
            record.recovered = true
            try save(record)
            do { try finish(record.id) }
            catch {
                record.status = "interrupted"
                try save(record) // Preserve even empty/unreadable originals for inspection.
                try reportRecoveryIssue(record.id, reason: "audio_unrecoverable")
                try reportSessionWarning(record, reason: "audio_unrecoverable")
            }
        }
        try recoverSessions()
    }
    public func audioURL(_ id: String) throws -> URL { try directory(id).appendingPathComponent("audio.wav") }
    public func evidence(_ id: String) throws -> Evidence {
        var record = try JSONDecoder().decode(Evidence.self, from: Data(contentsOf: directory(id).appendingPathComponent("metadata.json")))
        if FileManager.default.fileExists(atPath: try directory(id).appendingPathComponent("finalization-in-progress").path) {
            record.status = "interrupted"
        }
        return record
    }
    private func save(_ record: Evidence) throws {
        let url = try directory(record.id).appendingPathComponent("metadata.json")
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }
    private func directory(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw StoreError.invalid }
        return root.appendingPathComponent(id)
    }
    private func header(bytes: Int, rate: Int) -> Data {
        var data = Data()
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        func number<T: FixedWidthInteger>(_ n: T) {
            var value = n.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(UInt32(bytes + 36)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(rate)); number(UInt32(rate * 2)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(UInt32(bytes))
        return data
    }
}

public enum StoreError: Error { case invalid }
