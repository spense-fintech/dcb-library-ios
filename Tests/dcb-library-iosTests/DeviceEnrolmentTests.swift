import XCTest
import CryptoKit
@testable import dcb_library_ios

final class AppAttestAttestationTests: XCTestCase {

    func testReadsPublicKeyAndThumbprintFromAttestation() throws {
        let key = P256.Signing.PrivateKey().publicKey
        let attestation = try AppAttestAttestation(attestationObject: TestAttestation.object(publicKey: key))

        XCTAssertEqual(attestation.publicKeyX963, key.x963Representation)
        // The DER SubjectPublicKeyInfo must be byte-for-byte what CryptoKit produces.
        XCTAssertEqual(attestation.spkiDer, key.derRepresentation)
        XCTAssertEqual(attestation.keyId, SpEncoding.base64Url(Data(SHA256.hash(data: key.derRepresentation))))
        XCTAssertEqual(attestation.rpIdHash, Data(SHA256.hash(data: Data("TEAM123456.com.example.app".utf8))))

        let appleKeyId = Data(SHA256.hash(data: key.x963Representation)).base64EncodedString()
        XCTAssertTrue(attestation.matches(appAttestKeyId: appleKeyId))
        let other = P256.Signing.PrivateKey().publicKey
        XCTAssertFalse(attestation.matches(appAttestKeyId: Data(SHA256.hash(data: other.x963Representation)).base64EncodedString()))
        XCTAssertFalse(attestation.matches(appAttestKeyId: "not base64!"))
    }

    func testRejectsMalformedAttestations() {
        let key = P256.Signing.PrivateKey().publicKey
        let good = TestAttestation.object(publicKey: key)

        XCTAssertThrowsError(try AppAttestAttestation(attestationObject: Data()))
        XCTAssertThrowsError(try AppAttestAttestation(attestationObject: Data("hello".utf8)))
        // Every truncation must fail cleanly, never crash.
        for length in 0..<good.count {
            XCTAssertThrowsError(try AppAttestAttestation(attestationObject: good.prefix(length)), "length \(length)")
        }
        // No attested credential flag.
        let noCredential = TestAttestation.authenticatorData(publicKey: key, flags: 0x00)
        XCTAssertThrowsError(try AppAttestAttestation(attestationObject: TestAttestation.object(authenticatorData: noCredential)))
        // A deeply nested array must not recurse without limit.
        XCTAssertThrowsError(try AppAttestAttestation(attestationObject: Data(repeating: 0x81, count: 10_000)))
        // A map that claims far more entries than there are bytes.
        XCTAssertThrowsError(try AppAttestAttestation(attestationObject: Data([0xbb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])))
    }
}

final class DeviceEnrolmentTests: XCTestCase {

    private func enrolment(_ service: FakeAppAttestService, _ server: FakeEnrolmentServer, phoneId: String? = nil) -> DeviceEnrolment {
        DeviceEnrolment(service: service, transport: server.transport, origin: "https://bank.example",
                        appId: "TEAM123456.com.example.app", sdkVersion: "9.9.9",
                        attestRetryDelays: [1, 2], sleep: { _ in }, phoneId: phoneId)
    }

    func testAppleServiceUnavailableIsRetriedWithTheSameKey() async {
        final class Waits { var values = [UInt64]() }
        let waits = Waits()
        func run(failures: Int) async -> (Result<DeviceKeyRecord, DeviceEnrolment.Failure>, FakeAppAttestService, FakeEnrolmentServer) {
            let service = FakeAppAttestService()
            service.attestError = .serverUnavailable
            service.attestErrorCount = failures
            let server = FakeEnrolmentServer()
            let enrolment = DeviceEnrolment(service: service, transport: server.transport, origin: "https://bank.example",
                                            appId: "a", sdkVersion: "1",
                                            attestRetryDelays: [10, 20], sleep: { waits.values.append($0) })
            return (await enrolment.run(), service, server)
        }

        // Two failed tries, then Apple answers: one key, one challenge, enrolled.
        var (result, service, server) = await run(failures: 2)
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(service.attestCalls.count, 3)
        XCTAssertEqual(Set(service.attestCalls).count, 1)
        XCTAssertEqual(service.keys.count, 1)
        XCTAssertEqual(server.calls.map { $0.path }, ["/device/attest/challenge", "/device/attest/enrol"])
        XCTAssertEqual(waits.values, [10, 20])

        // Still unreachable after the last wait: reported, nothing sent to enrol.
        waits.values = []
        (result, service, server) = await run(failures: 3)
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_ATTEST_SERVICE_UNAVAILABLE")))
        XCTAssertEqual(service.attestCalls.count, 3)
        XCTAssertTrue(server.enrolBodies.isEmpty)
        XCTAssertEqual(waits.values, [10, 20])
    }

