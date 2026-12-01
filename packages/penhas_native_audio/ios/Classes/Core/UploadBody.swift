import Foundation
import CryptoKit

public struct UploadBody {
    public let file: URL
    public let contentType: String
    public static func prepare(store: EvidenceStore, id: String, owner: String) throws -> UploadBody {
        let r = try store.evidence(id)
        guard r.owner == owner, r.status == "pending" else { throw StoreError.invalid }
        let audio = try store.read(id)
        let hash = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        guard hash == r.sha256 else { throw StoreError.invalid }
        let boundary = "Penhas-\(UUID().uuidString)"
        var data = Data()
        func text(_ s: String) { data.append(contentsOf: s.utf8) }
        for (key, value) in ["event_id": r.session, "event_sequence": String(r.sequence),
                             "cliente_created_at": r.createdAt,
                             "current_time": ISO8601DateFormatter().string(from: Date()),
                             "capture_protocol": "native-v1", "sha256": r.sha256] {
            text("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        text("--\(boundary)\r\nContent-Disposition: form-data; name=\"media\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        data.append(audio)
        text("\r\n--\(boundary)--\r\n")
        let file = try store.audioURL(id).deletingLastPathComponent().appendingPathComponent("upload.body")
        try data.write(to: file, options: .atomic)
        return UploadBody(file: file, contentType: "multipart/form-data; boundary=\(boundary)")
    }
}
