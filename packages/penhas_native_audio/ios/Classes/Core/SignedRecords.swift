import Foundation
import CryptoKit

public struct SignedRecord: Codable {
    public let payload: Data
    public let signature: Data
    public init(payload: Data, signature: Data) {
        self.payload = payload; self.signature = signature
    }
}

/// Wire profile is specified in docs/native-audio-manifest-v1.md.
public enum SignedRecords {
    public static func validateManifest(_ payload: Data) throws {
        guard let text = String(data: payload, encoding: .utf8), try canonicalize(text) == payload,
              let f = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw StoreError.invalid }
        func string(_ name: String) throws -> String {
            guard let value = f[name] as? String, !value.isEmpty else { throw StoreError.invalid }
            return value
        }
        func number(_ name: String) throws -> Int {
            guard !(f[name] is String), let value = f[name] as? Int else { throw StoreError.invalid }
            return value
        }
        func hash(_ value: String) -> Bool { value.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil }
        func date(_ name: String) throws {
            let value = try string(name)
            guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"#, options: .regularExpression) != nil,
                  ISO8601DateFormatter().date(from: value) != nil else { throw StoreError.invalid }
        }
        let common = Set("schema owner session_id sequence type key_id previous_sha256 declared_at clock_identity monotonic_ns app_version os_version source reason".split(separator: " ").map(String.init))
        let type = try string("type")
        let extra = Set((type == "segment"
            ? "audio_sha256 audio_bytes container codec sample_rate channels frames started_at ended_at"
            : "captured_frames audio_end_at gap_bounds").split(separator: " ").map(String.init))
        guard Set(f.keys) == common.union(extra), try number("schema") == 1,
              try number("sequence") > 0, UUID(uuidString: try string("session_id")) != nil,
              hash(try string("key_id")),
              let previous = f["previous_sha256"] as? String,
              (try number("sequence") == 1 ? previous.isEmpty : hash(previous)),
              ["user", "os_callback", "native_observation", "recovery_inference"].contains(try string("source"))
        else { throw StoreError.invalid }
        for name in ["owner", "clock_identity", "app_version", "os_version", "reason"] { _ = try string(name) }
        let clock = try number("monotonic_ns")
        guard try string("clock_identity") != "unknown" || clock == 0 else { throw StoreError.invalid }
        try date("declared_at")
        if type == "segment" {
            guard try string("container") == "wav", try string("codec") == "pcm_s16le",
                  try number("channels") == 1, try number("sample_rate") > 0,
                  try number("frames") > 0, hash(try string("audio_sha256")),
                  try number("audio_bytes") == 44 + number("frames") * 2 else { throw StoreError.invalid }
            try date("started_at"); try date("ended_at")
        } else {
            guard ["start", "pause", "resume", "resume_attempt", "stop", "interruption_begin", "interruption_end",
                   "capture_error", "clock_change", "recovery", "recovery_warning"].contains(type),
                  ["estimated", "not_applicable"].contains(try string("gap_bounds")) else { throw StoreError.invalid }
            _ = try number("captured_frames")
            if try string("audio_end_at") != "unknown" { try date("audio_end_at") }
        }
    }

    public static func canonicalize(_ json: String) throws -> Data {
        let text = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.first == "{", text.last == "}" else { throw StoreError.invalid }
        let interior = String(text.dropFirst().dropLast())
        let pattern = #"^\s*"([a-z][a-z0-9_]*)"\s*:\s*("[A-Za-z0-9_.:/+@ -]*"|0|[1-9][0-9]*)\s*$"#
        let regex = try NSRegularExpression(pattern: pattern)
        var values: [String: String] = [:]
        for pair in interior.components(separatedBy: ",") {
            let ns = pair as NSString
            guard let match = regex.firstMatch(in: pair, range: NSRange(location: 0, length: ns.length)) else {
                throw StoreError.invalid
            }
            let key = ns.substring(with: match.range(at: 1))
            let value = ns.substring(with: match.range(at: 2))
            guard values[key] == nil else { throw StoreError.invalid }
            if !value.hasPrefix("\"") {
                guard let number = UInt64(value), number <= 9_007_199_254_740_991 else { throw StoreError.invalid }
            }
            values[key] = value
        }
        return Data(("{" + values.keys.sorted().map { "\"\($0)\":\(values[$0]!)" }.joined(separator: ",") + "}").utf8)
    }

    public static func verifyChain(_ records: [SignedRecord], publicKey: Data, owner: String) throws {
        guard !records.isEmpty, !owner.isEmpty else { throw StoreError.invalid }
        let key = try P256.Signing.PublicKey(x963Representation: publicKey)
        var previous = ""
        var session: String?
        for (index, record) in records.enumerated() {
            guard let text = String(data: record.payload, encoding: .utf8),
                  try canonicalize(text) == record.payload,
                  let fields = try JSONSerialization.jsonObject(with: record.payload) as? [String: Any],
                  fields["schema"] as? Int == 1,
                  fields["owner"] as? String == owner,
                  fields["sequence"] as? Int == index + 1,
                  fields["previous_sha256"] as? String == previous,
                  let currentSession = fields["session_id"] as? String, !currentSession.isEmpty,
                  let type = fields["type"] as? String, !type.isEmpty
            else { throw StoreError.invalid }
            if let session, session != currentSession { throw StoreError.invalid }
            session = currentSession
            let signature = try P256.Signing.ECDSASignature(derRepresentation: record.signature)
            guard key.isValidSignature(signature, for: record.payload) else { throw StoreError.invalid }
            previous = SHA256.hash(data: record.payload).map { String(format: "%02x", $0) }.joined()
        }
    }
}
