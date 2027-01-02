import XCTest
import CryptoKit
@testable import dcb_library_ios

final class DeviceSigningTests: XCTestCase {

    private let url = URL(string: "https://bank.example/api/user/token?x=1")!

    private func post(_ url: URL, body: String = #"{"encrypted":"AAAA"}"#) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Rebuilds the signed text from a signed request and checks the fake "assertion"
    /// was made over its SHA-256.
    private func assertSignatureCovers(_ request: URLRequest, keyId: String, file: StaticString = #filePath, line: UInt = #line) {
        let headers = request.allHTTPHeaderFields ?? [:]
        XCTAssertEqual(headers["x-sp-key"], keyId, file: file, line: line)
        let text = RequestSigning.signedText(
            method: request.httpMethod ?? "",
            pathWithQuery: RequestSigning.pathWithQuery(of: request.url!)!,
            timestamp: headers["x-sp-ts"] ?? "",
            nonce: headers["x-sp-nonce"] ?? "",
            bodySha256Hex: SpEncoding.hex(Data(SHA256.hash(data: request.httpBody ?? Data()))))
        let expected = FakeAppAttestService.assertionPrefix + Data(SHA256.hash(data: Data(text.utf8)))
        XCTAssertEqual(headers["x-sp-sig"], SpEncoding.base64Url(expected), file: file, line: line)
        XCTAssertEqual(SpEncoding.base64UrlDecode(headers["x-sp-nonce"] ?? "")?.count, 16, file: file, line: line)
    }

    func testOffByDefaultAndDoesNothingWhenOff() async throws {
        let store = InMemoryDeviceKeyStore()
        store.save(DeviceKeyRecord(origin: "https://bank.example", appAttestKeyId: "apple", keyId: "thumb"))
        let service = FakeAppAttestService()
        let signing = DeviceSigning(service: service, store: store, clock: FixedClock(now: 1))

        // Never configured, then configured off: same behaviour.
        for _ in 0..<2 {
            XCTAssertFalse(signing.isEnabled)
            XCTAssertNil(signing.allowedOrigin)
            XCTAssertNil(signing.deviceKeyId())
            let request = post(url)
            let signed = await signing.signed(request)
            XCTAssertFalse(signed.isSigned)
            XCTAssertEqual(signed.request, request)

            let server = FakeEnrolmentServer()
            let keyId = await signing.prepareDevice(appId: { "x" }, sdkVersion: "1", transport: server.transport)
            XCTAssertNil(keyId)
            XCTAssertTrue(server.calls.isEmpty)
            XCTAssertEqual(signing.deviceEnrolmentError(), "DEVICE_SIGNING_DISABLED")
            signing.configure(enabled: false, hostName: TestSigning.host)
        }
        XCTAssertTrue(service.keys.isEmpty)
        XCTAssertFalse(EnvManager.requestSigningEnabled)
    }

    func testPrepareDeviceEnrolsOnceThenAnswersLocally() async {
        let store = InMemoryDeviceKeyStore()
        let signing = DeviceSigning(service: FakeAppAttestService(), store: store, clock: FixedClock(now: 1))
        signing.configure(enabled: true, hostName: TestSigning.host)
        XCTAssertNil(signing.deviceKeyId())

        let server = FakeEnrolmentServer()
        let first = await signing.prepareDevice(appId: { "TEAM123456.com.example.app" }, sdkVersion: "1", transport: server.transport)
        XCTAssertNotNil(first)
        XCTAssertEqual(signing.deviceKeyId(), first)
        XCTAssertNil(signing.deviceEnrolmentError())
        XCTAssertEqual(store.load(origin: "https://bank.example")?.keyId, first)

        let second = await signing.prepareDevice(appId: { "TEAM123456.com.example.app" }, sdkVersion: "1", transport: server.transport)
        XCTAssertEqual(second, first)
        XCTAssertEqual(server.calls.count, 2)

        // A new SDK start finds the stored key without any network call.
        let restarted = DeviceSigning(service: FakeAppAttestService(), store: store, clock: FixedClock(now: 1))
        restarted.configure(enabled: true, hostName: TestSigning.host)
        XCTAssertEqual(restarted.deviceKeyId(), first)
        // A different bank host does not see it.
        restarted.configure(enabled: true, hostName: "https://other.example")
        XCTAssertNil(restarted.deviceKeyId())
    }

    func testConcurrentPrepareDeviceSharesOneEnrolment() async {
        let signing = DeviceSigning(service: FakeAppAttestService(), store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
        signing.configure(enabled: true, hostName: TestSigning.host)
        let server = FakeEnrolmentServer()
        async let a = signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: server.transport)
        async let b = signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: server.transport)
        let (first, second) = await (a, b)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(server.enrolBodies.count, 1)
    }

