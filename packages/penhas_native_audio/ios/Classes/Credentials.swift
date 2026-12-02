import Foundation
import Security

struct UploadCredentials: Codable, Equatable {
    let endpoint: String
    let token: String
    let owner: String
}

enum Credentials {
    static let lock = NSRecursiveLock()
    private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "penhas.evidence.upload", kSecAttrAccount as String: "active"]
    static func save(_ value: UploadCredentials) throws {
        lock.lock(); defer { lock.unlock() }
        let data = try JSONEncoder().encode(value)
        let changes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(changes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StoreError.invalid }
    }
    static func load() throws -> UploadCredentials? {
        lock.lock(); defer { lock.unlock() }
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw StoreError.invalid }
        return try JSONDecoder().decode(UploadCredentials.self, from: data)
    }
    static func clear() throws {
        lock.lock(); defer { lock.unlock() }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StoreError.invalid }
    }
}
