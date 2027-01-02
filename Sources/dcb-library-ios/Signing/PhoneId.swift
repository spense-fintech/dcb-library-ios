//
//  PhoneId.swift
//  dcb-library-ios
//
//  The id sent at enrolment, so the bank can keep a phone it has blocked from enrolling
//  with a new key.
//

import Foundation
import Security

/// A random value made once. It stays in the Keychain on this phone, so it survives a
/// reinstall and is not copied to a new phone by a backup, which Apple's identifier for
/// vendor does not manage.
struct PhoneId {
    /// The Keychain calls, replaced in tests.
    var copy: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd

    private static let lock = NSLock()

    /// nil when the Keychain cannot be used: an id that would change at every enrolment
    /// tells the bank nothing.
    func read() -> String? {
        PhoneId.lock.lock(); defer { PhoneId.lock.unlock() }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "money.spense.dcb-library.phone-id",
            kSecAttrAccount as String: "phone-id",
        ]
        var query = item
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = copy(query as CFDictionary, &found)
        if status == errSecSuccess {
            guard let data = found as? Data, let id = String(data: data, encoding: .utf8), !id.isEmpty else { return nil }
            return id
        }
        // Any other error (a locked phone, for example) must not replace the id.
        guard status == errSecItemNotFound else { return nil }
        let created = UUID().uuidString
        var attributes = item
        attributes[kSecValueData as String] = Data(created.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return add(attributes as CFDictionary, nil) == errSecSuccess ? created : nil
    }
}
