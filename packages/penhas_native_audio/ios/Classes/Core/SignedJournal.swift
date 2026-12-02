import Foundation
import CryptoKit

/// One serialized owner per session directory, like EvidenceStore.
public final class SignedJournal {
    let root: URL
    let publicKey: Data
    let owner: String
    private let sign: (Data) throws -> Data
    private let beforeCommit: () throws -> Void
    public init(root: URL, publicKey: Data, owner: String, sign: @escaping (Data) throws -> Data,
                beforeCommit: @escaping () throws -> Void = {
                    // Production commits do not inject test failures.
                }) throws {
        self.root = root; self.publicKey = publicKey; self.owner = owner
        self.sign = sign; self.beforeCommit = beforeCommit
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    private var file: URL { root.appendingPathComponent("signed-records.json") }
    public func commit(_ fields: [String: Any]) throws {
        let history = try records()
        var manifest = fields
        manifest["schema"] = 1
        manifest["owner"] = owner
        manifest["key_id"] = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
        manifest["sequence"] = history.count + 1
        manifest["previous_sha256"] = history.last.map {
            SHA256.hash(data: $0.payload).map { String(format: "%02x", $0) }.joined()
        } ?? ""
        let bytes = try JSONSerialization.data(withJSONObject: manifest, options: [.withoutEscapingSlashes])
        try append(SignedRecords.canonicalize(String(decoding: bytes, as: UTF8.self)))
    }
    public func records() throws -> [SignedRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let result = try JSONDecoder().decode([SignedRecord].self, from: Data(contentsOf: file))
        try validate(result)
        return result
    }
    private func validate(_ records: [SignedRecord]) throws {
        try SignedRecords.verifyChain(records, publicKey: publicKey, owner: owner)
        let keyID = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()
        for record in records {
            try SignedRecords.validateManifest(record.payload)
            let fields = try JSONSerialization.jsonObject(with: record.payload) as! [String: Any]
            guard fields["key_id"] as? String == keyID else { throw StoreError.invalid }
        }
    }
    public func append(_ payload: Data) throws {
        try SignedRecords.validateManifest(payload)
        let candidate = try records() + [SignedRecord(payload: payload, signature: sign(payload))]
        try validate(candidate)
        let temporary = root.appendingPathComponent("signed-records.tmp")
        try JSONEncoder().encode(candidate).write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize(); try handle.close()
        try beforeCommit()
        guard rename(temporary.path, file.path) == 0 else { throw StoreError.invalid }
        // No in-memory chain head: a retry rereads the committed journal.
    }
}
