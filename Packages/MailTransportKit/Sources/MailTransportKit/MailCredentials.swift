import Foundation
import Security

public enum MailCredentials {
    private static func query(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "local.mail-client.transport",
         kSecAttrAccount: id.uuidString,
         kSecAttrSynchronizable: false]
    }

    public static func set(_ password: String, for id: UUID) throws {
        guard !password.isEmpty else { throw MailTransportError.missingPassword }
        let data = Data(password.utf8)
        let base = query(id)
        let updates = [kSecValueData: data] as CFDictionary
        var status = SecItemUpdate(base as CFDictionary, updates)
        if status == errSecItemNotFound {
            var record = base
            record[kSecValueData] = data
            record[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(record as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MailTransportError.keychain(status) }
    }

    public static func get(for id: UUID) throws -> String {
        var request = query(id)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { throw MailTransportError.missingPassword }
        guard status == errSecSuccess, let bytes = result as? Data,
              let value = String(data: bytes, encoding: .utf8) else {
            throw MailTransportError.keychain(status)
        }
        return value
    }

    public static func remove(for id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecItemNotFound || status == errSecSuccess else { throw MailTransportError.keychain(status) }
    }
}