    func testARevokedKeyHasTheAgreedText() {
        XCTAssertEqual(DeviceEnrolment.customerMessage(for: "ATTEST_KEY_REVOKED"),
                       "This phone can no longer be used for this service. Please contact your bank for help.")
    }

    func testCustomerMessageOnlyForFinalRefusals() {
        for code in ["ATTEST_INTEGRITY_FAILED", "ATTEST_KEY_NOT_HARDWARE", "ATTEST_APP_NOT_REGISTERED", "ATTEST_KEY_REVOKED"] {
            XCTAssertNotNil(DeviceEnrolment.customerMessage(for: code), code)
        }
        for code in ["ATTEST_CHALLENGE_INVALID", "DEVICE_ATTEST_SERVICE_UNAVAILABLE", "DEVICE_ENROL_FAILED",
                     "DEVICE_SIGNING_DISABLED", "DEVICE_APP_ATTEST_UNSUPPORTED", "SOMETHING_ELSE"] {
            XCTAssertNil(DeviceEnrolment.customerMessage(for: code), code)
        }
    }

    func testThePhoneIdIsSentWhenThereIsOne() async {
        let server = FakeEnrolmentServer()
        _ = await enrolment(FakeAppAttestService(), server, phoneId: "phone-1").run()
        XCTAssertEqual(server.enrolBodies.first?["device_uuid"] as? String, "phone-1")
    }

