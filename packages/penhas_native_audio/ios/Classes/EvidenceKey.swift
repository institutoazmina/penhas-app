import Foundation
import Security

/// Independent of upload credentials: logout never deletes retained-audio keys.
enum EvidenceKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "penhas.evidence.audio.v1",
        kSecAttrAccount as String: "device",
        kSecAttrSynchronizable as String: false,
    ]

    static func load(root: URL) throws -> Data {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        let marker = root.appendingPathComponent("key-provisioned")
        let key: Data
        if status == errSecSuccess {
            guard let data = item as? Data, data.count == 32 else { throw StoreError.invalid }
            key = data
        } else {
            guard status == errSecItemNotFound,
                  !FileManager.default.fileExists(atPath: marker.path),
                  !(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
                    .contains(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("audio.penc").path) })
            else { throw StoreError.invalid }
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw StoreError.invalid
            }
            key = Data(bytes)
            var attributes = query
            attributes[kSecValueData as String] = key
            // Unattended locked-device recording needs access after first unlock;
            // see integration/SECURITY_REVIEW.md for the S6288 review.
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw StoreError.invalid }
        }
        if !FileManager.default.fileExists(atPath: marker.path) {
            try Data("v1".utf8).write(to: marker, options: .atomic)
            let file = try FileHandle(forWritingTo: marker)
            defer { try? file.close() }
            try file.synchronize()
        }
        return key
    }
}
