import XCTest
import UIKit
@testable import dcb_library_ios

/// What `open` did, in order.
private final class Journal {
    private let lock = NSLock()
    private var entries = [String]()

    func add(_ entry: String) {
        lock.lock(); defer { lock.unlock() }
        entries.append(entry)
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }
}

@MainActor
private final class FakeScreens: OpenScreens {
    private let journal: Journal
    init(_ journal: Journal) { self.journal = journal }

    func showLoader() async { journal.add("loader shown") }
    func hideLoader() async { journal.add("loader hidden") }
    func showRefusal(code: String, message: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        journal.add("refusal \(code)")
        // The customer closes the screen.
        completion(.denied(status: code))
    }
    func startJourney(module: String, completion: @escaping (WebViewCallback) -> Void) {
        journal.add("journey \(module)")
    }
}

/// `PartnerLibrary.open` against a fake bank and fake screens.
final class OpenPathTests: XCTestCase {

    private let host = "https://bank.example"
    private let module = "/banking/acme/home"

    private let challenge = "POST /api/device/attest/challenge"
    private let enrol = "POST /api/device/attest/enrol"
    private let login = "POST /api/user/token"

    private var journal = Journal()
    /// Bank cookies the native client still held at each call.
    private var cookiesAtCalls = [[String]]()
    private var enrolAnswer: [String: Any]?
    private var enrolError: Error?
    private var loginError: Error?
    private var loginAnswer: [String: Any]?
    private var statuses = [String]()
    private var loginBody: [String: Any]?

    override func setUp() {
        super.setUp()
        journal = Journal()
        cookiesAtCalls = []
        enrolAnswer = nil
        enrolError = nil
        loginError = nil
        loginAnswer = nil
        statuses = []
        loginBody = nil
        deleteTestCookies()
    }

    override func tearDown() {
        deleteTestCookies()
        super.tearDown()
    }