    func testFailedEnrolmentIsSoftAndReportsTheReason() async {
        let service = FakeAppAttestService()
        service.isSupported = false
        let signing = DeviceSigning(service: service, store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
        signing.configure(enabled: true, hostName: TestSigning.host)
        let keyId = await signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: FakeEnrolmentServer().transport)
        XCTAssertNil(keyId)
        XCTAssertNil(signing.deviceKeyId())
        XCTAssertEqual(signing.deviceEnrolmentError(), "DEVICE_APP_ATTEST_UNSUPPORTED")
        let signed = await signing.signed(post(url))
        XCTAssertFalse(signed.isSigned)
    }

    func testOnlyFinalEnrolmentRefusalsBlock() async {
        func refusal(enabled: Bool = true, answer: [String: Any]?) async -> String? {
            let signing = DeviceSigning(service: FakeAppAttestService(), store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
            signing.configure(enabled: enabled, hostName: "https://bank.example")
            var server = FakeEnrolmentServer()
            if let answer = answer { server.enrolAnswers = [answer] }
            _ = await signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: server.transport)
            return signing.enrolmentRefusal()?.code
        }
        var code = await refusal(answer: ["code": "ATTEST_INTEGRITY_FAILED"])
        XCTAssertEqual(code, "ATTEST_INTEGRITY_FAILED")
        code = await refusal(answer: ["code": "ATTEST_KEY_NOT_HARDWARE"])
        XCTAssertEqual(code, "ATTEST_KEY_NOT_HARDWARE")
        code = await refusal(answer: ["code": "ATTEST_KEY_REVOKED"])
        XCTAssertEqual(code, "ATTEST_KEY_REVOKED")
        // A reason that can pass later, a successful enrolment and signing off: no block.
        code = await refusal(answer: ["message": "server error"])
        XCTAssertNil(code)
        code = await refusal(answer: nil)
        XCTAssertNil(code)
        code = await refusal(enabled: false, answer: ["code": "ATTEST_INTEGRITY_FAILED"])
        XCTAssertNil(code)
    }

