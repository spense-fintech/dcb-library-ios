//
//  DeviceKeyStore.swift
//  dcb-library-ios
//
//  Where the SDK remembers which key it enrolled. Nothing stored here is secret: the
//  private key stays in the Secure Enclave and these are only its two identifiers.
//

import Foundation
import Security

struct DeviceKeyRecord: Codable, Equatable {
    /// The bank origin the key was enrolled with. The key is used for that origin only.
    let origin: String
    /// Apple's identifier for the App Attest key.
    let appAttestKeyId: String
    /// The thumbprint CBP knows the key by (`x-sp-key`).
    let keyId: String
}

protocol DeviceKeyStore {
    func load(origin: String) -> DeviceKeyRecord?
    @discardableResult func save(_ record: DeviceKeyRecord) -> Bool
    func delete(origin: String)
}

final class InMemoryDeviceKeyStore: DeviceKeyStore {
    private var records = [String: DeviceKeyRecord]()
    private let lock = NSLock()

    func load(origin: String) -> DeviceKeyRecord? {
        lock.lock(); defer { lock.unlock() }
        return records[origin]
    }

    func save(_ record: DeviceKeyRecord) -> Bool {
        lock.lock(); defer { lock.unlock() }
        records[record.origin] = record
        return true
    }

    func delete(origin: String) {
        lock.lock(); defer { lock.unlock() }
        records[origin] = nil
    }
}

/// Keychain, this device only: the record is not restored onto another phone, where the
/// key it names would not exist.
struct KeychainDeviceKeyStore: DeviceKeyStore {
    private static let service = "money.spense.dcb-library.device-key"

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainDeviceKeyStore.service,
            kSecAttrAccount as String: account,
        ]
    }

    func load(origin: String) -> DeviceKeyRecord? {
        var query = query(account: origin)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let record = try? JSONDecoder().decode(DeviceKeyRecord.self, from: data),
              record.origin == origin else { return nil }
        return record
    }

    func save(_ record: DeviceKeyRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return write(account: record.origin, data: data)
    }

    func delete(origin: String) {
        SecItemDelete(query(account: origin) as CFDictionary)
    }

    private func write(account: String, data: Data) -> Bool {
        SecItemDelete(query(account: account) as CFDictionary)
        var attributes = query(account: account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    /// The app identifier prefix (the team id for every app created since 2011), read
    /// from the keychain access group iOS assigns to this app's items. nil if the
    /// keychain cannot be used.
    func appIdentifierPrefix() -> String? {
        let account = "app-identifier-probe"
        var query = query(account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            guard write(account: account, data: Data()) else { return nil }
            status = SecItemCopyMatching(query as CFDictionary, &item)
        }
        guard status == errSecSuccess,
              let attributes = item as? [String: Any],
              let group = attributes[kSecAttrAccessGroup as String] as? String,
              let prefix = group.split(separator: ".").first, !prefix.isEmpty else { return nil }
        return String(prefix)
    }
}

enum AppIdentity {
    /// `<team id>.<bundle id>` (spec 9.3), or the bundle id alone if the team id cannot
    /// be read. CBP takes the authoritative value from the attestation itself.
    static func appId(bundle: Bundle = .main, keychain: KeychainDeviceKeyStore = KeychainDeviceKeyStore()) -> String {
        let bundleId = bundle.bundleIdentifier ?? ""
        guard let prefix = keychain.appIdentifierPrefix() else { return bundleId }
        return "\(prefix).\(bundleId)"
    }
}
