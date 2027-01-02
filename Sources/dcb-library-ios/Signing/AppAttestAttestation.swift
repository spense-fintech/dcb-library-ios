//
//  AppAttestAttestation.swift
//  dcb-library-ios
//
//  Reads the public key out of an App Attest attestation object, so the SDK can compute
//  the thumbprint (spec 9.1) of a key whose public half Apple does not hand over
//  directly. Nothing here verifies the attestation: that is CBP's job.
//

import Foundation

/// A decoded CBOR item. Only what an attestation object needs: definite lengths, no floats.
indirect enum CBORValue: Equatable {
    case unsigned(UInt64)
    /// The value is `-1 - n`.
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBORValue])
    case map([CBORPair])
    case simple(UInt8)

    struct CBORPair: Equatable {
        let key: CBORValue
        let value: CBORValue
    }

    func value(forText key: String) -> CBORValue? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.key == .text(key) }?.value
    }

    /// Looks up an integer key, positive or negative (COSE labels).
    func value(forInt key: Int) -> CBORValue? {
        guard case .map(let pairs) = self else { return nil }
        let wanted: CBORValue = key >= 0 ? .unsigned(UInt64(key)) : .negative(UInt64(-1 - key))
        return pairs.first { $0.key == wanted }?.value
    }

    var bytesValue: Data? {
        if case .bytes(let data) = self { return data }
        return nil
    }
}

enum CBORError: Error {
    case truncated
    case unsupported
    case tooDeep
}

/// A small CBOR reader over a byte buffer.
struct CBORReader {
    private let bytes: [UInt8]
    private(set) var offset = 0
    private static let maxDepth = 16

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    mutating func read() throws -> CBORValue {
        try read(depth: 0)
    }

    private mutating func byte() throws -> UInt8 {
        guard offset < bytes.count else { throw CBORError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    private mutating func take(_ count: UInt64) throws -> [UInt8] {
        guard count <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
        let end = offset + Int(count)
        defer { offset = end }
        return Array(bytes[offset..<end])
    }

    private mutating func argument(_ info: UInt8) throws -> UInt64 {
        switch info {
        case 0...23:
            return UInt64(info)
        case 24, 25, 26, 27:
            let width = 1 << (Int(info) - 24)
            var value: UInt64 = 0
            for _ in 0..<width { value = (value << 8) | UInt64(try byte()) }
            return value
        default:
            // 28-30 are reserved; 31 is an indefinite length, which attestations do not use.
            throw CBORError.unsupported
        }
    }

    private mutating func read(depth: Int) throws -> CBORValue {
        guard depth <= CBORReader.maxDepth else { throw CBORError.tooDeep }
        let initial = try byte()
        let major = initial >> 5
        let info = initial & 0x1f
        switch major {
        case 0:
            return .unsigned(try argument(info))
        case 1:
            return .negative(try argument(info))
        case 2:
            return .bytes(Data(try take(try argument(info))))
        case 3:
            guard let text = String(bytes: try take(try argument(info)), encoding: .utf8) else {
                throw CBORError.unsupported
            }
            return .text(text)
        case 4:
            let count = try argument(info)
            guard count <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
            var items = [CBORValue]()
            for _ in 0..<count { items.append(try read(depth: depth + 1)) }
            return .array(items)
        case 5:
            let count = try argument(info)
            guard count <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
            var pairs = [CBORValue.CBORPair]()
            for _ in 0..<count {
                let key = try read(depth: depth + 1)
                let value = try read(depth: depth + 1)
                pairs.append(.init(key: key, value: value))
            }
            return .map(pairs)
        case 6:
            _ = try argument(info)
            return try read(depth: depth + 1)
        default:
            guard info <= 23 else { throw CBORError.unsupported }
            return .simple(info)
        }
    }
}

enum AppAttestAttestationError: Error {
    case notAnAttestation
    case noCredential
    case unsupportedKey
}

/// What the SDK needs from an attestation object.
struct AppAttestAttestation {
    /// SHA-256 of the App ID (`<team id>.<bundle id>`), as Apple wrote it.
    let rpIdHash: Data
    /// The credential id; for App Attest this is the key identifier's raw bytes.
    let credentialId: Data
    /// The public key as an uncompressed point: `04 || X || Y`, 65 bytes.
    let publicKeyX963: Data

    /// DER SubjectPublicKeyInfo of the P-256 public key: what `public_key` carries
    /// (standard base64) and what the thumbprint is taken over.
    var spkiDer: Data {
        AppAttestAttestation.spkiPrefix + publicKeyX963
    }

    /// Thumbprint (spec 9.1).
    var keyId: String {
        RequestSigning.thumbprint(spkiDer: spkiDer)
    }

    /// True when `appAttestKeyId` (Apple's base64 key identifier) names this key. Apple
    /// defines the identifier as the SHA-256 of the uncompressed public key point.
    func matches(appAttestKeyId: String) -> Bool {
        guard let identifier = Data(base64Encoded: appAttestKeyId) else { return false }
        return identifier == SpEncoding.sha256(publicKeyX963) && identifier == credentialId
    }

    /// `SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING (66 bytes, 0 unused) }`
    /// up to and including the bit string's unused-bits byte.
    private static let spkiPrefix = Data([
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
        0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    ])

    private static let attestedCredentialFlag: UInt8 = 0x40

    /// - Parameter attestationObject: the bytes `DCAppAttestService.attestKey` returned.
    init(attestationObject: Data) throws {
        var reader = CBORReader(attestationObject)
        guard let root = try? reader.read(),
              let authData = root.value(forText: "authData")?.bytesValue else {
            throw AppAttestAttestationError.notAnAttestation
        }
        try self.init(authenticatorData: authData)
    }

    /// Layout (WebAuthn): rpIdHash 32 | flags 1 | counter 4 | aaguid 16 | credIdLen 2 |
    /// credId | COSE public key.
    init(authenticatorData: Data) throws {
        let data = [UInt8](authenticatorData)
        let fixed = 32 + 1 + 4
        guard data.count >= fixed + 16 + 2, data[32] & AppAttestAttestation.attestedCredentialFlag != 0 else {
            throw AppAttestAttestationError.noCredential
        }
        let idLength = Int(data[fixed + 16]) << 8 | Int(data[fixed + 17])
        let idStart = fixed + 18
        guard data.count > idStart + idLength else { throw AppAttestAttestationError.noCredential }

        var reader = CBORReader(Data(data[(idStart + idLength)...]))
        guard let key = try? reader.read() else { throw AppAttestAttestationError.unsupportedKey }
        // COSE_Key: kty (1) = EC2 (2), alg (3) = ES256 (-7), crv (-1) = P-256 (1), x (-2), y (-3).
        guard key.value(forInt: 1) == .unsigned(2),
              key.value(forInt: 3) == .negative(6),
              key.value(forInt: -1) == .unsigned(1),
              let x = key.value(forInt: -2)?.bytesValue, x.count == 32,
              let y = key.value(forInt: -3)?.bytesValue, y.count == 32 else {
            throw AppAttestAttestationError.unsupportedKey
        }
        self.rpIdHash = Data(data[0..<32])
        self.credentialId = Data(data[idStart..<(idStart + idLength)])
        self.publicKeyX963 = Data([0x04]) + x + y
    }
}
