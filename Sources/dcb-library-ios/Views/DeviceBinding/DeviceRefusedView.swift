//
//  DeviceRefusedView.swift
//  dcb-library-ios
//
//  Shown in place of the bank journey when the server refused to enrol this phone or
//  app for good (spec section 4).
//

import SwiftUI

@available(iOS 13.0, *)
struct DeviceRefusedView: View {
    var message: String
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading) {
            Text("Banking is not available")
                .font(.system(size: 20, weight: .semibold))
                .padding(.top, 44)

            Text(message)
                .font(.system(size: 14))
                .padding(.top, 2)

            Button(action: onClose) {
                Text("Close").font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color(hex: 0x037EAB))
                    .cornerRadius(8)
            }
            .padding(.top, 24)

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0xF5F5F5))
    }
}
