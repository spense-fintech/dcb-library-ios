//
//  File.swift
//  
//
//  Created by Rohit on 26/06/26.
//

import SwiftUI
import Combine

@available(iOS 13.0, *)
class DeviceBindingViewModel: ObservableObject {
    @Published var currentScreen: DeviceBindingWaitingView.Screen = .waiting
    @Published var isShowingMessageCompose = false
    @Published var deviceAuthCode = ""
    @Published var deviceId = 0
    /// Where the binding SMS goes and the word it starts with. The server's answer
    /// replaces these when it carries `sms_recipient` and `sms_keyword`.
    var smsRecipient = DeviceBindingViewModel.defaultSmsRecipient
    var smsKeyword = DeviceBindingViewModel.defaultSmsKeyword
    static let defaultSmsRecipient = "9220592205"
    static let defaultSmsKeyword = "CGFWT"

    /// Takes the SMS target from the server's answer when it is well formed: a
    /// recipient of digits (an optional leading +) and a keyword of letters and digits.
    static func smsTarget(from response: [String: Any]) -> (recipient: String, keyword: String) {
        var recipient = defaultSmsRecipient
        var keyword = defaultSmsKeyword
        if let value = response["sms_recipient"] as? String {
            let digits = value.hasPrefix("+") ? String(value.dropFirst()) : value
            if (5...15).contains(digits.count), digits.allSatisfy({ $0.isASCII && $0.isNumber }) { recipient = value }
        }
        if let value = response["sms_keyword"] as? String,
           (1...20).contains(value.count), value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            keyword = value
        }
        return (recipient, keyword)
    }
    @Published var isLoading = false
    
    var timer: Timer? = nil
    var pollingCounter = 0
    var deviceBindingId = UUID().uuidString
    var bank: String
    var partner: String
    var onSuccess: () -> Void
    var onCancel: () -> Void
    /// The partner has the MPIN switched on: binding ends by setting one.
    let usesMPIN: Bool
    
    private var deviceAuthCodeCancellable: AnyCancellable?
    
    init(bank: String, partner: String, usesMPIN: Bool, onSuccess: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.bank = bank
        self.partner = partner
        self.usesMPIN = usesMPIN
        self.onSuccess = onSuccess
        self.onCancel = onCancel

        deviceAuthCodeCancellable = $deviceAuthCode
            .sink { [weak self] newValue in
                if !newValue.isEmpty {
                    self?.isShowingMessageCompose = true
                }
            }
    }
    
    func startPolling() {
        isLoading = true
        pollingCounter = 0
        timer?.invalidate() // Invalidate any existing timer
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.pollingCounter < 6 {
                self.pollingCounter += 1
                Task {
                    await self.checkDeviceBindingStatus()
                }
            } else {
                self.timer?.invalidate()
                Task {
                    await self.handleFailure()
                }
            }
        }
    }
    
    func checkDeviceBindingStatus() async {
        do {
            let response = try await NetworkManager.shared.makeRequest(url: URL(string: (ServiceNames.DEVICE_BIND.dynamicParams(with: ["partner": partner])))!, method: "GET")
            if response["status"] as? String == "SUCCESS" {
                timer?.invalidate()
                isLoading = false
                SharedPreferenceManager.shared.setValue(deviceBindingId, forKey: "device_binding_id")
                SharedPreferenceManager.shared.setValue("\(deviceId)", forKey: "device_id")
                DispatchQueue.main.async {
                    self.currentScreen = self.usesMPIN ? .mpinsetup : .deviceauth // Set an MPIN, or the phone's own check
                }
            } else if response["status"] as? String == "FAILURE" {
                timer?.invalidate()
                await handleFailure()
            }
        } catch {
            sdkLog("\(error)")
            await handleFailure()
        }
    }
    
    func handleFailure() async {
        await failDeviceBinding()
        DispatchQueue.main.async {
            self.currentScreen = .failure
        }
    }
    
    func failDeviceBinding() async {
        do {
            let parameters = ["device_binding_id": deviceBindingId] as [String : Any]
            let response = try await NetworkManager.shared.makeRequest(url: URL(string: ServiceNames.DEVICE_BIND.dynamicParams(with: ["partner": partner]))!, method: "DELETE", jsonPayload: parameters)
            isLoading = false
        } catch {
            sdkLog("\(error)")
            isLoading = false
        }
    }
}
