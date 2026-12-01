import Foundation
import Security
import CryptoKit

/// Hardware protection is a local observation, not verified attestation.
struct EvidenceSigningKey {
    let publicKey: Data
    let protection: String
    private let key: SecKey

    static func load(root: URL, owner: String) throws -> EvidenceSigningKey {
        guard !owner.isEmpty else { throw StoreError.invalid }
        let scope = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        let tag = Data("penhas.evidence.signing.v1.\(scope)".utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        let marker = root.appendingPathComponent("signing-key-id")
        let key: SecKey
        if status == errSecSuccess, let item {
            key = item as! SecKey
        } else {
            guard status == errSecItemNotFound,
                  !FileManager.default.fileExists(atPath: marker.path),
                  !FileManager.default.fileExists(atPath: root.appendingPathComponent("signed-records.json").path)
            else { throw StoreError.invalid }
            var privateAttributes: [String: Any] = [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag,
            ]
            var attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeySizeInBits as String: 256,
            ]
            if SecureEnclave.isAvailable {
                guard let access = SecAccessControlCreateWithFlags(nil,
                    kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)
                else { throw StoreError.invalid }
                privateAttributes[kSecAttrAccessControl as String] = access
                attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
            } else {
                privateAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
            attributes[kSecPrivateKeyAttrs as String] = privateAttributes
            guard let generated = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else { throw StoreError.invalid }
            key = generated
        }
        guard let publicRef = SecKeyCopyPublicKey(key),
              let publicBytes = SecKeyCopyExternalRepresentation(publicRef, nil) as Data?,
              let attributes = SecKeyCopyAttributes(key) as? [String: Any] else { throw StoreError.invalid }
        let identifier = Data(SHA256.hash(data: publicBytes))
        if FileManager.default.fileExists(atPath: marker.path) {
            guard try Data(contentsOf: marker) == identifier else { throw StoreError.invalid }
        } else {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try identifier.write(to: marker, options: .atomic)
            let file = try FileHandle(forWritingTo: marker)
            try file.synchronize(); try file.close()
        }
        return EvidenceSigningKey(publicKey: publicBytes,
            protection: attributes[kSecAttrTokenID as String] as? String == kSecAttrTokenIDSecureEnclave as String
                ? "secure_enclave_reported" : "keychain_software", key: key)
    }

    func sign(_ payload: Data) throws -> Data {
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, payload as CFData, nil)
        else { throw StoreError.invalid }
        return signature as Data
    }

    func journal(root: URL, owner: String) throws -> SignedJournal {
        try SignedJournal(root: root, publicKey: publicKey, owner: owner, sign: sign)
    }
}