    private func library(signingOn: Bool, service: FakeAppAttestService = FakeAppAttestService()) -> PartnerLibrary {
        let library = PartnerLibrary(hostName: host, deviceBindingEnabled: false, whitelistedUrls: [], navigationBarDisabled: true)
        let signing = DeviceSigning(service: service, store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1_798_329_600))
        signing.configure(enabled: signingOn, hostName: host)
        library.signing = signing
        library.send = { url, method, body in
            self.journal.add("\(method) \(url.path)")
            self.cookiesAtCalls.append(self.testCookies(domain: "bank.example"))
            switch url.path {
            case "/api/device/attest/challenge":
                return ["challenge": "challenge-one"]
            case "/api/device/attest/enrol":
                if let error = self.enrolError { throw error }
                return self.enrolAnswer ?? ["status": "enrolled", "key_id": body?["key_id"] as? String ?? ""]
            default:
                self.loginBody = body
                if let error = self.loginError { throw error }
                return self.loginAnswer ?? ["code": "USER_LOGIN_SUCCESS"]
            }
        }
        let journal = self.journal
        library.makeScreens = { _, _ in FakeScreens(journal) }
        return library
    }

    private func open(_ library: PartnerLibrary) async throws {
        let viewController = await UIViewController()
        try await library.open(on: viewController, token: "token", module: module) { callback in
            if case .redirect(let status) = callback { self.statuses.append(status) }
        }
    }

    // MARK: - Order

    func testLoaderThenEnrolmentThenLoginThenJourney() async throws {
        let library = library(signingOn: true)
        try await open(library)
        // The journey takes the loader over, so `open` does not hide it here.
        XCTAssertEqual(journal.all, ["loader shown", challenge, enrol, login, "journey \(module)"])
        XCTAssertNotNil(library.deviceKeyId())
    }

    func testARefusedPhoneStopsBeforeTheLoginCall() async throws {
        enrolAnswer = ["code": "ATTEST_INTEGRITY_FAILED"]
        try await open(library(signingOn: true))
        XCTAssertEqual(journal.all, ["loader shown", challenge, enrol, "loader hidden", "refusal ATTEST_INTEGRITY_FAILED"])
        XCTAssertEqual(statuses, ["ATTEST_INTEGRITY_FAILED"])
    }

    func testSigningOffLogsInWithoutEnrolling() async throws {
        try await open(library(signingOn: false))
        XCTAssertEqual(journal.all, ["loader shown", login, "journey \(module)"])
    }

    func testAFailedEnrolmentDoesNotStopTheJourney() async throws {
        enrolError = URLError(.timedOut)
        try await open(library(signingOn: true))
        XCTAssertEqual(journal.all, ["loader shown", challenge, enrol, login, "journey \(module)"])
        XCTAssertTrue(statuses.isEmpty)
    }

    func testAPhoneWithoutAppAttestStillLogsIn() async throws {
        let service = FakeAppAttestService()
        service.isSupported = false
        try await open(library(signingOn: true, service: service))
        XCTAssertEqual(journal.all, ["loader shown", login, "journey \(module)"])
    }

    func testAFailedLoginHidesTheLoaderAndThrows() async {
        loginError = URLError(.notConnectedToInternet)
        do {
            try await open(library(signingOn: false))
            XCTFail("open should have thrown")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(journal.all, ["loader shown", login, "loader hidden"])
    }

    func testARefusedLoginReportsTheServersCodeAndOpensNothing() async throws {
        loginAnswer = ["type": "error", "code": "USER_TOKEN_UNAUTHORIZED", "message": "Unauthorized"]
        try await open(library(signingOn: false))
        XCTAssertEqual(journal.all, ["loader shown", login, "loader hidden"])
        XCTAssertEqual(statuses, ["USER_TOKEN_UNAUTHORIZED"])
    }

    func testAnAnswerThatDoesNotSayItWorkedOpensNothing() async throws {
        for answer: [String: Any] in [[:], ["message": "server error"], ["code": ""], ["code": 500]] {
            journal = Journal()
            statuses = []
            loginAnswer = answer
            try await open(library(signingOn: false))
            XCTAssertEqual(journal.all, ["loader shown", login, "loader hidden"], "\(answer)")
            XCTAssertEqual(statuses, ["USER_LOGIN_FAILED"], "\(answer)")
        }
    }

    // MARK: - Jailbreak report

    func testTheLoginCallCarriesWhatTheJailbreakCheckFound() async throws {
        for signals: [String] in [[], ["files", "libraries"]] {
            let library = library(signingOn: false)
            library.jailbreakSignals = { signals }
            try await open(library)
            XCTAssertEqual(loginBody?["jailbreak_signals"] as? [String], signals)
            XCTAssertEqual(loginBody?["token"] as? String, "token")
            XCTAssertEqual(journal.all.last, "journey \(module)", "reporting does not block")
        }
    }

    func testNothingIsSaidWhereNothingWasChecked() async throws {
        // The Simulator, where these tests run, is not checked.
        try await open(library(signingOn: false))
        XCTAssertEqual(loginBody.map { Set($0.keys) }, ["token"])
    }

    // MARK: - The previous customer's session

    func testBankCookiesAreClearedBeforeTheFirstCall() async throws {
        setTestCookie(domain: "bank.example")
        setTestCookie(domain: "partner.example")
        try await open(library(signingOn: true))
        XCTAssertEqual(cookiesAtCalls, [[], [], []])
        XCTAssertEqual(testCookies(domain: "partner.example"), ["open-path-test"], "the host app's cookies stay")
    }

    private func setTestCookie(domain: String) {
        let cookie = HTTPCookie(properties: [.name: "open-path-test", .value: "previous-customer", .domain: domain, .path: "/"])!
        HTTPCookieStorage.shared.setCookie(cookie)
        XCTAssertEqual(testCookies(domain: domain), ["open-path-test"])
    }

    private func testCookies(domain: String) -> [String] {
        (HTTPCookieStorage.shared.cookies ?? [])
            .filter { $0.name == "open-path-test" && $0.domain == domain }
            .map { $0.name }
    }

    private func deleteTestCookies() {
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == "open-path-test" {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }
}

/// The loader itself, on real view controllers. This test bundle has no app around
/// it, so UIKit presents but never finishes a dismissal: the checks that need the
/// screen to be gone run only when the tests are hosted in an app.
@MainActor
final class OpenLoaderTests: XCTestCase {

    private func onScreen() -> (UIWindow, UIViewController, ViewTransitionCoordinator) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let library = PartnerLibrary(hostName: "https://bank.example", deviceBindingEnabled: false, whitelistedUrls: [], navigationBarDisabled: true)
        return (window, root, ViewTransitionCoordinator(viewController: root, library: library))
    }

    private func needsAHostApp() throws {
        try XCTSkipUnless(Bundle.main.bundlePath.hasSuffix(".app"), "UIKit finishes a dismissal only inside an app")
    }

    func testShowsOneLoaderAndNeverWaitsForeverForItToGo() async {
        let (window, root, coordinator) = onScreen()
        await coordinator.showLoader()
        XCTAssertTrue(root.presentedViewController is LoaderViewController)
        let loader = coordinator.loaderViewController
        await coordinator.showLoader()
        XCTAssertTrue(coordinator.loaderViewController === loader, "a second loader was put up")
        // UIKit does not report this dismissal here; hideLoader must still return.
        await coordinator.hideLoader()
        XCTAssertNil(coordinator.loaderViewController)
        window.isHidden = true
    }

    func testShowsOneLoaderAndRemovesIt() async throws {
        try needsAHostApp()
        let (window, root, coordinator) = onScreen()
        await coordinator.showLoader()
        let loader = root.presentedViewController
        XCTAssertTrue(loader is LoaderViewController)
        await coordinator.showLoader()
        XCTAssertNil(loader?.presentedViewController, "a second loader was put on top")
        await coordinator.hideLoader()
        XCTAssertNil(root.presentedViewController)
        window.isHidden = true
    }

    func testRemovesTheLoaderWhenSomethingWasPresentedOverIt() async throws {
        try needsAHostApp()
        let (window, root, coordinator) = onScreen()
        await coordinator.showLoader()
        let overIt = UIViewController()
        root.presentedViewController?.present(overIt, animated: false)
        XCTAssertNotNil(overIt.presentingViewController)
        await coordinator.hideLoader()
        XCTAssertNil(root.presentedViewController)
        window.isHidden = true
    }

    func testAScreenOutsideAWindowDoesNotHang() async {
        let library = PartnerLibrary(hostName: "https://bank.example", deviceBindingEnabled: false, whitelistedUrls: [], navigationBarDisabled: true)
        let coordinator = ViewTransitionCoordinator(viewController: UIViewController(), library: library)
        await coordinator.showLoader()
        XCTAssertNil(coordinator.loaderViewController)
        await coordinator.hideLoader()
    }
}
