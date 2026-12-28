//
//  File.swift
//
//
//  Created by Rohit on 26/06/26.
//

import Foundation

@available(iOS 13.0, *)
public class PartnerLibrarySingleton {
    public static let shared = PartnerLibrarySingleton()
    
    private var library: PartnerLibrary?
    
    /// - Parameter requestSigningEnabled: turns on device binding and request signing
    ///   (a hardware-backed device key, attested through App Attest, that signs the SDK's
    ///   calls). Off by default. When on, every failure is soft: the SDK carries on
    ///   unsigned and behaves as it does with the option off.
    /// - Parameter certificatePins: base64 SHA-256 hashes of the public keys
    ///   (SubjectPublicKeyInfo) the configured host may present. Give at least two: the
    ///   issuing authority's key and a backup.
    /// - Parameter certificatePinningMode: `.off` (default), `.reportOnly` or
    ///   `.enforce`. With no valid pin it is treated as `.off`.
    public func initialize(withHostName hostName: String, deviceBindingEnabled: Bool = true, whitelistedUrls: Array<String>, navigationBarDisabled: Bool = true,
                           requestSigningEnabled: Bool = false,
                           certificatePins: [String] = [],
                           certificatePinningMode: CertificatePinningMode = .off
                        //   , deeplinkScreenMap: [String: String] = [:]
    ) {
        guard library == nil else {
            sdkLog("Error: Library is already initialized. Call reset() to reinitialize.")
            return
        }
        library = PartnerLibrary(hostName: hostName, deviceBindingEnabled: deviceBindingEnabled, whitelistedUrls: whitelistedUrls, navigationBarDisabled: navigationBarDisabled, requestSigningEnabled: requestSigningEnabled,
                                 certificatePins: certificatePins, certificatePinningMode: certificatePinningMode
                             //    ,deeplinkScreenMap:deeplinkScreenMap
        )
    }
    
    public var instance: PartnerLibrary {
        guard let library = library else {
            fatalError("PartnerLibrarySingleton is not initialized. Call initialize(withHostName:) first.")
        }
        return library
    }
    
    public func reset() {
        library = nil
    }
}
