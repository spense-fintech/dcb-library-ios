import XCTest
import WebKit
@testable import dcb_library_ios

@MainActor
final class WebViewChallengeTests: XCTestCase {

    private func controller() -> WebViewController {
        WebViewController(urlString: nil, originalViewController: UIViewController()) { _ in }
    }

    /// WebKit looks delegate methods up by their Objective-C name. A method whose Swift
    /// name is only close to the protocol's compiles, but is never called.
    func testWebKitCanReachTheAuthenticationChallengeHandler() {
        XCTAssertTrue(WebViewController.instancesRespond(
            to: NSSelectorFromString("webView:didReceiveAuthenticationChallenge:completionHandler:")))
    }

    func testTheLegacyPathAnswersOnceWithOrWithoutAHost() {
        // A WebView that has not loaded anything has no host.
        for host: String? in [nil, "bank.example", ""] {
            var answers = [URLSession.AuthChallengeDisposition]()
            controller().handleLegacyChallenge(host: host) { disposition, _ in answers.append(disposition) }
            XCTAssertEqual(answers, [.performDefaultHandling], "host: \(host ?? "nil")")
        }
    }

    // MARK: - Against a real TLS server

    /// Loads https://example.com, so it runs only when asked for:
    /// `TEST_RUNNER_DCB_NETWORK_TESTS=1 xcodebuild test …`
    func testPinningRefusesAWebViewLoadWhoseKeyIsNotPinned() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["DCB_NETWORK_TESTS"] == "1", "needs the network")
        // The WebView loads only the configured host; anything else goes to Safari.
        let previousHost = EnvManager.hostName
        EnvManager.hostName = "https://example.com"
        defer {
            EnvManager.hostName = previousHost
            CertificatePinning.shared.setMismatchHandler(nil)
            CertificatePinning.shared.configure(mode: .off, pins: [], hostName: "https://example.com")
        }
        let wrongPin = Data(repeating: 7, count: 32).base64EncodedString()

        let mismatch = expectation(description: "mismatch reported")
        mismatch.assertForOverFulfill = false
        CertificatePinning.shared.setMismatchHandler { host in
            XCTAssertEqual(host, "example.com")
            mismatch.fulfill()
        }

        // The pinned load comes first: a connection already open is not checked again,
        // and an app sets its pins before it loads anything.
        CertificatePinning.shared.configure(mode: .enforce, pins: [wrongPin], hostName: "https://example.com")
        // Addresses no run has used, so nothing is answered from WebKit's cache.
        let pinned = try await titleAfterLoading("https://example.com/?pinned=\(UUID().uuidString)")
        XCTAssertNotEqual(pinned, "Example Domain")
        await fulfillment(of: [mismatch], timeout: 10)

        // With pinning off the page loads, so the refusal above came from the pin.
        CertificatePinning.shared.configure(mode: .off, pins: [wrongPin], hostName: "https://example.com")
        let unpinned = try await titleAfterLoading("https://example.com/?unpinned=\(UUID().uuidString)")
        XCTAssertEqual(unpinned, "Example Domain")
    }

    private func titleAfterLoading(_ address: String) async throws -> String {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let webViewController = WebViewController(urlString: address, originalViewController: UIViewController()) { _ in }
        window.rootViewController = webViewController
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let webView = try XCTUnwrap(webViewController.view.subviews.compactMap { $0 as? WKWebView }.first)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        for _ in 0..<100 where webView.isLoading {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return webView.title ?? ""
    }
}
