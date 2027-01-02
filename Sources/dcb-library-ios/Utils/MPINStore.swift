//
//  MPINStore.swift
//  dcb-library-ios
//
//  The MPIN of the MPIN flow (`PartnerLibrary.mpinSwitch`, off by default): a salted
//  hash in the keychain, this device only, with its date, the wrong tries and the
//  lock-out time.
//

import Foundation
import Security

struct MPINRecord: Codable, Equatable {
    var salt: Data
    var hash: Data
    /// When it was set, in milliseconds since 1970.
    var setAt: Double
    var wrongTries = 0
    /// When the last allowed wrong try was made, in milliseconds since 1970.
    var lockedAt: Double?
}

/// Where the one encoded record is kept.
protocol MPINStorage {
    func read() -> Data?
    func write(_ data: Data) -> Bool
    func remove()
}

struct KeychainMPINStorage: MPINStorage {
    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "money.spense.dcb-library.mpin",
            kSecAttrAccount as String: Bundle.main.bundleIdentifier ?? "mpin",
        ]
    }

    func read() -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func write(_ data: Data) -> Bool {
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecDuplicateItem else { return status == errSecSuccess }
        return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess
    }

    func remove() {
        SecItemDelete(query as CFDictionary)
    }
}

struct MPINStore {
    static var shared = MPINStore()

    static let maxWrongTries = 3
    static let lockMilliseconds: Double = 30 * 60 * 1000
    /// Where earlier versions kept the MPIN, its date and its lock-out time.
    static let preferenceKeys = ["MPIN", "MPIN_TIME", "MPIN_DISABLED_TIME"]

    var storage: MPINStorage = KeychainMPINStorage()

    enum Check: Equatable {
        case correct, wrong, locked
    }

    static func milliseconds(_ date: Date = Date()) -> Double {
        date.timeIntervalSince1970 * 1000
    }

    func record() -> MPINRecord? {
        storage.read().flatMap { try? JSONDecoder().decode(MPINRecord.self, from: $0) }
    }

    /// Stores a newly chosen MPIN, with no wrong tries and no lock. False if the
    /// keychain did not take it; it is then not stored anywhere else.
    func save(_ mpin: String) -> Bool {
        guard write(newRecord(for: mpin, setAt: MPINStore.milliseconds())) else { return false }
        removePreferences()
        return true
    }

    /// Whether `mpin` is the stored one. Counts nothing.
    func matches(_ mpin: String) -> Bool {
        guard let record = record() else { return false }
        return MPINStore.hash(mpin, salt: record.salt) == record.hash
    }

    /// One try by the customer. The count is stored, so closing the screen does not
    /// start it again. A lock is lifted only by `isLocked(at:)`.
    func check(_ mpin: String, at now: Double) -> Check {
        guard var record = record() else { return .wrong }
        guard record.lockedAt == nil else { return .locked }
        if MPINStore.hash(mpin, salt: record.salt) == record.hash {
            record.wrongTries = 0
            _ = write(record)
            return .correct
        }
        record.wrongTries += 1
        if record.wrongTries >= MPINStore.maxWrongTries { record.lockedAt = now }
        _ = write(record)
        return record.lockedAt == nil ? .wrong : .locked
    }

    /// Whether the MPIN is locked at `now`. A lock that has run out is lifted.
    func isLocked(at now: Double) -> Bool {
        guard var record = record(), let lockedAt = record.lockedAt else { return false }
        if abs(now - lockedAt) < MPINStore.lockMilliseconds { return true }
        record.lockedAt = nil
        record.wrongTries = 0
        _ = write(record)
        return false
    }

    /// The customer proved who they are another way (Face ID or Touch ID).
    func clearWrongTries() {
        guard var record = record() else { return }
        record.wrongTries = 0
        _ = write(record)
    }

    func remove() {
        storage.remove()
        removePreferences()
    }

    /// Moves an MPIN stored by an earlier version out of the app's preferences. The
    /// copy there goes only once the keychain copy reads back; otherwise it stays and
    /// the move is tried again next time.
    func moveFromPreferences() {
        let preferences = SharedPreferenceManager.shared
        guard let mpin = preferences.getValue(forKey: "MPIN"), !mpin.isEmpty else { return }
        let setAt = preferences.getValue(forKey: "MPIN_TIME").flatMap(Double.init)
        var record = newRecord(for: mpin, setAt: setAt ?? MPINStore.milliseconds())
        if let lockedAt = preferences.getValue(forKey: "MPIN_DISABLED_TIME").flatMap(Double.init) {
            record.lockedAt = lockedAt
            record.wrongTries = MPINStore.maxWrongTries
        }
        guard write(record), self.record() == record else { return }
        removePreferences()
    }

    private func newRecord(for mpin: String, setAt: Double) -> MPINRecord {
        let salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        return MPINRecord(salt: salt, hash: MPINStore.hash(mpin, salt: salt), setAt: setAt)
    }

    private static func hash(_ mpin: String, salt: Data) -> Data {
        SpEncoding.sha256(salt + Data(mpin.utf8))
    }

    private func write(_ record: MPINRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return storage.write(data)
    }

    private func removePreferences() {
        for key in MPINStore.preferenceKeys {
            SharedPreferenceManager.shared.removeValue(forKey: key)
        }
    }
}
