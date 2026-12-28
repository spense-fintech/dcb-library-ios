import XCTest
@testable import dcb_library_ios

final class WebNavigationPolicyTests: XCTestCase {

    private let bank = "https://bank.example"
    private let list = ["api.razorpay.com", "https://kyc.partner.example/start"]

    private func decide(_ text: String, list: [String]? = nil) -> WebNavigationPolicy.Decision {
        WebNavigationPolicy.decide(url: URL(string: text)!, hostName: bank, whitelistedUrls: list ?? self.list)
    }

    func testBankPagesLoadEvenWithAnEmptyAllowList() {
        XCTAssertEqual(decide("https://bank.example/banking/dcb/home", list: []), .allow)
        XCTAssertEqual(decide("https://BANK.example:443/x", list: []), .allow)
    }

    func testAllowListMatchesHostsNotText() {
        XCTAssertEqual(decide("https://api.razorpay.com/v1/checkout"), .allow)
        XCTAssertEqual(decide("https://sub.api.razorpay.com/"), .allow)
        XCTAssertEqual(decide("https://kyc.partner.example/other"), .allow)
        // The bank's or an allowed host's name elsewhere in the address does not count.
        XCTAssertEqual(decide("https://evil.example/?https://bank.example"), .openExternally)
        XCTAssertEqual(decide("https://evil.example/api.razorpay.com"), .openExternally)
        XCTAssertEqual(decide("https://bank.example.evil.example/"), .openExternally)
        XCTAssertEqual(decide("https://notapi.razorpay.com.evil.example/"), .openExternally)
        XCTAssertEqual(decide("https://xapi.razorpay.com/"), .openExternally)
        XCTAssertEqual(decide("https://bank.example@evil.example/"), .openExternally)
        // Not https, or another port of the bank host.
        XCTAssertEqual(decide("http://bank.example/"), .openExternally)
        XCTAssertEqual(decide("https://bank.example:8443/"), .openExternally)
        XCTAssertEqual(decide("http://api.razorpay.com/"), .openExternally)
        XCTAssertEqual(decide("tel:18001234567"), .openExternally)
        XCTAssertEqual(decide("file:///etc/hosts"), .openExternally)
    }

    func testBlobFollowsItsPageOrigin() {
        XCTAssertEqual(decide("blob:https://bank.example/0b1c"), .allow)
        XCTAssertEqual(decide("blob:https://evil.example/0b1c?https://bank.example"), .openExternally)
    }

    func testDownloadsOnlyFromAllowedHosts() {
        XCTAssertEqual(decide("https://bank.example/api/statements/1"), .download)
        XCTAssertEqual(decide("https://bank.example/files/a.pdf"), .download)
        XCTAssertEqual(decide("https://evil.example/a.pdf"), .openExternally)
        XCTAssertEqual(decide("https://evil.example/download?https://bank.example"), .openExternally)
    }

    func testOnlyTheBankCanCloseTheJourney() {
        XCTAssertEqual(decide("https://bank.example/api/user/redirect?status=SUCCESS"), .close(status: "SUCCESS"))
        XCTAssertEqual(decide("https://bank.example/api/user/session-expired?status=EXPIRED"), .close(status: "EXPIRED"))
        XCTAssertEqual(decide("https://bank.example/api/user/redirect"), .close(status: "USER_CLOSED"))
        XCTAssertEqual(decide("https://evil.example/api/user/redirect?status=SUCCESS"), .openExternally)
        XCTAssertEqual(decide("https://api.razorpay.com/api/user/redirect?status=SUCCESS"), .allow)
    }

    func testMediaOrigins() {
        func allowed(_ scheme: String, _ host: String, _ port: Int) -> Bool {
            WebNavigationPolicy.isAllowedOrigin(scheme: scheme, host: host, port: port, hostName: bank, whitelistedUrls: list)
        }
        XCTAssertTrue(allowed("https", "bank.example", 0))
        XCTAssertTrue(allowed("https", "api.razorpay.com", 443))
        XCTAssertFalse(allowed("https", "evil.example", 0))
        XCTAssertFalse(allowed("http", "bank.example", 0))
        XCTAssertFalse(allowed("https", "bank.example", 8443))
    }

    func testCookiesAndDataOfTheBankOnly() {
        func cookie(_ domain: String) -> Bool { WebNavigationPolicy.cookieBelongsToBank(domain: domain, hostName: "https://uat.bank.example") }
        XCTAssertTrue(cookie("uat.bank.example"))
        XCTAssertTrue(cookie(".bank.example"))
        XCTAssertTrue(cookie("bank.example"))
        XCTAssertFalse(cookie("other.example"))
        XCTAssertFalse(cookie("prod.bank.example"))
        XCTAssertFalse(cookie("evilbank.example"))
        XCTAssertFalse(cookie(""))
        XCTAssertTrue(WebNavigationPolicy.dataRecordBelongsToBank(displayName: "bank.example", hostName: "https://uat.bank.example"))
        XCTAssertFalse(WebNavigationPolicy.dataRecordBelongsToBank(displayName: "partner.example", hostName: "https://uat.bank.example"))
    }
}
