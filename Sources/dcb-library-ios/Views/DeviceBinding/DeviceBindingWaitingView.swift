//
//  SwiftUIView.swift
//
//
//  Created by Rohit on 26/06/26.
//

import SwiftUI

@available(iOS 13.0, *)
struct DeviceBindingWaitingView: View {
    
    @ObservedObject var viewModel: DeviceBindingViewModel
    
    var body: some View {
        ZStack {
            switch viewModel.currentScreen {
            case .waiting:
                WaitingView(viewModel: viewModel)
            case .failure:
                FailureView(currentScreen: $viewModel.currentScreen)
            case .deviceauth:
                DeviceOwnerCheckView(partner: viewModel.partner, onSuccess: viewModel.onSuccess, onCancel: { _ in viewModel.onCancel() })
            case .mpinsetup:
                // "Change Mpin" is not offered while an MPIN is being set.
                MPINSetupViewWrapper(isMPINSet: false, partner: viewModel.partner, onSuccess: viewModel.onSuccess, onReset: viewModel.onCancel, onCancel: { _ in viewModel.onCancel() })
            }
            
            if viewModel.isLoading {
                LoaderView()
            }
        }
        .sheet(isPresented: $viewModel.isShowingMessageCompose, onDismiss: viewModel.startPolling) {
            MessageComposeView(recipients: [viewModel.smsRecipient], body: "\(viewModel.smsKeyword) \(viewModel.deviceAuthCode)")
        }
        .loader(isLoading: $viewModel.isLoading)
    }
    
    enum Screen {
        case waiting, failure, deviceauth, mpinsetup
    }
}



//@available(iOS 16.0, *)
//#Preview {
//    DeviceBindingWaitingView(viewModel: <#DeviceBindingViewModel#>, bank: "spense", partner: "spense", onSuccess: {
//        print("Success DeviceBindingWaitingView")
//    }, onReset: {
//        print("Reset DeviceBindingWaitingView")
//    })
//}
