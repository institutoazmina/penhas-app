import Foundation
import CryptoKit

public struct AuditUpload {
    public let session: String
    public let event: SessionEvent
    public let data: Data
    public var sha256: String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public func endpoint(_ audioEndpoint: String) throws -> URL {
        guard var url = URLComponents(string: audioEndpoint), url.host != nil else { throw StoreError.invalid }
        url.path = "/me/audio-capture/v1/sessions/\(session.lowercased())/events"
        url.query = nil; url.fragment = nil
        guard let result = url.url else { throw StoreError.invalid }
        return result
    }
}

extension EvidenceStore {
    public func pendingAudit(owner: String) throws -> [AuditUpload] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try sessions(owner: owner).flatMap { session in
            try session.events.filter {
                !FileManager.default.fileExists(atPath: auditReceiptURL($0.id).path)
            }.map { AuditUpload(session: session.id, event: $0, data: try encoder.encode($0)) }
        }
    }

    public func receiveAudit(_ upload: AuditUpload, status: Int, body: Data) throws {
        guard (200...299).contains(status),
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["id"] as? String == upload.event.id,
              (json["session"] as? String)?.lowercased() == upload.session.lowercased(),
              json["sequence"] as? Int == upload.event.sequence,
              json["sha256"] as? String == upload.sha256,
              let received = json["receivedAt"] as? String, !received.isEmpty else { return }
        let url = auditReceiptURL(upload.event.id)
        try body.write(to: url, options: .atomic)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    private func auditReceiptURL(_ id: String) -> URL {
        root.appendingPathComponent("audit-receipt-\(id).json")
    }
}
