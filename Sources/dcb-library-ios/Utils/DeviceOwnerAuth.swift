//
//  DeviceOwnerAuth.swift
//  dcb-library-ios
//
//  The unlock step of device binding (spec 3.6): the phone itself checks its owner, by
//  Face ID, Touch ID or the phone passcode. The SDK sees, stores and sends no PIN here,
//  and the lock-out after wrong attempts is the phone's own. A partner can have the
//  older 4-digit MPIN instead; CBP switches that on (`PartnerLibrary.mpinSwitch`).
//

import Foundation
import LocalAuthentication

enum DeviceOwnerAuthResult: Equatable {
    case success
    /// The customer cancelled or did not pass the check.
    case failed
    /// The phone cannot run the check (no passcode set, or Face ID without the
    /// usage description the host app must declare).
    case unavailable
}

/// The part of `LAContext` this file uses. Tests supply a fake.
protocol DeviceOwnerContext {
    var canCheckDeviceOwner: Bool { get }
    var usesFaceID: Bool { get }
    func checkDeviceOwner(reason: String, completion: @escaping (Bool) -> Void)
}

extension LAContext: DeviceOwnerContext {
    var canCheckDeviceOwner: Bool {
        // Biometrics with the phone passcode as fallback.
        canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    var usesFaceID: Bool {
        // biometryType is set by canEvaluatePolicy.
        _ = canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        return biometryType == .faceID
    }

    func checkDeviceOwner(reason: String, completion: @escaping (Bool) -> Void) {
        evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            completion(success)
        }
    }
}

enum DeviceOwnerAuth {
    static var hostDeclaresFaceID: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription") != nil
    }

    static func authenticate(
        reason: String,
        context: DeviceOwnerContext = LAContext(),
        hostDeclaresFaceID: Bool = DeviceOwnerAuth.hostDeclaresFaceID
    ) async -> DeviceOwnerAuthResult {
        guard context.canCheckDeviceOwner else { return .unavailable }
        // iOS ends an app that uses Face ID without NSFaceIDUsageDescription.
        if context.usesFaceID && !hostDeclaresFaceID { return .unavailable }
        let passed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            context.checkDeviceOwner(reason: reason) { continuation.resume(returning: $0) }
        }
        return passed ? .success : .failed
    }
}

/// Whether the bank journey may open after the device-binding step.
enum DeviceBindingOutcome: Equatable {
    case proceed
    /// Do not open. `status` is handed to the partner app as `.redirect(status:)`.
    case denied(status: String)
}

@available(iOS 13.0, *)
enum DeviceOwnerGate {
    static let statusAuthFailed = "DEVICE_AUTH_FAILED"
    static let statusAuthUnavailable = "DEVICE_AUTH_UNAVAILABLE"
    static let statusSessionFailed = "DEVICE_SESSION_FAILED"
    static let statusBindingCancelled = "DEVICE_BINDING_CANCELLED"
    static let statusBindingCheckFailed = "DEVICE_BINDING_CHECK_FAILED"

    static let reason = "Confirm it's you to open your bank account"

    static func outcome(auth: DeviceOwnerAuthResult, openSession: () async -> Bool) async -> DeviceBindingOutcome {
        switch auth {
        case .success:
            return await openSession() ? .proceed : .denied(status: statusSessionFailed)
        case .failed:
            return .denied(status: statusAuthFailed)
        case .unavailable:
            return .denied(status: statusAuthUnavailable)
        }
    }

    /// Runs the phone's owner check and, once passed, opens the device session.
    static func unlock(partner: String) async -> DeviceBindingOutcome {
        await outcome(auth: await DeviceOwnerAuth.authenticate(reason: reason)) {
            await PartnerLibrary.openDeviceSession(partner: partner)
        }
    }
}
