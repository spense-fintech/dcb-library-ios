import XCTest
@testable import dcb_library_ios

/// Stands in for the keychain, which tests without a host app cannot use.
final class MemoryMPINStorage: MPINStorage {
    var data: Data?
    var takesWrites = true

    func read() -> Data? { data }
    func write(_ data: Data) -> Bool {
        if takesWrites { self.data = data }
        return takesWrites
    }
    func remove() { data = nil }
}

final class MPINStoreTests: XCTestCase {

    private let storage = MemoryMPINStorage()
    private var store: MPINStore { MPINStore(storage: storage) }
    private let now: Double = 1_800_000_000_000

    override func setUp() {
        clearPreferences()
    }

    override func tearDown() {
        clearPreferences()
    }

    private func clearPreferences() {
        MPINStore.preferenceKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    private func preference(_ key: String) -> String? {
        UserDefaults.standard.string(forKey: key)
    }

    func testKeepsASaltedHashAndNotTheMPIN() throws {
        XCTAssertTrue(store.save("4821"))
        let first = try XCTUnwrap(store.record())
        XCTAssertFalse(String(decoding: try XCTUnwrap(storage.data), as: UTF8.self).contains("4821"))
        XCTAssertEqual(first.hash.count, 32)
        XCTAssertTrue(store.matches("4821"))
        XCTAssertFalse(store.matches("4822"))
        XCTAssertNil(preference("MPIN"))

        XCTAssertTrue(store.save("4821"))
        let second = try XCTUnwrap(store.record())
        XCTAssertNotEqual(first.salt, second.salt)
        XCTAssertNotEqual(first.hash, second.hash)
    }

    func testThreeWrongTriesLockItAndClosingTheScreenDoesNotStartAgain() {
        XCTAssertTrue(store.save("4821"))
        // Each call is a new store, as each opening of the screen is.
        XCTAssertEqual(store.check("0000", at: now), .wrong)
        XCTAssertEqual(store.check("0000", at: now), .wrong)
        XCTAssertEqual(store.check("0000", at: now), .locked)
        XCTAssertEqual(store.check("4821", at: now), .locked, "the right one waits too")
    }

    func testTheRightMPINStartsTheCountAgain() {
        XCTAssertTrue(store.save("4821"))
        XCTAssertEqual(store.check("0000", at: now), .wrong)
        XCTAssertEqual(store.check("0000", at: now), .wrong)
        XCTAssertEqual(store.check("4821", at: now), .correct)
        XCTAssertEqual(store.record()?.wrongTries, 0)
        XCTAssertEqual(store.check("0000", at: now), .wrong)
    }

    func testTheLockLiftsAfterHalfAnHour() {
        XCTAssertTrue(store.save("4821"))
        for _ in 0..<3 { _ = store.check("0000", at: now) }
        XCTAssertTrue(store.isLocked(at: now + MPINStore.lockMilliseconds - 1))
        XCTAssertFalse(store.isLocked(at: now + MPINStore.lockMilliseconds))
        XCTAssertEqual(store.check("4821", at: now + MPINStore.lockMilliseconds), .correct)
    }

    func testAPlainMPINMovesWithItsDateAndItsLock() throws {
        UserDefaults.standard.set("4821", forKey: "MPIN")
        UserDefaults.standard.set("1790000000000.5", forKey: "MPIN_TIME")
        UserDefaults.standard.set("1800000000000.0", forKey: "MPIN_DISABLED_TIME")

        store.moveFromPreferences()

        let record = try XCTUnwrap(store.record())
        XCTAssertTrue(store.matches("4821"))
        XCTAssertEqual(record.setAt, 1_790_000_000_000.5)
        XCTAssertEqual(record.lockedAt, now)
        XCTAssertEqual(record.wrongTries, MPINStore.maxWrongTries)
        MPINStore.preferenceKeys.forEach { XCTAssertNil(preference($0), $0) }
    }

    func testThePlainCopyStaysIfTheKeychainDoesNotTakeIt() {
        UserDefaults.standard.set("4821", forKey: "MPIN")
        storage.takesWrites = false

        store.moveFromPreferences()
        XCTAssertEqual(preference("MPIN"), "4821")
        XCTAssertNil(store.record())
        XCTAssertFalse(store.save("1357"), "a new one is not kept anywhere else")
        XCTAssertEqual(preference("MPIN"), "4821")

        storage.takesWrites = true
        store.moveFromPreferences()
        XCTAssertNil(preference("MPIN"))
        XCTAssertTrue(store.matches("4821"))
    }

    func testNothingToMoveLeavesTheStoredOne() {
        XCTAssertTrue(store.save("4821"))
        store.moveFromPreferences()
        XCTAssertTrue(store.matches("4821"))
    }

    func testRemoveForgetsBothCopies() {
        XCTAssertTrue(store.save("4821"))
        UserDefaults.standard.set("4821", forKey: "MPIN")
        store.remove()
        XCTAssertNil(store.record())
        XCTAssertNil(preference("MPIN"))
    }
}