    func testThePhoneIdIsMadeOnceAndNotReplacedAfterAKeychainError() {
        var stored: Data?
        var error: OSStatus?
        var phone = PhoneId()
        phone.copy = { _, found in
            if let error = error { return error }
            guard let data = stored else { return errSecItemNotFound }
            found?.pointee = data as CFData
            return errSecSuccess
        }
        phone.add = { attributes, _ in
            if let error = error { return error }
            let values = attributes as NSDictionary
            XCTAssertEqual(values[kSecAttrAccessible as String] as? String,
                           kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            stored = values[kSecValueData as String] as? Data
            return errSecSuccess
        }
        let id = phone.read()
        XCTAssertNotNil(id)
        XCTAssertEqual(phone.read(), id)
        error = errSecInteractionNotAllowed
        XCTAssertNil(phone.read())
        error = nil
        XCTAssertEqual(phone.read(), id)
    }

    func testEnrolsWithTheSpecPayload() async throws {
        let service = FakeAppAttestService()
        let server = FakeEnrolmentServer()
        let result = await enrolment(service, server).run()
        guard case .success(let record) = result else { return XCTFail("\(result)") }

        XCTAssertEqual(server.calls.map { $0.path }, ["/device/attest/challenge", "/device/attest/enrol"])
        XCTAssertEqual(server.calls[0].body as? [String: String], ["platform": "ios"])

        let body = server.enrolBodies[0]
        XCTAssertEqual(Set(body.keys), ["platform", "challenge", "key_id", "public_key", "app_attest", "app_attest_key_id", "app_id", "sdk_version"])
        XCTAssertEqual(body["platform"] as? String, "ios")
        XCTAssertEqual(body["challenge"] as? String, "challenge-one")
        XCTAssertEqual(body["app_id"] as? String, "TEAM123456.com.example.app")
        XCTAssertEqual(body["sdk_version"] as? String, "9.9.9")

        let appleKeyId = try XCTUnwrap(body["app_attest_key_id"] as? String)
        let publicKey = try XCTUnwrap(service.keys[appleKeyId]).publicKey
        // public_key: standard base64 of the DER SubjectPublicKeyInfo; key_id: its thumbprint.
        XCTAssertEqual(body["public_key"] as? String, publicKey.derRepresentation.base64EncodedString())
        XCTAssertEqual(body["key_id"] as? String, SpEncoding.base64Url(Data(SHA256.hash(data: publicKey.derRepresentation))))
        XCTAssertEqual(body["app_attest"] as? String, TestAttestation.object(publicKey: publicKey).base64EncodedString())
        // The App Attest client data hash is SHA-256 over the UTF-8 text of the challenge.
        XCTAssertEqual(service.attestClientDataHashes, [Data(SHA256.hash(data: Data("challenge-one".utf8)))])

        XCTAssertEqual(record, DeviceKeyRecord(origin: "https://bank.example", appAttestKeyId: appleKeyId, keyId: body["key_id"] as! String))
    }

    func testEnrolmentCarriesWhatTheJailbreakCheckFound() async throws {
        let server = FakeEnrolmentServer()
        var enrolment = enrolment(FakeAppAttestService(), server)
        enrolment.jailbreakSignals = ["files"]
        guard case .success = await enrolment.run() else { return XCTFail("the report does not block") }
        XCTAssertEqual(server.enrolBodies[0]["jailbreak_signals"] as? [String], ["files"])
    }

    func testUnsupportedDeviceMakesNoCalls() async {
        let service = FakeAppAttestService()
        service.isSupported = false
        let server = FakeEnrolmentServer()
        let result = await enrolment(service, server).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_APP_ATTEST_UNSUPPORTED")))
        XCTAssertTrue(server.calls.isEmpty)
    }

    func testFinalAttestCodesAreReportedWithoutRetry() async {
        for code in ["ATTEST_APP_NOT_REGISTERED", "ATTEST_INTEGRITY_FAILED", "ATTEST_KEY_NOT_HARDWARE", "ATTEST_KEY_REVOKED"] {
            let server = FakeEnrolmentServer()
            server.enrolAnswers = [["code": code, "message": "refused"]]
            let result = await enrolment(FakeAppAttestService(), server).run()
            XCTAssertEqual(result, .failure(.init(code: code)))
            XCTAssertEqual(server.enrolBodies.count, 1, code)
        }
    }

    func testChallengeInvalidRetriesOnceWithNewChallengeAndKey() async {
        let service = FakeAppAttestService()
        let server = FakeEnrolmentServer()
        server.enrolAnswers = [["code": "ATTEST_CHALLENGE_INVALID"]]
        let result = await enrolment(service, server).run()
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(server.enrolBodies.map { $0["challenge"] as? String }, ["challenge-one", "challenge-two"])
        XCTAssertNotEqual(server.enrolBodies[0]["app_attest_key_id"] as? String, server.enrolBodies[1]["app_attest_key_id"] as? String)
        XCTAssertEqual(service.keys.count, 2)
    }

    func testChallengeInvalidTwiceGivesUp() async {
        let server = FakeEnrolmentServer()
        server.enrolAnswers = [["code": "ATTEST_CHALLENGE_INVALID"], ["code": "ATTEST_CHALLENGE_INVALID"]]
        let result = await enrolment(FakeAppAttestService(), server).run()
        XCTAssertEqual(result, .failure(.init(code: "ATTEST_CHALLENGE_INVALID")))
        XCTAssertEqual(server.enrolBodies.count, 2)
    }

    func testLocalFailures() async {
        var server = FakeEnrolmentServer()
        server.challengeAnswer = ["message": "rate limited"]
        var result = await enrolment(FakeAppAttestService(), server).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_CHALLENGE_UNAVAILABLE")))

        var service = FakeAppAttestService()
        service.generateKeyError = .other
        result = await enrolment(service, FakeEnrolmentServer()).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_KEY_GENERATION_FAILED")))

        service = FakeAppAttestService()
        service.attestError = .serverUnavailable
        result = await enrolment(service, FakeEnrolmentServer()).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_ATTEST_SERVICE_UNAVAILABLE")))

        service = FakeAppAttestService()
        service.attestError = .invalidKey
        result = await enrolment(service, FakeEnrolmentServer()).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_ATTESTATION_FAILED")))

        // An attestation for a different key than the one generated is not sent.
        service = FakeAppAttestService()
        service.attestationOverride = TestAttestation.object(publicKey: P256.Signing.PrivateKey().publicKey)
        server = FakeEnrolmentServer()
        result = await enrolment(service, server).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_ATTESTATION_FAILED")))
        XCTAssertTrue(server.enrolBodies.isEmpty)

        server = FakeEnrolmentServer()
        server.enrolThrows = true
        result = await enrolment(FakeAppAttestService(), server).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_ENROL_FAILED")))

        server = FakeEnrolmentServer()
        server.enrolKeyIdOverride = "someone-elses-key"
        result = await enrolment(FakeAppAttestService(), server).run()
        XCTAssertEqual(result, .failure(.init(code: "DEVICE_KEY_ID_MISMATCH")))
    }
}
