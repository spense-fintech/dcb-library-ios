import XCTest
import WebKit
@testable import dcb_library_ios

/// Drives the real `spSigner` channel in a WKWebView: the page calls
/// `window.webkit.messageHandlers.spSigner.postMessage(...)` and awaits the reply.
@MainActor
final class SignerWebChannelTests: XCTestCase, WKNavigationDelegate {

    private var loaded: CheckedContinuation<Void, Never>?

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.loaded?.resume()
            self.loaded = nil
        }
    }

    private func webView(signing: DeviceSigning, pageOrigin: String, html: String = "<html><body></body></html>") async -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(
            SignerScriptMessageHandler(signing: signing), contentWorld: .page, name: SignerScriptMessageHandler.channelName)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        await withCheckedContinuation { continuation in
            self.loaded = continuation
            webView.loadHTMLString(html, baseURL: URL(string: pageOrigin + "/page")!)
        }
        return webView
    }

    private let request = #"{"id":"1","type":"sign","method":"POST","path":"/api/x","body_sha256":"015abd7f5cc57a2dd94b7590f04ad8084273905ee33ec5cebeae62276a97f862"}"#

    /// Posts `request` from `target` (a JS expression for a window) and returns what the page saw.
    private func post(_ webView: WKWebView, from target: String = "window") async throws -> String {
        let script = """
        try {
            const reply = await \(target).webkit.messageHandlers.spSigner.postMessage(message);
            return "reply:" + reply;
        } catch (e) {
            return "rejected:" + e;
        }
        """
        let result = try await webView.callAsyncJavaScript(script, arguments: ["message": request], contentWorld: .page)
        return result as? String ?? ""
    }

    func testBankPageGetsHeaders() async throws {
        let signing = await TestSigning.enrolled()
        let webView = await webView(signing: signing, pageOrigin: "https://bank.example")
        let result = try await post(webView)
        XCTAssertTrue(result.hasPrefix("reply:"), result)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.dropFirst(6).utf8)) as? [String: Any])
        XCTAssertEqual(reply["id"] as? String, "1")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let headers = try XCTUnwrap(reply["headers"] as? [String: String])
        XCTAssertEqual(headers["x-sp-key"], signing.deviceKeyId())
        XCTAssertEqual(Set(headers.keys), ["x-sp-key", "x-sp-ts", "x-sp-nonce", "x-sp-sig"])
    }

    func testObjectMessageGetsObjectReply() async throws {
        let signing = await TestSigning.enrolled()
        let webView = await webView(signing: signing, pageOrigin: "https://bank.example")
        let script = """
        const reply = await window.webkit.messageHandlers.spSigner.postMessage(JSON.parse(message));
        return reply.ok + ":" + Object.keys(reply.headers).sort().join(",");
        """
        let result = try await webView.callAsyncJavaScript(script, arguments: ["message": request], contentWorld: .page)
        XCTAssertEqual(result as? String, "true:x-sp-key,x-sp-nonce,x-sp-sig,x-sp-ts")
    }

    func testOtherOriginsGetNoSignature() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        for origin in ["https://evil.example", "http://bank.example", "https://bank.example:8443", "https://bank.example.evil.example"] {
            let webView = await webView(signing: signing, pageOrigin: origin)
            let result = try await post(webView)
            XCTAssertTrue(result.hasPrefix("rejected:"), "\(origin): \(result)")
            XCTAssertFalse(result.contains("x-sp-"), origin)
        }
        XCTAssertTrue(service.assertionClientDataHashes.isEmpty)
    }

    func testFrameInsideBankPageGetsNoSignature() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        let html = #"<html><body><iframe id="f" srcdoc="<html><body>inner</body></html>"></iframe></body></html>"#
        let webView = await webView(signing: signing, pageOrigin: "https://bank.example", html: html)
        // Give the srcdoc frame time to load.
        _ = try await webView.callAsyncJavaScript(
            "const f = document.getElementById('f'); if (f.contentDocument.readyState !== 'complete') { await new Promise(r => f.addEventListener('load', r)); }",
            arguments: [:], contentWorld: .page)
        let result = try await post(webView, from: "document.getElementById('f').contentWindow")
        XCTAssertTrue(result.hasPrefix("rejected:"), result)
        XCTAssertTrue(service.assertionClientDataHashes.isEmpty)
        // The top frame of the same page is still answered.
        let top = try await post(webView)
        XCTAssertTrue(top.hasPrefix("reply:"), top)
    }

    func testBadMessageIsRejected() async throws {
        let signing = await TestSigning.enrolled()
        let webView = await webView(signing: signing, pageOrigin: "https://bank.example")
        let result = try await webView.callAsyncJavaScript(
            "try { return 'reply:' + await window.webkit.messageHandlers.spSigner.postMessage('sign this'); } catch (e) { return 'rejected:' + e; }",
            arguments: [:], contentWorld: .page)
        XCTAssertEqual((result as? String)?.hasPrefix("rejected:"), true)
    }
}
