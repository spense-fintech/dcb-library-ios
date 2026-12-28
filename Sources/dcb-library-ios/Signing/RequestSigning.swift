//
//  RequestSigning.swift
//  dcb-library-ios
//
//  The request-signing wire format (spec sections 3.3 and 9). No UIKit, no network,
//  no device APIs: everything here is covered by unit tests.
//

import Foundation

/// Something that can sign with the device key. On a phone this is an App Attest key;
/// tests use a software key.
protocol DeviceSigner {
    /// Thumbprint of the public key (spec 9.1): the value of `x-sp-key`.
    var keyId: String { get }

    /// Signs `clientDataHash`, the SHA-256 of the signed text. On iOS the result is the
    /// whole App Attest assertion object (spec 9.2).
    func sign(clientDataHash: Data) async throws -> Data
}

/// "Now" in Unix seconds, corrected by what the server last told us.
protocol SigningClock: AnyObject {
    func nowSeconds() -> Int64

    /// Called when the server answers `SIG_CLOCK_SKEW` with its own time.
    func onServerTime(_ serverTimeSeconds: Int64)
}

/// Wall clock plus an in-memory offset learnt from `SIG_CLOCK_SKEW` answers. One
/// instance is shared by the native HTTP client and the WebView channel.
final class OffsetClock: SigningClock {
    private let wallClockMillis: () -> Int64
    private let lock = NSLock()
    private var offsetMillis: Int64 = 0

    init(wallClockMillis: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.wallClockMillis = wallClockMillis
    }

    func nowSeconds() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return (wallClockMillis() + offsetMillis) / 1000
    }

    func onServerTime(_ serverTimeSeconds: Int64) {
        lock.lock(); defer { lock.unlock() }
        offsetMillis = serverTimeSeconds * 1000 - wallClockMillis()
    }
}

enum RequestSigning {
    static let version = "v1"
    static let headerKey = "x-sp-key"
    static let headerTs = "x-sp-ts"
    static let headerNonce = "x-sp-nonce"
    static let headerSig = "x-sp-sig"

    static let codeClockSkew = "SIG_CLOCK_SKEW"

    private static let allowedMethods: Set<String> = ["GET", "POST", "PUT", "PATCH", "DELETE"]

    /// Line 6 of the signed text: SHA-256 of the body bytes exactly as sent, lowercase
    /// hex. No body means the hash of zero bytes.
    static func bodySha256Hex(_ body: Data?) -> String {
        SpEncoding.hex(SpEncoding.sha256(body ?? Data()))
    }

    /// Thumbprint (spec 9.1): base64url of SHA-256 over the DER SubjectPublicKeyInfo.
    static func thumbprint(spkiDer: Data) -> String {
        SpEncoding.base64Url(SpEncoding.sha256(spkiDer))
    }

    /// 16 random bytes, base64url.
    static func newNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return SpEncoding.base64Url(Data(bytes))
    }

    /// The six lines joined with a single `\n`, no trailing newline (spec 9.2).
    /// - Parameter pathWithQuery: URL path plus `?query` exactly as sent; no scheme or host.
    static func signedText(method: String, pathWithQuery: String, timestamp: String, nonce: String, bodySha256Hex: String) -> String {
        [version, method, pathWithQuery, timestamp, nonce, bodySha256Hex].joined(separator: "\n")
    }

    /// Line 3 for a URL: the percent-encoded path, plus `?` and the percent-encoded query
    /// when the URL has one. Encoding is left exactly as it is in the URL.
    static func pathWithQuery(of url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery {
            return path + "?" + query
        }
        return path
    }

    /// True for the methods the WebView channel may ask to sign (spec 9.5).
    static func isAllowedMethod(_ method: String) -> Bool {
        allowedMethods.contains(method)
    }

    /// True when `path` can stand on line 3: it begins with `/` and has no whitespace or
    /// control characters, so a caller cannot add lines to the signed text.
    static func isValidPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.unicodeScalars.allSatisfy { scalar in
            scalar.value > 0x20 && scalar.value != 0x7f
                && !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    /// True for exactly 64 hex characters.
    static func isValidBodyHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { c in
            (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46)
        }
    }

    /// `server_time` from a `SIG_CLOCK_SKEW` error body (spec 9.4), or nil for any other
    /// body. The body is read as plain JSON; the time may be a number or a numeric string.
    /// The server no longer accepts this device key. The SDK forgets the key, so the
    /// next `open` or `prepareDevice` enrols a new one.
    static let codeKeyRevoked = "SIG_KEY_REVOKED"

    /// True for a plain JSON error body whose `code` is `SIG_KEY_REVOKED`.
    static func isKeyRevoked(in body: Data) -> Bool {
        guard body.count <= 64 * 1024,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return json["code"] as? String == codeKeyRevoked
    }

    static func clockSkewServerTime(in body: Data) -> Int64? {
        guard body.count <= 64 * 1024,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              json["code"] as? String == codeClockSkew else { return nil }
        let time: Int64?
        if let text = json["server_time"] as? String {
            time = Int64(text)
        } else if let number = json["server_time"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            time = number.int64Value
        } else {
            time = nil
        }
        guard let time = time, time > 0 else { return nil }
        return time
    }

    /// Builds the signed text, signs it, and returns the four headers. Throws whatever
    /// the signer throws; callers treat that as "send unsigned".
    static func signHeaders(
        signer: DeviceSigner,
        method: String,
        pathWithQuery: String,
        bodySha256Hex: String,
        timestampSeconds: Int64,
        nonce: String = newNonce()
    ) async throws -> [String: String] {
        let ts = String(timestampSeconds)
        let text = signedText(method: method, pathWithQuery: pathWithQuery, timestamp: ts, nonce: nonce, bodySha256Hex: bodySha256Hex)
        let signature = try await signer.sign(clientDataHash: SpEncoding.sha256(Data(text.utf8)))
        return [
            headerKey: signer.keyId,
            headerTs: ts,
            headerNonce: nonce,
            headerSig: SpEncoding.base64Url(signature),
        ]
    }
}
