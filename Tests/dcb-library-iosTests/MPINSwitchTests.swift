import XCTest
@testable import dcb_library_ios

final class MPINSwitchTests: XCTestCase {

    private let mpinKeys = MPINStore.preferenceKeys

    private func library() -> PartnerLibrary {
        PartnerLibrary(hostName: "https://bank.example", deviceBindingEnabled: true, whitelistedUrls: [], navigationBarDisabled: true)
    }

    private func isOn(answer: Result<[String: Any], Error>) async -> Bool {
        let library = library()
        library.send = { _, _, _ in try answer.get() }
        return await library.isMPINSwitchedOn()
    }

    func testIsOffUnlessTheServerSaysTrue() async {
        let key = "toggle:sdk.device_binding.mpin"
        var on = await isOn(answer: .success([:]))
        XCTAssertFalse(on, "no row")
        on = await isOn(answer: .success([key: false]))
        XCTAssertFalse(on)
        on = await isOn(answer: .success([key: "true"]))
        XCTAssertFalse(on, "text is not the switch")
        on = await isOn(answer: .success(["type": "error", "message": "nope"]))
        XCTAssertFalse(on)
        on = await isOn(answer: .failure(URLError(.timedOut)))
        XCTAssertFalse(on, "no answer")
        on = await isOn(answer: .success([key: true, "toggle:onboarding.aeps.consent": false]))
        XCTAssertTrue(on)
    }

    func testAsksCBPsFeatureSwitches() async {
        var calls = [String]()
        let library = library()
        library.send = { url, method, _ in
            calls.append("\(method) \(url.path)")
            return [:]
        }
        EnvManager.apiPath = "/api"
        _ = await library.isMPINSwitchedOn()
        XCTAssertEqual(calls, ["GET /api/config"])
    }

    func testWhatTheCustomerHasToDo() {
        func step(_ isBound: Bool, _ usesMPIN: Bool, _ hasMPIN: Bool) -> PartnerLibrary.UnlockStep {
            PartnerLibrary.unlockStep(isBound: isBound, usesMPIN: usesMPIN, hasMPIN: hasMPIN)
        }
        // Switch off: the phone's own check, whether or not an old MPIN is still there.
        XCTAssertEqual(step(true, false, false), .ownerCheck)
        XCTAssertEqual(step(true, false, true), .ownerCheck)
        // Switch on: the MPIN, and a phone without one binds again to set it.
        XCTAssertEqual(step(true, true, true), .enterMPIN)
        XCTAssertEqual(step(true, true, false), .bindDevice)
        // A phone that is not bound binds first, whatever else is true.
        for usesMPIN in [false, true] {
            for hasMPIN in [false, true] {
                XCTAssertEqual(step(false, usesMPIN, hasMPIN), .bindDevice)
            }
        }
    }

    /// The switch is read only after login, so starting the library must not throw
    /// away the MPIN a partner with the switch on needs; it moves it to the keychain.
    func testStartingTheLibraryMovesAStoredMPINOutOfThePreferences() {
        let defaults = UserDefaults.standard
        let original = MPINStore.shared
        MPINStore.shared = MPINStore(storage: MemoryMPINStorage())
        defer {
            MPINStore.shared = original
            mpinKeys.forEach { defaults.removeObject(forKey: $0) }
        }
        defaults.set("1234", forKey: "MPIN")
        _ = library()
        XCTAssertTrue(MPINStore.shared.matches("1234"))
        XCTAssertNil(defaults.string(forKey: "MPIN"))
    }
}
