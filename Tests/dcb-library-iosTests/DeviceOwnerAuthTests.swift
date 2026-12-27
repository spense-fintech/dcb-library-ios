import XCTest
@testable import dcb_library_ios

final class DeviceOwnerAuthTests: XCTestCase {

    private final class FakeContext: DeviceOwnerContext {
        var canCheckDeviceOwner = true
        var usesFaceID = false
        var passes = true
        private(set) var reasons = [String]()
        func checkDeviceOwner(reason: String, completion: @escaping (Bool) -> Void) {
            reasons.append(reason)
            completion(passes)
        }
    }

    func testPassAndFail() async {
        let context = FakeContext()
        var result = await DeviceOwnerAuth.authenticate(reason: "r", context: context, hostDeclaresFaceID: true)
        XCTAssertEqual(result, .success)
        context.passes = false
        result = await DeviceOwnerAuth.authenticate(reason: "r", context: context, hostDeclaresFaceID: true)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(context.reasons, ["r", "r"])
    }

    func testUnavailableWithoutPasscode() async {
        let context = FakeContext()
        context.canCheckDeviceOwner = false
        let result = await DeviceOwnerAuth.authenticate(reason: "r", context: context, hostDeclaresFaceID: true)
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(context.reasons.isEmpty)
    }

    func testFaceIDIsNotAttemptedWithoutUsageDescription() async {
        let context = FakeContext()
        context.usesFaceID = true
        var result = await DeviceOwnerAuth.authenticate(reason: "r", context: context, hostDeclaresFaceID: false)
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(context.reasons.isEmpty)
        result = await DeviceOwnerAuth.authenticate(reason: "r", context: context, hostDeclaresFaceID: true)
        XCTAssertEqual(result, .success)
    }

    func testGateOpensOnlyAfterCheckAndDeviceSession() async {
        var sessionCalls = 0
        func outcome(_ auth: DeviceOwnerAuthResult, session: Bool) async -> DeviceBindingOutcome {
            await DeviceOwnerGate.outcome(auth: auth) { sessionCalls += 1; return session }
        }
        var result = await outcome(.success, session: true)
        XCTAssertEqual(result, .proceed)
        result = await outcome(.success, session: false)
        XCTAssertEqual(result, .denied(status: "DEVICE_SESSION_FAILED"))
        XCTAssertEqual(sessionCalls, 2)
        // Without a passed check the device session is not even requested.
        result = await outcome(.failed, session: true)
        XCTAssertEqual(result, .denied(status: "DEVICE_AUTH_FAILED"))
        result = await outcome(.unavailable, session: true)
        XCTAssertEqual(result, .denied(status: "DEVICE_AUTH_UNAVAILABLE"))
        XCTAssertEqual(sessionCalls, 2)
    }

    func testStoredMPINIsDeleted() {
        let defaults = UserDefaults.standard
        defaults.set("1234", forKey: "MPIN")
        defaults.set("1798329600000", forKey: "MPIN_TIME")
        defaults.set("1798329600000", forKey: "MPIN_DISABLED_TIME")
        defaults.set("keep", forKey: "device_binding_id")
        defer { defaults.removeObject(forKey: "device_binding_id") }

        PartnerLibrary.removeStoredMPIN()

        XCTAssertNil(defaults.object(forKey: "MPIN"))
        XCTAssertNil(defaults.object(forKey: "MPIN_TIME"))
        XCTAssertNil(defaults.object(forKey: "MPIN_DISABLED_TIME"))
        XCTAssertEqual(defaults.string(forKey: "device_binding_id"), "keep")
    }
}
