import XCTest
import CryptoKit
@testable import dcb_library_ios

/// Stands in for App Attest. Keys are software P-256 keys; an "attestation" is a CBOR
/// object with the same layout Apple uses (fmt, attStmt, authData) and no certificates.
final class FakeAppAttestService: AppAttestService {
    var isSupported = true
    var generateKeyError: AppAttestFailure?
    var attestError: AppAttestFailure?
    /// When set, only this many `attestKey` calls fail with `attestError`.
    var attestErrorCount: Int?
    private(set) var attestCalls = [String]()
    var assertionError: AppAttestFailure?
    /// When set, replaces what `attestKey` returns.
    var attestationOverride: Data?

    private(set) var keys = [String: P256.Signing.PrivateKey]()
    private(set) var attestClientDataHashes = [Data]()
    private(set) var assertionClientDataHashes = [Data]()

    static let assertionPrefix = Data("assertion:".utf8)

    func generateKey() async throws -> String {
        if let error = generateKeyError { throw error }
        let key = P256.Signing.PrivateKey()
        let id = Data(SHA256.hash(data: key.publicKey.x963Representation)).base64EncodedString()
        keys[id] = key
        return id
    }

    func attestKey(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data {
        attestCalls.append(appAttestKeyId)
        if let error = attestError, attestErrorCount.map({ attestCalls.count <= $0 }) ?? true { throw error }
        guard let key = keys[appAttestKeyId] else { throw AppAttestFailure.invalidKey }
        attestClientDataHashes.append(clientDataHash)
        return attestationOverride ?? TestAttestation.object(publicKey: key.publicKey)
    }

    func generateAssertion(_ appAttestKeyId: String, clientDataHash: Data) async throws -> Data {
        if let error = assertionError { throw error }
        assertionClientDataHashes.append(clientDataHash)
        return FakeAppAttestService.assertionPrefix + clientDataHash
    }
}

enum TestAttestation {
    static func cborText(_ text: String) -> Data {
        precondition(text.utf8.count < 24)
        return Data([0x60 | UInt8(text.utf8.count)]) + Data(text.utf8)
    }

    static func cborBytes(_ bytes: Data) -> Data {
        if bytes.count < 24 { return Data([0x40 | UInt8(bytes.count)]) + bytes }
        if bytes.count < 256 { return Data([0x58, UInt8(bytes.count)]) + bytes }
        return Data([0x59, UInt8(bytes.count >> 8), UInt8(bytes.count & 0xff)]) + bytes
    }

    static func authenticatorData(publicKey: P256.Signing.PublicKey, flags: UInt8 = 0x40, appId: String = "TEAM123456.com.example.app") -> Data {
        let point = publicKey.x963Representation
        let x = point.subdata(in: 1..<33)
        let y = point.subdata(in: 33..<65)
        let credentialId = Data(SHA256.hash(data: point))
        // COSE_Key { 1: 2, 3: -7, -1: 1, -2: x, -3: y }
        let coseKey = Data([0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21]) + cborBytes(x) + Data([0x22]) + cborBytes(y)
        var data = Data(SHA256.hash(data: Data(appId.utf8)))
        data.append(flags)
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(Data("appattestdevelop".utf8))
        data.append(contentsOf: [0x00, UInt8(credentialId.count)])
        data.append(credentialId)
        data.append(coseKey)
        return data
    }

    static func object(publicKey: P256.Signing.PublicKey) -> Data {
        object(authenticatorData: authenticatorData(publicKey: publicKey))
    }

    static func object(authenticatorData: Data) -> Data {
        var data = Data([0xa3])
        data.append(cborText("fmt")); data.append(cborText("apple-appattest"))
        // attStmt { "x5c": [ h'01' ], "receipt": h'02' }
        data.append(cborText("attStmt"))
        data.append(Data([0xa2])); data.append(cborText("x5c")); data.append(Data([0x81, 0x41, 0x01]))
        data.append(cborText("receipt")); data.append(Data([0x41, 0x02]))
        data.append(cborText("authData")); data.append(cborBytes(authenticatorData))
        return data
    }
}

/// Records enrolment calls and answers like CBP would.
final class FakeEnrolmentServer {
    var challenges = ["challenge-one", "challenge-two"]
    var challengeAnswer: [String: Any]?
    /// One entry is consumed per enrol call; when empty, enrolment succeeds.
    var enrolAnswers = [[String: Any]]()
    var enrolThrows = false
    var enrolKeyIdOverride: String?
    private(set) var calls = [(path: String, body: [String: Any])]()

    var enrolBodies: [[String: Any]] { calls.filter { $0.path == DeviceEnrolment.enrolPath }.map { $0.body } }

    func transport(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        calls.append((path, body))
        if path == DeviceEnrolment.challengePath {
            if let answer = challengeAnswer { return answer }
            return ["challenge": challenges.removeFirst(), "expires_in": 300]
        }
        if enrolThrows { throw URLError(.timedOut) }
        if !enrolAnswers.isEmpty { return enrolAnswers.removeFirst() }
        return ["key_id": enrolKeyIdOverride ?? (body["key_id"] as? String ?? ""), "status": "enrolled"]
    }
}

final class FixedClock: SigningClock {
    var now: Int64
    private(set) var serverTimes = [Int64]()
    init(now: Int64) { self.now = now }
    func nowSeconds() -> Int64 { now }
    func onServerTime(_ serverTimeSeconds: Int64) {
        serverTimes.append(serverTimeSeconds)
        now = serverTimeSeconds
    }
}

enum TestSigning {
    static let host = "https://bank.example"

    /// A DeviceSigning with signing on and a device already enrolled.
    static func enrolled(service: FakeAppAttestService = FakeAppAttestService(),
                         store: InMemoryDeviceKeyStore = InMemoryDeviceKeyStore(),
                         clock: SigningClock = FixedClock(now: 1_798_329_600)) async -> DeviceSigning {
        let signing = DeviceSigning(service: service, store: store, clock: clock)
        signing.configure(enabled: true, hostName: host)
        let server = FakeEnrolmentServer()
        let keyId = await signing.prepareDevice(appId: { "TEAM123456.com.example.app" }, sdkVersion: "9.9.9", transport: server.transport)
        precondition(keyId != nil)
        return signing
    }

    static func response(_ url: URL, status: Int) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    }
}
