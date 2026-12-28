//
//  CertificatePinning.swift
//  dcb-library-ios
//
//  Optional certificate pinning for connections to the configured host, native calls
//  and the WebView alike. A pin is the base64 SHA-256 of a certificate's public key
//  (its SubjectPublicKeyInfo); the connection passes when any certificate in the
//  server's chain carries a pinned key. Pin the issuing authority's key and keep a
//  backup pin, so a normal certificate renewal does not lock customers out.
//
//  The system's own certificate checks always run first. Pinning only adds to them.
//

import Foundation
import Security

/// What the library does when the configured host presents no pinned key.
public enum CertificatePinningMode: Equatable {
    /// No pinning. The default.
    case off
    /// The connection goes ahead; the mismatch is reported through
    /// `onCertificatePinMismatch`.
    case reportOnly
    /// The connection is refused, and the mismatch is reported.
    case enforce
}

final class CertificatePinning {
    static let shared = CertificatePinning()

    enum Verdict: Equatable {
        /// Pinning is off, there are no pins, or this is not the configured host.
        case notPinned
        case match
        case mismatch
    }

    private let lock = NSLock()
    private var mode = CertificatePinningMode.off
    private var pins = Set<String>()
    private var host: String?
    private var mismatchHandler: ((String) -> Void)?

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// With no usable pin the mode is treated as `off`, so a configuration mistake can
    /// never refuse every connection.
    func configure(mode: CertificatePinningMode, pins: [String], hostName: String) {
        let cleaned = Set(pins.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter(CertificatePinning.isValidPin))
        let host = URL(string: hostName)?.host?.lowercased()
        locked {
            self.pins = cleaned
            self.host = host
            self.mode = cleaned.isEmpty || host == nil ? .off : mode
        }
    }

    func setMismatchHandler(_ handler: ((String) -> Void)?) {
        locked { mismatchHandler = handler }
    }

    var activeMode: CertificatePinningMode { locked { mode } }

    /// A pin is the base64 of 32 bytes.
    static func isValidPin(_ pin: String) -> Bool {
        Data(base64Encoded: pin)?.count == 32
    }

    // MARK: - Public key to SubjectPublicKeyInfo

    private static func derLength(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        var bytes = [UInt8]()
        var rest = count
        while rest > 0 { bytes.insert(UInt8(rest & 0xff), at: 0); rest >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    private static let rsaAlgorithm: [UInt8] = [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]
    private static let ecPublicKey: [UInt8] = [0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]
    private static let curveP256: [UInt8] = [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]
    private static let curveP384: [UInt8] = [0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22]
    private static let curveP521: [UInt8] = [0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x23]

    /// The DER SubjectPublicKeyInfo for a key given as the system exports it (PKCS#1
    /// for RSA, the uncompressed point for elliptic-curve keys). nil for a key type
    /// or size this file does not know.
    static func spkiDer(keyData: Data, isRSA: Bool, keySizeInBits: Int) -> Data? {
        let algorithm: [UInt8]
        if isRSA {
            algorithm = rsaAlgorithm
        } else {
            let curve: [UInt8]
            switch keySizeInBits {
            case 256: curve = curveP256
            case 384: curve = curveP384
            case 521: curve = curveP521
            default: return nil
            }
            let body = ecPublicKey + curve
            algorithm = [0x30] + derLength(body.count) + body
        }
        let bitString = [0x03] + derLength(keyData.count + 1) + [0x00] + [UInt8](keyData)
        let body = algorithm + bitString
        return Data([0x30] + derLength(body.count) + body)
    }

    static func pin(forSpkiDer spki: Data) -> String {
        SpEncoding.sha256(spki).base64EncodedString()
    }

    static func pin(for key: SecKey) -> String? {
        guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
              let type = attributes[kSecAttrKeyType] as? String,
              let size = attributes[kSecAttrKeySizeInBits] as? Int,
              let data = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        let isRSA = type == (kSecAttrKeyTypeRSA as String)
        guard isRSA || type == (kSecAttrKeyTypeECSECPrimeRandom as String),
              let spki = spkiDer(keyData: data, isRSA: isRSA, keySizeInBits: size) else { return nil }
        return pin(forSpkiDer: spki)
    }

    // MARK: - Decision

    /// The decision for a chain whose keys hash to `chainPins`. Pure, for tests.
    static func verdict(chainPins: [String], pins: Set<String>, mode: CertificatePinningMode,
                        host: String, pinnedHost: String?) -> Verdict {
        guard mode != .off, !pins.isEmpty, let pinnedHost = pinnedHost, host.lowercased() == pinnedHost else { return .notPinned }
        return chainPins.contains(where: pins.contains) ? .match : .mismatch
    }

    private static func chainPins(of trust: SecTrust) -> [String] {
        var certificates = [SecCertificate]()
        if #available(iOS 15.0, *) {
            certificates = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        } else {
            for index in 0..<SecTrustGetCertificateCount(trust) {
                if let certificate = SecTrustGetCertificateAtIndex(trust, index) { certificates.append(certificate) }
            }
        }
        return certificates.compactMap { SecCertificateCopyKey($0).flatMap(pin(for:)) }
    }

    /// What to do with a server-trust challenge. Returns nil when the system's default
    /// handling should decide (not the pinned host, pinning off, or report-only).
    /// Otherwise the connection is accepted with the given credential or cancelled.
    func disposition(for challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?)? {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return nil }
        let host = challenge.protectionSpace.host
        let (mode, pins, pinnedHost) = locked { (self.mode, self.pins, self.host) }
        guard mode != .off, host.lowercased() == pinnedHost else { return nil }
        // The system's checks first: an untrusted chain is refused whatever it pins.
        guard SecTrustEvaluateWithError(trust, nil) else {
            return mode == .enforce ? (.cancelAuthenticationChallenge, nil) : nil
        }
        let verdict = CertificatePinning.verdict(chainPins: CertificatePinning.chainPins(of: trust), pins: pins,
                                                 mode: mode, host: host, pinnedHost: pinnedHost)
        switch verdict {
        case .notPinned:
            return nil
        case .match:
            return mode == .enforce ? (.useCredential, URLCredential(trust: trust)) : nil
        case .mismatch:
            sdkLog("Certificate pin mismatch for \(host)")
            if let handler = locked({ mismatchHandler }) {
                DispatchQueue.main.async { handler(host) }
            }
            return mode == .enforce ? (.cancelAuthenticationChallenge, nil) : nil
        }
    }
}

/// The session every native call of the SDK goes through, so pinning covers them all.
final class PinnedSession: NSObject, URLSessionDelegate {
    static let shared = PinnedSession()

    private(set) lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let (disposition, credential) = CertificatePinning.shared.disposition(for: challenge) {
            completionHandler(disposition, credential)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
