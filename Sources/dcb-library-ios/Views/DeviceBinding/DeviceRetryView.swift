//
//  DeviceRetryView.swift
//  dcb-library-ios
//
//  Shown when a check the journey depends on could not be completed (for example the
//  network failed). The customer can try again or leave.
//

import SwiftUI

@available(iOS 13.0, *)
struct DeviceRetryView: View {
    var title: String
    var message: String
    var onRetry: () -> Void
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .padding(.top, 44)

            Text(message)
                .font(.system(size: 14))
                .padding(.top, 2)

            Button(action: onRetry) {
                Text("Try again").font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color(hex: 0x037EAB))
                    .cornerRadius(8)
            }
            .padding(.top, 24)

            Button(action: onCancel) {
                Text("Cancel").font(.footnote)
                    .foregroundColor(Color(hex: 0x037EAB))
                    .frame(maxWidth: .infinity)
                    .padding()
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(hex: 0xF5F5F5))
    }
}
