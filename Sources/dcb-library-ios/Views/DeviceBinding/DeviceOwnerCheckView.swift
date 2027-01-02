//
//  DeviceOwnerCheckView.swift
//  dcb-library-ios
//
//  Last step of device binding. Asks the phone to check its owner (Face ID, Touch ID
//  or the phone passcode). Takes the place of the MPIN set-up screen.
//

import SwiftUI

@available(iOS 13.0, *)
struct DeviceOwnerCheckView: View {
    var partner: String
    var onSuccess: () -> Void
    /// Called with the reason of the last refused attempt, or nil if there was none.
    var onCancel: (_ lastStatus: String?) -> Void
    /// Set when the check was already refused before this screen opened: the screen
    /// then starts with that reason on show and waits for the customer.
    var initialStatus: String? = nil

    @State private var isWorking = false
    @State private var hasStarted = false
    @State private var message: String? = nil
    @State private var lastStatus: String? = nil

    var body: some View {
        VStack(alignment: .leading) {
            Text("Confirm it's you")
                .font(.system(size: 20, weight: .semibold))
                .padding(.top, 44)

            Text("Use Face ID, Touch ID or your phone passcode to finish securing this app.")
                .font(.system(size: 14))
                .padding(.top, 2)

            if message != nil {
                Text(message ?? "")
                    .font(.system(size: 14))
                    .foregroundColor(Color(hex: 0xB3261E))
                    .padding(.top, 16)
            }

            Button(action: runCheck) {
                Text("Continue").font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color(hex: 0x037EAB))
                    .cornerRadius(8)
            }
            .disabled(isWorking)
            .padding(.top, 24)

            Button(action: { onCancel(lastStatus) }) {
                Text("Cancel").font(.footnote)
                    .foregroundColor(Color(hex: 0x037EAB))
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .disabled(isWorking)

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0xF5F5F5))
        .onAppear {
            if !hasStarted {
                hasStarted = true
                if let status = initialStatus {
                    lastStatus = status
                    message = DeviceOwnerCheckView.text(for: status)
                } else {
                    runCheck()
                }
            }
        }
    }

    private func runCheck() {
        guard !isWorking else { return }
        isWorking = true
        message = nil
        Task {
            let outcome = await DeviceOwnerGate.unlock(partner: partner)
            DispatchQueue.main.async {
                isWorking = false
                switch outcome {
                case .proceed:
                    onSuccess()
                case .denied(let status):
                    lastStatus = status
                    message = DeviceOwnerCheckView.text(for: status)
                }
            }
        }
    }

    static func text(for status: String) -> String {
        switch status {
        case DeviceOwnerGate.statusAuthUnavailable:
            return "Set a passcode on this phone in Settings, then try again."
        case DeviceOwnerGate.statusSessionFailed:
            return "We could not verify this device. Please try again."
        default:
            return "We could not confirm it's you. Please try again."
        }
    }
}
