import XCTest
import CryptoKit
import Security
@testable import dcb_library_ios

final class CertificatePinningTests: XCTestCase {

    private let pinA = Data(repeating: 0xA1, count: 32).base64EncodedString()
    private let pinB = Data(repeating: 0xB2, count: 32).base64EncodedString()

    func testEllipticCurveKeysGiveTheStandardEncoding() throws {
        // CryptoKit writes the same SubjectPublicKeyInfo independently.
        let p256 = P256.Signing.PrivateKey().publicKey
        XCTAssertEqual(CertificatePinning.spkiDer(keyData: p256.x963Representation, isRSA: false, keySizeInBits: 256), p256.derRepresentation)
        let p384 = P384.Signing.PrivateKey().publicKey
        XCTAssertEqual(CertificatePinning.spkiDer(keyData: p384.x963Representation, isRSA: false, keySizeInBits: 384), p384.derRepresentation)
        let p521 = P521.Signing.PrivateKey().publicKey
        XCTAssertEqual(CertificatePinning.spkiDer(keyData: p521.x963Representation, isRSA: false, keySizeInBits: 521), p521.derRepresentation)
        XCTAssertNil(CertificatePinning.spkiDer(keyData: Data(count: 57), isRSA: false, keySizeInBits: 224))
    }

    func testRSAKeyGetsTheStandardHeader() throws {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(privateKey))
        let raw = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        let spki = try XCTUnwrap(CertificatePinning.spkiDer(keyData: raw, isRSA: true, keySizeInBits: 2048))
        // The well-known 24-byte prefix of an RSA-2048 SubjectPublicKeyInfo.
        let header: [UInt8] = [0x30, 0x82, 0x01, 0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d,
                               0x01, 0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00]
        XCTAssertEqual(spki, Data(header) + raw)
        // The pin of a key is the hash of that encoding, and the system can read it back.
        XCTAssertEqual(CertificatePinning.pin(for: publicKey), Data(SHA256.hash(data: spki)).base64EncodedString())
    }

    func testSystemKeyPinMatchesCryptoKit() throws {
        let key = P256.Signing.PrivateKey()
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let secKey = try XCTUnwrap(SecKeyCreateWithData(key.publicKey.x963Representation as CFData, attributes as CFDictionary, nil))
        XCTAssertEqual(CertificatePinning.pin(for: secKey),
                       Data(SHA256.hash(data: key.publicKey.derRepresentation)).base64EncodedString())
    }

    func testVerdict() {
        func verdict(_ chain: [String], pins: Set<String>, mode: CertificatePinningMode, host: String = "bank.example") -> CertificatePinning.Verdict {
            CertificatePinning.verdict(chainPins: chain, pins: pins, mode: mode, host: host, pinnedHost: "bank.example")
        }
        // Any certificate in the chain may carry the pinned key.
        XCTAssertEqual(verdict(["x", pinA], pins: [pinA, pinB], mode: .enforce), .match)
        XCTAssertEqual(verdict([pinB], pins: [pinA, pinB], mode: .reportOnly), .match)
        XCTAssertEqual(verdict(["x", "y"], pins: [pinA], mode: .enforce), .mismatch)
        XCTAssertEqual(verdict([], pins: [pinA], mode: .enforce), .mismatch)
        XCTAssertEqual(verdict(["x"], pins: [pinA], mode: .reportOnly, host: "BANK.example"), .mismatch)
        // Off, no pins, or another host: pinning does not apply.
        XCTAssertEqual(verdict(["x"], pins: [pinA], mode: .off), .notPinned)
        XCTAssertEqual(verdict(["x"], pins: [], mode: .enforce), .notPinned)
        XCTAssertEqual(verdict(["x"], pins: [pinA], mode: .enforce, host: "api.razorpay.com"), .notPinned)
    }

    func testWithoutAValidPinTheModeIsOff() {
        let pinning = CertificatePinning()
        pinning.configure(mode: .enforce, pins: [], hostName: "https://bank.example")
        XCTAssertEqual(pinning.activeMode, .off)
        pinning.configure(mode: .enforce, pins: ["not base64", "AAAA", ""], hostName: "https://bank.example")
        XCTAssertEqual(pinning.activeMode, .off)
        pinning.configure(mode: .enforce, pins: [pinA], hostName: "not a url")
        XCTAssertEqual(pinning.activeMode, .off)
        pinning.configure(mode: .enforce, pins: [" \(pinA)\n", "junk"], hostName: "https://bank.example")
        XCTAssertEqual(pinning.activeMode, .enforce)
        pinning.configure(mode: .reportOnly, pins: [pinA, pinB], hostName: "https://bank.example")
        XCTAssertEqual(pinning.activeMode, .reportOnly)
    }
}

@available(iOS 13.0, *)
final class BindingSmsTargetTests: XCTestCase {
    func testServerValuesAreUsedOnlyWhenWellFormed() {
        func target(_ response: [String: Any]) -> [String] {
            let sms = DeviceBindingViewModel.smsTarget(from: response)
            return [sms.recipient, sms.keyword]
        }
        let fallback = [DeviceBindingViewModel.defaultSmsRecipient, DeviceBindingViewModel.defaultSmsKeyword]
        XCTAssertEqual(target([:]), fallback)
        XCTAssertEqual(target(["sms_recipient": "+919000000000", "sms_keyword": "BIND1"]), ["+919000000000", "BIND1"])
        XCTAssertEqual(target(["sms_recipient": "56161"]), ["56161", fallback[1]])
        // Anything odd is ignored.
        XCTAssertEqual(target(["sms_recipient": "9000;+1900", "sms_keyword": "A B"]), fallback)
        XCTAssertEqual(target(["sms_recipient": 9000000000, "sms_keyword": ""]), fallback)
        XCTAssertEqual(target(["sms_recipient": "12", "sms_keyword": String(repeating: "A", count: 21)]), fallback)
    }
}
