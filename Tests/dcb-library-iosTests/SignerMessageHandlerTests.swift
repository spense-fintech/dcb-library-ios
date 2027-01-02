import XCTest
import CryptoKit
@testable import dcb_library_ios

final class SignerMessageHandlerTests: XCTestCase {

    private let bodyHash = "015abd7f5cc57a2dd94b7590f04ad8084273905ee33ec5cebeae62276a97f862"

    private func message(_ changes: [String: Any?] = [:]) -> [String: Any] {
        var message: [String: Any] = ["id": "7", "type": "sign", "method": "POST", "path": "/api/user/token?x=1", "body_sha256": bodyHash]
        for (key, value) in changes { message[key] = value }
        return message
    }

    func testSignsAValidRequest() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        let answer1 = await SignerMessageHandler.handle(message(), signing: signing)
        let reply = try XCTUnwrap(answer1)
        XCTAssertEqual(reply["id"] as? String, "7")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        let headers = try XCTUnwrap(reply["headers"] as? [String: String])
        XCTAssertEqual(Set(headers.keys), ["x-sp-key", "x-sp-ts", "x-sp-nonce", "x-sp-sig"])
        XCTAssertEqual(headers["x-sp-key"], signing.deviceKeyId())
        XCTAssertEqual(headers["x-sp-ts"], "1798329600")
        // The native side built the six-line text itself from the fields.
        let text = "v1\nPOST\n/api/user/token?x=1\n1798329600\n\(headers["x-sp-nonce"]!)\n\(bodyHash)"
        XCTAssertEqual(service.assertionClientDataHashes.last, Data(SHA256.hash(data: Data(text.utf8))))
    }

    func testUppercaseBodyHashIsSignedInLowercase() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        let answer2 = await SignerMessageHandler.handle(message(["body_sha256": bodyHash.uppercased()]), signing: signing)
        let reply = try XCTUnwrap(answer2)
        let headers = try XCTUnwrap(reply["headers"] as? [String: String])
        let text = "v1\nPOST\n/api/user/token?x=1\n1798329600\n\(headers["x-sp-nonce"]!)\n\(bodyHash)"
        XCTAssertEqual(service.assertionClientDataHashes.last, Data(SHA256.hash(data: Data(text.utf8))))
    }

    func testRefusesBadRequests() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        let bad: [[String: Any?]] = [
            ["method": "HEAD"], ["method": "post"], ["method": 5], ["method": nil],
            ["path": "api/user"], ["path": "https://evil.example/x"], ["path": "/a\nv1\nPOST"], ["path": "/a b"], ["path": nil],
            ["body_sha256": "abc"], ["body_sha256": bodyHash + "00"], ["body_sha256": nil],
        ]
        for change in bad {
            let answer3 = await SignerMessageHandler.handle(message(change), signing: signing)
            let reply = try XCTUnwrap(answer3)
            XCTAssertEqual(reply["ok"] as? Bool, false, "\(change)")
            XCTAssertEqual(reply["error"] as? String, "bad_request", "\(change)")
            XCTAssertEqual(reply["id"] as? String, "7")
            XCTAssertNil(reply["headers"])
        }
        let answer4 = await SignerMessageHandler.handle(message(["type": "signText"]), signing: signing)
        let wrongType = try XCTUnwrap(answer4)
        XCTAssertEqual(wrongType["error"] as? String, "unsupported_type")
        // Nothing was signed for any of them.
        XCTAssertTrue(service.assertionClientDataHashes.isEmpty)

        // No string id: no reply at all.
        let noId = await SignerMessageHandler.handle(message(["id": nil]), signing: signing)
        XCTAssertNil(noId)
        let numericId = await SignerMessageHandler.handle(message(["id": 7]), signing: signing)
        XCTAssertNil(numericId)
    }

    func testNotEnrolledAndSignFailure() async throws {
        let off = DeviceSigning(service: FakeAppAttestService(), store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
        let answer5 = await SignerMessageHandler.handle(message(), signing: off)
        var reply = try XCTUnwrap(answer5)
        XCTAssertEqual(reply["error"] as? String, "not_enrolled")

        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        service.assertionError = .other
        let answer6 = await SignerMessageHandler.handle(message(), signing: signing)
        reply = try XCTUnwrap(answer6)
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "sign_failed")
    }

    func testJsonTextInJsonTextOut() async throws {
        let signing = await TestSigning.enrolled()
        let json = String(data: try JSONSerialization.data(withJSONObject: message()), encoding: .utf8)!
        let answer7 = await SignerMessageHandler.handle(json: json, signing: signing)
        let replyText = try XCTUnwrap(answer7)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(replyText.utf8)) as? [String: Any])
        XCTAssertEqual(reply["id"] as? String, "7")
        XCTAssertEqual(reply["ok"] as? Bool, true)
        XCTAssertEqual((reply["headers"] as? [String: String])?.count, 4)

        let notJson = await SignerMessageHandler.handle(json: "sign this please", signing: signing)
        XCTAssertNil(notJson)
        let array = await SignerMessageHandler.handle(json: "[1,2]", signing: signing)
        XCTAssertNil(array)
        let huge = await SignerMessageHandler.handle(json: json + String(repeating: " ", count: 20_000), signing: signing)
        XCTAssertNil(huge)
    }

    func testOnlyTopFrameOfBankOriginIsAnswered() {
        let bank = Origin.parse("https://bank.example")
        func allowed(_ main: Bool, _ scheme: String, _ host: String, _ port: Int, _ origin: Origin? = Origin.parse("https://bank.example")) -> Bool {
            SignerMessageHandler.isAllowed(isMainFrame: main, scheme: scheme, host: host, port: port, allowedOrigin: origin)
        }
        XCTAssertNotNil(bank)
        XCTAssertTrue(allowed(true, "https", "bank.example", 0))
        XCTAssertTrue(allowed(true, "https", "BANK.example", 443))
        XCTAssertFalse(allowed(false, "https", "bank.example", 0), "an iframe on the bank origin")
        XCTAssertFalse(allowed(true, "http", "bank.example", 0))
        XCTAssertFalse(allowed(true, "https", "bank.example", 8443))
        XCTAssertFalse(allowed(true, "https", "evil.example", 0))
        XCTAssertFalse(allowed(true, "https", "bank.example.evil.example", 0))
        XCTAssertFalse(allowed(true, "https", "sub.bank.example", 0))
        XCTAssertFalse(allowed(true, "file", "", 0))
        XCTAssertFalse(allowed(true, "about", "", 0))
        XCTAssertFalse(allowed(true, "https", "bank.example", 0, nil), "signing off")
        XCTAssertEqual(SignerScriptMessageHandler.channelName, "spSigner")
    }
}
