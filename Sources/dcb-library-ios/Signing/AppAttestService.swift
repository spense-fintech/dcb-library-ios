//
//  AppAttestService.swift
//  dcb-library-ios
//
//  The device key (spec section 2): a P-256 key Apple creates in the Secure Enclave
//  through App Attest. The SDK never sees the private key.
//

import Foundation
import DeviceCheck

/// Why an App Attest call failed, reduced to what the SDK acts on.
enum AppAttestFailure: Error, Equatable {
    /// The key is gone or unusable (reinstall, restore to another phone). Enrol again.
    case invalidKey
    /// Apple's attestation service could not be reached. Try again later.
    case serverUnavailable
    /// App Attest is not available here (simulator, old iOS, missing capability).
    case unsupported
    case other
}

/// The App Attest calls the SDK uses. Tests supply a fake.
protocol AppAttestService {
    var isSupported: Bool { get }
    /// Creates a key and returns Apple's key identifier (base64).
    func generateKey() async throws -> String
    func attestKey(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data
}

/// Used where App Attest does not exist (below iOS 14).
struct UnsupportedAppAttestService: AppAttestService {
    var isSupported: Bool { false }
    func generateKey() async throws -> String { throw AppAttestFailure.unsupported }
    func attestKey(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data { throw AppAttestFailure.unsupported }
    func generateAssertion(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data { throw AppAttestFailure.unsupported }
}

@available(iOS 14.0, *)
struct SystemAppAttestService: AppAttestService {
    private var service: DCAppAttestService { DCAppAttestService.shared }

    var isSupported: Bool { service.isSupported }

    func generateKey() async throws -> String {
        do { return try await service.generateKey() } catch { throw SystemAppAttestService.failure(error) }
    }

    func attestKey(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data {
        do {
            return try await service.attestKey(appAttestKeyId, clientDataHash: clientDataHash)
        } catch { throw SystemAppAttestService.failure(error) }
    }

    func generateAssertion(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data {
        do {
            return try await service.generateAssertion(appAttestKeyId, clientDataHash: clientDataHash)
        } catch { throw SystemAppAttestService.failure(error) }
    }

    private static func failure(_ error: Error) -> AppAttestFailure {
        guard let error = error as? DCError else { return .other }
        switch error.code {
        case .invalidKey: return .invalidKey
        case .serverUnavailable: return .serverUnavailable
        case .featureUnsupported: return .unsupported
        default: return .other
        }
    }
}

enum AppAttest {
    /// The system service, or a stand-in that reports "unsupported" below iOS 14.
    static func systemService() -> AppAttestService {
        if #available(iOS 14.0, *) {
            return SystemAppAttestService()
        }
        return UnsupportedAppAttestService()
    }
}

/// Signs with an enrolled App Attest key: the signature is the assertion object.
struct AppAttestSigner: DeviceSigner {
    let keyId: String
    let appAttestKeyId: String
    let service: AppAttestService

    func sign(clientDataHash: Data) async throws -> Data {
        try await service.generateAssertion(appAttestKeyId, clientDataHash: clientDataHash)
    }
}
