import XCTest
import CryptoKit
@testable import dcb_library_ios

final class RequestSigningTests: XCTestCase {

    private struct EchoSigner: DeviceSigner {
        let keyId = "thumb"
        func sign(clientDataHash: Data) async throws -> Data { clientDataHash }
    }

    private struct FailingSigner: DeviceSigner {
        let keyId = "thumb"
        func sign(clientDataHash: Data) async throws -> Data { throw AppAttestFailure.other }
    }

    // Spec 9.7. The body hash is computed here, not copied.
    func testSpecTestVector() {
        let body = Data(#"{"a":1}"#.utf8)
        XCTAssertEqual(body.count, 7)
        let bodyHash = RequestSigning.bodySha256Hex(body)
        let nonce = SpEncoding.base64Url(Data((0..<16).map { UInt8($0) }))
        XCTAssertEqual(nonce, "AAECAwQFBgcICQoLDA0ODw")
        let text = RequestSigning.signedText(
            method: "POST",
            pathWithQuery: RequestSigning.pathWithQuery(of: URL(string: "https://bank.example/api/user/token?x=1")!)!,
            timestamp: String(1_798_329_600),
            nonce: nonce,
            bodySha256Hex: bodyHash)
        let expected = """
        v1
        POST
        /api/user/token?x=1
        1798329600
        AAECAwQFBgcICQoLDA0ODw
        015abd7f5cc57a2dd94b7590f04ad8084273905ee33ec5cebeae62276a97f862
        """
        XCTAssertEqual(text, expected)
        XCTAssertFalse(text.hasSuffix("\n"))
        XCTAssertEqual(text.components(separatedBy: "\n").count, 6)
    }

    func testEmptyBodyHashIsHashOfZeroBytes() {
        let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        XCTAssertEqual(RequestSigning.bodySha256Hex(nil), empty)
        XCTAssertEqual(RequestSigning.bodySha256Hex(Data()), empty)
    }

    func testThumbprintIsBase64UrlSha256OfSpki() {
        let key = P256.Signing.PrivateKey().publicKey
        let spki = key.derRepresentation
        let thumbprint = RequestSigning.thumbprint(spkiDer: spki)
        XCTAssertEqual(SpEncoding.base64UrlDecode(thumbprint), Data(SHA256.hash(data: spki)))
        XCTAssertEqual(thumbprint.count, 43)
        XCTAssertNil(thumbprint.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
    }

    func testNonceIs16RandomBytesBase64Url() {
        let a = RequestSigning.newNonce()
        let b = RequestSigning.newNonce()
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.count, 22)
        XCTAssertEqual(SpEncoding.base64UrlDecode(a)?.count, 16)
    }

    func testSignHeadersAssemblesTheFourHeaders() async throws {
        let headers = try await RequestSigning.signHeaders(
            signer: EchoSigner(), method: "POST", pathWithQuery: "/api/user/token?x=1",
            bodySha256Hex: RequestSigning.bodySha256Hex(Data(#"{"a":1}"#.utf8)),
            timestampSeconds: 1_798_329_600, nonce: "AAECAwQFBgcICQoLDA0ODw")
        XCTAssertEqual(Set(headers.keys), ["x-sp-key", "x-sp-ts", "x-sp-nonce", "x-sp-sig"])
        XCTAssertEqual(headers["x-sp-key"], "thumb")
        XCTAssertEqual(headers["x-sp-ts"], "1798329600")
        XCTAssertEqual(headers["x-sp-nonce"], "AAECAwQFBgcICQoLDA0ODw")
        // The signer is handed SHA-256 of the signed text (the App Attest client data hash).
        let text = "v1\nPOST\n/api/user/token?x=1\n1798329600\nAAECAwQFBgcICQoLDA0ODw\n015abd7f5cc57a2dd94b7590f04ad8084273905ee33ec5cebeae62276a97f862"
        XCTAssertEqual(headers["x-sp-sig"], SpEncoding.base64Url(Data(SHA256.hash(data: Data(text.utf8)))))
    }

    func testSignHeadersThrowsWhenSignerFails() async {
        do {
            _ = try await RequestSigning.signHeaders(signer: FailingSigner(), method: "GET", pathWithQuery: "/", bodySha256Hex: RequestSigning.bodySha256Hex(nil), timestampSeconds: 1)
            XCTFail("expected an error")
        } catch {}
    }

    func testPathWithQueryKeepsEncodingAsSent() {
        func path(_ url: String) -> String? { RequestSigning.pathWithQuery(of: URL(string: url)!) }
        XCTAssertEqual(path("https://h.example/api/user/token"), "/api/user/token")
        XCTAssertEqual(path("https://h.example/api/a%20b/c?q=x%2Fy&z=%E2%9C%93"), "/api/a%20b/c?q=x%2Fy&z=%E2%9C%93")
        XCTAssertEqual(path("https://h.example"), "/")
        XCTAssertEqual(path("https://h.example/p?"), "/p?")
        XCTAssertEqual(path("https://h.example:8443/p?a=1#frag"), "/p?a=1")
    }

    func testValidators() {
        for method in ["GET", "POST", "PUT", "PATCH", "DELETE"] { XCTAssertTrue(RequestSigning.isAllowedMethod(method)) }
        for method in ["get", "HEAD", "OPTIONS", "TRACE", "", "POST\n"] { XCTAssertFalse(RequestSigning.isAllowedMethod(method)) }

        XCTAssertTrue(RequestSigning.isValidPath("/api/x?y=1"))
        for path in ["", "api/x", "https://evil.example/", "/a b", "/a\nv1", "/a\r", "/a\t", "/a\u{7f}", "/a\u{0}", "/a\u{2028}b", "/a\u{a0}b"] {
            XCTAssertFalse(RequestSigning.isValidPath(path), path.debugDescription)
        }

        let hash = RequestSigning.bodySha256Hex(nil)
        XCTAssertTrue(RequestSigning.isValidBodyHash(hash))
        XCTAssertTrue(RequestSigning.isValidBodyHash(hash.uppercased()))
        XCTAssertFalse(RequestSigning.isValidBodyHash(String(hash.dropLast())))
        XCTAssertFalse(RequestSigning.isValidBodyHash(hash + "0"))
        XCTAssertFalse(RequestSigning.isValidBodyHash(String(hash.dropLast()) + "g"))
        XCTAssertFalse(RequestSigning.isValidBodyHash(String(hash.dropLast()) + "\n"))
    }

    func testClockSkewServerTime() {
        func time(_ json: String) -> Int64? { RequestSigning.clockSkewServerTime(in: Data(json.utf8)) }
        XCTAssertEqual(time(#"{"code":"SIG_CLOCK_SKEW","server_time":1798329600}"#), 1_798_329_600)
        XCTAssertEqual(time(#"{"code":"SIG_CLOCK_SKEW","server_time":"1798329600"}"#), 1_798_329_600)
        XCTAssertNil(time(#"{"code":"SIG_INVALID","server_time":1798329600}"#))
        XCTAssertNil(time(#"{"code":"SIG_CLOCK_SKEW"}"#))
        XCTAssertNil(time(#"{"code":"SIG_CLOCK_SKEW","server_time":0}"#))
        XCTAssertNil(time(#"{"code":"SIG_CLOCK_SKEW","server_time":true}"#))
        XCTAssertNil(time("not json"))
        XCTAssertNil(time(#"["SIG_CLOCK_SKEW"]"#))
    }

    func testOffsetClockFollowsServerTime() {
        var wall: Int64 = 1_000_000_000_000
        let clock = OffsetClock(wallClockMillis: { wall })
        XCTAssertEqual(clock.nowSeconds(), 1_000_000_000)
        clock.onServerTime(1_000_000_500)
        XCTAssertEqual(clock.nowSeconds(), 1_000_000_500)
        wall += 10_000
        XCTAssertEqual(clock.nowSeconds(), 1_000_000_510)
    }

    func testEncodings() {
        XCTAssertEqual(SpEncoding.hex(Data([0x00, 0x0f, 0xa0, 0xff])), "000fa0ff")
        XCTAssertEqual(SpEncoding.base64Url(Data([0xfb, 0xff, 0xfe])), "-__-")
        XCTAssertEqual(SpEncoding.base64Url(Data([0xff])), "_w")
        XCTAssertEqual(SpEncoding.base64UrlDecode("_w"), Data([0xff]))
        XCTAssertEqual(SpEncoding.base64UrlDecode("_w=="), Data([0xff]))
        XCTAssertEqual(SpEncoding.base64UrlDecode(""), Data())
        XCTAssertNil(SpEncoding.base64UrlDecode("+/8"))
        XCTAssertNil(SpEncoding.base64UrlDecode("a"))
        XCTAssertNil(SpEncoding.base64UrlDecode("ab cd"))
    }

    func testOrigin() {
        XCTAssertEqual(Origin.parse("https://Bank.Example")?.description, "https://bank.example")
        XCTAssertEqual(Origin.parse("https://bank.example:443/x"), Origin.parse("https://bank.example"))
        XCTAssertEqual(Origin.parse(" https://bank.example:8443 ")?.description, "https://bank.example:8443")
        XCTAssertNotEqual(Origin.parse("https://bank.example:8443"), Origin.parse("https://bank.example"))
        XCTAssertNotEqual(Origin.parse("https://bank.example.evil.test"), Origin.parse("https://bank.example"))
        XCTAssertNil(Origin.parse("http://bank.example"))
        XCTAssertNil(Origin.parse("https://user@bank.example"))
        XCTAssertNil(Origin.parse("bank.example"))
        XCTAssertNil(Origin.parse("host_url"))
        XCTAssertNil(Origin.parse(""))
        XCTAssertNil(Origin.parse(nil))
        // WKSecurityOrigin reports port 0 for the default port.
        XCTAssertEqual(Origin.of(scheme: "https", host: "bank.example", port: 0), Origin.parse("https://bank.example"))
        XCTAssertNil(Origin.of(scheme: "https", host: "", port: 0))
        XCTAssertNil(Origin.of(scheme: "file", host: "bank.example", port: 0))
    }
}