    func testNonHttpsHostNeverSigns() async {
        let signing = DeviceSigning(service: FakeAppAttestService(), store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
        signing.configure(enabled: true, hostName: "http://bank.example")
        XCTAssertNil(signing.allowedOrigin)
        let server = FakeEnrolmentServer()
        let keyId = await signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: server.transport)
        XCTAssertNil(keyId)
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testSignsBodyExactlyAsSent() async {
        let signing = await TestSigning.enrolled()
        let request = post(url)
        let signed = await signing.signed(request)
        XCTAssertTrue(signed.isSigned)
        XCTAssertEqual(signed.request.httpBody, request.httpBody)
        XCTAssertEqual(signed.request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(signed.request.value(forHTTPHeaderField: "x-sp-ts"), "1798329600")
        assertSignatureCovers(signed.request, keyId: signing.deviceKeyId()!)

        // No body: line 6 is the hash of zero bytes; default method is GET.
        let get = await signing.signed(URLRequest(url: URL(string: "https://bank.example/api/user/session")!))
        XCTAssertTrue(get.isSigned)
        assertSignatureCovers(get.request, keyId: signing.deviceKeyId()!)
    }

    func testOnlyBankOriginOverHttpsIsSigned() async {
        let signing = await TestSigning.enrolled()
        for other in ["https://evil.example/api/user/token",
                      "http://bank.example/api/user/token",
                      "https://bank.example:8443/api/user/token",
                      "https://bank.example.evil.example/api/user/token",
                      "https://evil.example/?https://bank.example"] {
            let request = post(URL(string: other)!)
            let signed = await signing.signed(request)
            XCTAssertFalse(signed.isSigned, other)
            XCTAssertEqual(signed.request, request, other)
        }
    }

    func testClockSkewRetriesOnceWithServerTime() async throws {
        let clock = FixedClock(now: 1_000)
        let signing = await TestSigning.enrolled(clock: clock)
        var sent = [URLRequest]()
        let (data, response) = try await signing.send(post(url)) { request in
            sent.append(request)
            if sent.count == 1 {
                return (Data(#"{"code":"SIG_CLOCK_SKEW","server_time":1798329600}"#.utf8), TestSigning.response(self.url, status: 401))
            }
            return (Data(#"{"ok":true}"#.utf8), TestSigning.response(self.url, status: 200))
        }
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(clock.serverTimes, [1_798_329_600])
        XCTAssertEqual(sent[0].value(forHTTPHeaderField: "x-sp-ts"), "1000")
        XCTAssertEqual(sent[1].value(forHTTPHeaderField: "x-sp-ts"), "1798329600")
        XCTAssertNotEqual(sent[0].value(forHTTPHeaderField: "x-sp-nonce"), sent[1].value(forHTTPHeaderField: "x-sp-nonce"))
        XCTAssertEqual(sent[0].httpBody, sent[1].httpBody)
        assertSignatureCovers(sent[1], keyId: signing.deviceKeyId()!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"ok":true}"#)
    }

    func testClockSkewIsRetriedOnlyOnce() async throws {
        let signing = await TestSigning.enrolled(clock: FixedClock(now: 1_000))
        var count = 0
        let (_, response) = try await signing.send(post(url)) { _ in
            count += 1
            return (Data(#"{"code":"SIG_CLOCK_SKEW","server_time":"1798329600"}"#.utf8), TestSigning.response(self.url, status: 401))
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
    }

    func testOtherErrorsAreNotRetried() async throws {
        let signing = await TestSigning.enrolled()
        let bodies: [(Int, String)] = [
            (401, #"{"code":"SIG_INVALID"}"#),
            (401, #"{"code":"SIG_REPLAYED","server_time":1798329600}"#),
            (400, #"{"code":"SIG_CLOCK_SKEW","server_time":1798329600}"#),
            (401, "<html>"),
        ]
        for (status, body) in bodies {
            var count = 0
            _ = try await signing.send(post(url)) { _ in
                count += 1
                return (Data(body.utf8), TestSigning.response(self.url, status: status))
            }
            XCTAssertEqual(count, 1, body)
        }
    }

    func testUnsignedCallsAreSentUnchangedAndNeverRetried() async throws {
        let signing = DeviceSigning(service: FakeAppAttestService(), store: InMemoryDeviceKeyStore(), clock: FixedClock(now: 1))
        let request = post(url)
        var sent = [URLRequest]()
        _ = try await signing.send(request) { request in
            sent.append(request)
            return (Data(#"{"code":"SIG_CLOCK_SKEW","server_time":1798329600}"#.utf8), TestSigning.response(self.url, status: 401))
        }
        XCTAssertEqual(sent, [request])
    }

    func testSignFailureSendsUnsigned() async throws {
        let service = FakeAppAttestService()
        let signing = await TestSigning.enrolled(service: service)
        service.assertionError = .other
        let request = post(url)
        var sent = [URLRequest]()
        _ = try await signing.send(request) { request in
            sent.append(request)
            return (Data("{}".utf8), TestSigning.response(self.url, status: 200))
        }
        XCTAssertEqual(sent, [request])
        // A passing failure keeps the enrolment.
        XCTAssertNotNil(signing.deviceKeyId())
    }

    func testRevokedKeyIsForgottenAndNotRetried() async throws {
        let store = InMemoryDeviceKeyStore()
        let signing = await TestSigning.enrolled(store: store)
        let oldKeyId = signing.deviceKeyId()
        var count = 0
        let (_, response) = try await signing.send(post(url)) { _ in
            count += 1
            return (Data(#"{"code":"SIG_KEY_REVOKED"}"#.utf8), TestSigning.response(self.url, status: 401))
        }
        XCTAssertEqual(count, 1)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        XCTAssertNil(signing.deviceKeyId())
        XCTAssertNil(store.load(origin: "https://bank.example"))

        // The next enrolment makes a new key.
        let newKeyId = await signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: FakeEnrolmentServer().transport)
        XCTAssertNotNil(newKeyId)
        XCTAssertNotEqual(newKeyId, oldKeyId)
    }

    func testRevocationNeedsA401OnASignedCall() async throws {
        // Another status, or the same words on an unsigned call, change nothing.
        let signing = await TestSigning.enrolled()
        _ = try await signing.send(post(url)) { _ in
            (Data(#"{"code":"SIG_KEY_REVOKED"}"#.utf8), TestSigning.response(self.url, status: 400))
        }
        XCTAssertNotNil(signing.deviceKeyId())
        let other = URL(string: "https://other.example/api")!
        _ = try await signing.send(post(other)) { _ in
            (Data(#"{"code":"SIG_KEY_REVOKED"}"#.utf8), TestSigning.response(other, status: 401))
        }
        XCTAssertNotNil(signing.deviceKeyId())
    }

    func testLostKeyIsForgottenSoTheDeviceCanEnrolAgain() async {
        let service = FakeAppAttestService()
        let store = InMemoryDeviceKeyStore()
        let signing = await TestSigning.enrolled(service: service, store: store)
        let oldKeyId = signing.deviceKeyId()
        service.assertionError = .invalidKey
        let signed = await signing.signed(post(url))
        XCTAssertFalse(signed.isSigned)
        XCTAssertNil(signing.deviceKeyId())
        XCTAssertNil(store.load(origin: "https://bank.example"))

        service.assertionError = nil
        let newKeyId = await signing.prepareDevice(appId: { "a" }, sdkVersion: "1", transport: FakeEnrolmentServer().transport)
        XCTAssertNotNil(newKeyId)
        XCTAssertNotEqual(newKeyId, oldKeyId)
    }
}
