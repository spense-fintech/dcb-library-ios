//
//  DeviceEnrolment.swift
//  dcb-library-ios
//
//  One enrolment run (spec 3.1 and 9.3): challenge -> new App Attest key -> attestation
//  bound to that challenge -> enrol.
//

import Foundation

struct DeviceEnrolment {
    /// Posts `body` to `path` (for example `/device/attest/challenge`, relative to the
    /// SDK's API base) and returns the decoded answer. The SDK passes its normal
    /// encrypted transport, so enrolment travels like every other native call.
    typealias Transport = (_ path: String, _ body: [String: Any]) async throws -> [String: Any]

    struct Failure: Error, Equatable {
        let code: String
    }

    static let challengePath = "/device/attest/challenge"
    static let enrolPath = "/device/attest/enrol"

    // Server reasons (spec 9.3).
    static let attestChallengeInvalid = "ATTEST_CHALLENGE_INVALID"
    static let attestAppNotRegistered = "ATTEST_APP_NOT_REGISTERED"
    static let attestIntegrityFailed = "ATTEST_INTEGRITY_FAILED"
    static let attestKeyNotHardware = "ATTEST_KEY_NOT_HARDWARE"
    static let attestKeyRevoked = "ATTEST_KEY_REVOKED"

    // Local reasons, reported the same way. Names match the Android SDK where the
    // situation is the same.
    static let errorDisabled = "DEVICE_SIGNING_DISABLED"
    static let errorUnsupported = "DEVICE_APP_ATTEST_UNSUPPORTED"
    static let errorChallengeUnavailable = "DEVICE_CHALLENGE_UNAVAILABLE"
    static let errorKeyGeneration = "DEVICE_KEY_GENERATION_FAILED"
    static let errorAttestServiceUnavailable = "DEVICE_ATTEST_SERVICE_UNAVAILABLE"
    static let errorAttestationFailed = "DEVICE_ATTESTATION_FAILED"
    static let errorEnrolFailed = "DEVICE_ENROL_FAILED"
    static let errorKeyIdMismatch = "DEVICE_KEY_ID_MISMATCH"

    private static let platform = "ios"
    private static let maxAttempts = 2

    let service: AppAttestService
    let transport: Transport
    let origin: String
    let appId: String
    let sdkVersion: String
    /// Waits before each further try when Apple's attestation service cannot be
    /// reached, in nanoseconds. The same key and challenge are used again.
    var attestRetryDelays: [UInt64] = [1_000_000_000, 3_000_000_000]
    var sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    var jailbreakSignals: [String]? = JailbreakCheck.report
    /// Lets the bank keep a phone it has blocked from enrolling with a new key.
    var phoneId: String? = PhoneId().read()

    /// Returns the enrolled key, or the reason there is none. Never throws.
    func run() async -> Result<DeviceKeyRecord, Failure> {
        guard service.isSupported else { return .failure(Failure(code: DeviceEnrolment.errorUnsupported)) }
        var last = Failure(code: DeviceEnrolment.errorEnrolFailed)
        for _ in 0..<DeviceEnrolment.maxAttempts {
            switch await attempt() {
            case .success(let record):
                return .success(record)
            case .failure(let failure):
                last = failure
                // The challenge expired or was already used: one more try with a new
                // challenge and a new key (a key can be attested only once). Every
                // other reason would give the same answer again.
                if failure.code != DeviceEnrolment.attestChallengeInvalid { return .failure(failure) }
            }
        }
        return .failure(last)
    }

    private func attempt() async -> Result<DeviceKeyRecord, Failure> {
        func fail(_ code: String) -> Result<DeviceKeyRecord, Failure> { .failure(Failure(code: code)) }

        let challengeAnswer = try? await transport(DeviceEnrolment.challengePath, ["platform": DeviceEnrolment.platform])
        guard let challenge = challengeAnswer?["challenge"] as? String, !challenge.isEmpty else {
            return fail(DeviceEnrolment.code(in: challengeAnswer) ?? DeviceEnrolment.errorChallengeUnavailable)
        }

        let appAttestKeyId: String
        do {
            appAttestKeyId = try await service.generateKey()
        } catch {
            return fail(error as? AppAttestFailure == .unsupported ? DeviceEnrolment.errorUnsupported : DeviceEnrolment.errorKeyGeneration)
        }

        // Spec 9.3: the client data hash is SHA-256 over the UTF-8 text of the challenge.
        // Apple asks that a try which could not reach its service is repeated with the
        // same key, not a new one.
        let clientDataHash = SpEncoding.sha256(Data(challenge.utf8))
        var attested: Data?
        var triesLeft = attestRetryDelays
        while attested == nil {
            do {
                attested = try await service.attestKey(appAttestKeyId, clientDataHash: clientDataHash)
            } catch {
                guard error as? AppAttestFailure == .serverUnavailable else {
                    return fail(DeviceEnrolment.errorAttestationFailed)
                }
                guard !triesLeft.isEmpty else {
                    return fail(DeviceEnrolment.errorAttestServiceUnavailable)
                }
                await sleep(triesLeft.removeFirst())
            }
        }
        guard let attestationObject = attested else { return fail(DeviceEnrolment.errorAttestationFailed) }

        // The thumbprint is taken over the public key, which only the attestation holds.
        guard let attestation = try? AppAttestAttestation(attestationObject: attestationObject),
              attestation.matches(appAttestKeyId: appAttestKeyId) else {
            return fail(DeviceEnrolment.errorAttestationFailed)
        }
        let keyId = attestation.keyId

        var body: [String: Any] = [
            "platform": DeviceEnrolment.platform,
            "challenge": challenge,
            "key_id": keyId,
            "public_key": attestation.spkiDer.base64EncodedString(),
            "app_attest": attestationObject.base64EncodedString(),
            "app_attest_key_id": appAttestKeyId,
            "app_id": appId,
            "sdk_version": sdkVersion,
        ]
        body[JailbreakCheck.field] = jailbreakSignals
        body["device_uuid"] = phoneId
        guard let answer = try? await transport(DeviceEnrolment.enrolPath, body) else {
            return fail(DeviceEnrolment.errorEnrolFailed)
        }
        guard answer["status"] as? String == "enrolled" else {
            return fail(DeviceEnrolment.code(in: answer) ?? DeviceEnrolment.errorEnrolFailed)
        }
        guard answer["key_id"] as? String == keyId else {
            return fail(DeviceEnrolment.errorKeyIdMismatch)
        }
        return .success(DeviceKeyRecord(origin: origin, appAttestKeyId: appAttestKeyId, keyId: keyId))
    }

    /// Text for the customer when enrolment was refused for good (spec section 4).
    /// nil for reasons that can pass on a later try, which need no message.
    static func customerMessage(for code: String) -> String? {
        switch code {
        case attestIntegrityFailed, attestKeyNotHardware:
            return "This phone or app did not pass the bank's security check, so banking is not available on it. Use a phone that has not been modified and the app from the App Store."
        case attestKeyRevoked:
            return "This phone can no longer be used for this service. Please contact your bank for help."
        case attestAppNotRegistered:
            return "Banking is not available in this version of the app. Please update the app and try again."
        default:
            return nil
        }
    }

    private static func code(in answer: [String: Any]?) -> String? {
        guard let code = answer?["code"] as? String, !code.isEmpty else { return nil }
        return code
    }
}
