import XCTest
@testable import dcb_library_ios

/// Whether device binding applies, from the server's next-step answer.
final class BindingCheckTests: XCTestCase {

    private var calls = [String]()

    private func applies(_ answer: [String: Any], bindingEnabled: Bool = true) async throws -> Bool {
        let library = PartnerLibrary(hostName: "https://bank.example", deviceBindingEnabled: bindingEnabled, whitelistedUrls: [], navigationBarDisabled: true)
        library.send = { url, method, _ in
            self.calls.append("\(method) \(url.path)")
            return answer
        }
        EnvManager.apiPath = "/api"
        return try await library.checkDeviceBinding(bank: "acme")
    }

    func testAppliesOnceOnboardingIsDone() async throws {
        var applies = try await self.applies(["path": "/banking/acme/onboarding/success"])
        XCTAssertTrue(applies)
        applies = try await self.applies(["path": "/banking/acme/onboarding/complete"])
        XCTAssertTrue(applies)
        applies = try await self.applies(["path": "/banking/acme/onboarding/pan"])
        XCTAssertFalse(applies)
        XCTAssertEqual(calls.first, "GET /api/banking/acme/onboarding/next")
    }

    func testDoesNotApplyToACustomerWithNoAccountTypeYet() async throws {
        let applies = try await self.applies(["type": "danger", "code": "BANK_ONBOARDING_ACCOUNT_TYPE_SET"])
        XCTAssertFalse(applies)
    }

    func testAnyOtherAnswerWithoutAPageDoesNotSay() async {
        let answers: [[String: Any]] = [
            [:],
            ["path": ""],
            ["path": 1],
            ["type": "error", "code": "NOT_LOGGEDIN"],
            ["type": "error", "code": "SERVICE_UNAVAILABLE"],
            ["message": "Endpoint not found"],
        ]
        for answer in answers {
            do {
                _ = try await applies(answer)
                XCTFail("\(answer) was taken as an answer")
            } catch {
                XCTAssertTrue(error is PartnerLibrary.NoNextPage, "\(error)")
            }
        }
    }

    func testIsNotAskedWithBindingOff() async throws {
        let applies = try await self.applies([:], bindingEnabled: false)
        XCTAssertFalse(applies)
        XCTAssertTrue(calls.isEmpty)
    }
}
